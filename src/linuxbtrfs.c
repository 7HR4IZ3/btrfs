// SPDX-License-Identifier: GPL-2.0-only
/*
 * Mounts a btrfs partition as a Windows drive, using Linux's own btrfs code.
 *
 * The Linux kernel runs inside this program as a library (LKL, https://github.com/lkl/linux) and WinFsp shows it as
 * a drive. Based on LKL's lklfuse.c.
 *
 * WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos, https://github.com/winfsp/winfsp
 */
#define FUSE_USE_VERSION 28
#include <windows.h>
#include <winioctl.h>
#include <ctype.h>
#include <io.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fuse/fuse.h>
#include <lkl.h>
#include <lkl_host.h>

#define PATH_LEN 4096
#define MAX_FDS 65536
#define NO_HANDLE ((uint64_t)-1)

static char base[32];			/* where Linux has the filesystem mounted */
static size_t base_len;
static struct fuse *the_fuse;
static HANDLE stop_event;		/* set to unmount and end */

static HANDLE record = INVALID_HANDLE_VALUE;	/* for tests: every write and flush, in order */
static SRWLOCK record_lock = SRWLOCK_INIT;

/* ---- how long everything takes, printed at the end ---- */

struct timing {
	const char *name;
	volatile LONG64 count, ticks, bytes;
	volatile LONG64 slowest;
};

static LONG64 ticks_now(void)
{
	LARGE_INTEGER t;

	QueryPerformanceCounter(&t);

	return t.QuadPart;
}

static void took(struct timing *t, LONG64 start, long long bytes)
{
	LONG64 ticks = ticks_now() - start, old = t->slowest;

	InterlockedIncrement64(&t->count);
	InterlockedAdd64(&t->ticks, ticks);
	if (bytes > 0)
		InterlockedAdd64(&t->bytes, bytes);
	while (ticks > old) {
		LONG64 seen = InterlockedCompareExchange64(&t->slowest, ticks, old);

		if (seen == old)
			break;
		old = seen;
	}
}

static void print_timing(const struct timing *t)
{
	LARGE_INTEGER f;

	if (!t->count)
		return;
	QueryPerformanceFrequency(&f);
	printf("time: %-9s %8lld x %8.3f ms = %7.1f s, slowest %5.0f ms, %lld MB\n", t->name, t->count,
	       t->ticks * 1000.0 / f.QuadPart / t->count, (double)t->ticks / f.QuadPart,
	       t->slowest * 1000.0 / f.QuadPart, t->bytes >> 20);
}

/* Says how long after its start the program got here, and how much processor time that took. */
static void reached(const char *what)
{
	FILETIME start, end, kernel, user, now;
	char text[128];
	int n;

#define MS(t) (((ULONGLONG)(t).dwHighDateTime << 32 | (t).dwLowDateTime) / 10000)
	GetSystemTimeAsFileTime(&now);
	if (!GetProcessTimes(GetCurrentProcess(), &start, &end, &kernel, &user))
		return;
	n = snprintf(text, sizeof(text), "%s after %llu ms, processor %llu ms\n", what, MS(now) - MS(start),
		     MS(kernel) + MS(user));
	fwrite(text, 1, n, stdout);
#undef MS
}

/* ---- errors: WinFsp wants the numbers that Microsoft's C library uses ---- */

static int err_out(long long ret)
{
	if (ret >= 0)
		return ret > INT_MAX ? INT_MAX : (int)ret;

	switch (-ret) {
	case LKL_EDEADLK: return -36;
	case LKL_ENAMETOOLONG: return -38;
	case LKL_ENOLCK: return -39;
	case LKL_ENOSYS:
	case LKL_EOPNOTSUPP: return -40;
	case LKL_ENOTEMPTY: return -41;
	case LKL_ELOOP: return -114;
	case LKL_EILSEQ: return -42;
	case LKL_EDQUOT: return -28;
	case LKL_ESTALE: return -2;
	case LKL_ETXTBSY: return -16;
	case LKL_EUCLEAN: return -5;
	}
	/* 1 to 34 are the same in both, and WinFsp doesn't know anything else */
	return ret >= -34 ? (int)ret : -5;
}

/* ---- names: Windows ignores case, Linux doesn't ---- */

static bool same_name(const char *a, const char *b)
{
	wchar_t wa[256], wb[256];
	int la, lb;

	if (!strcmp(a, b))
		return true;
	la = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, a, -1, wa, 256);
	lb = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, b, -1, wb, 256);

	return la && la == lb && CompareStringOrdinal(wa, la, wb, lb, TRUE) == CSTR_EQUAL;
}

/* The mode is 0 afterwards if it didn't work. */
static int do_statx(int fd, const char *path, struct lkl_statx *sx)
{
	sx->stx_mode = 0;

	return lkl_sys_statx(fd, path, LKL_AT_SYMLINK_NOFOLLOW | (*path ? 0 : LKL_AT_EMPTY_PATH),
			     LKL_STATX_BASIC_STATS | LKL_STATX_BTIME, sx);
}

/*
 * Remembers what recently used folders are really called, and their attributes. For every file that is opened, WinFsp
 * asks about each folder above it, several times. Nothing but this program changes the disk, so whatever changes a
 * folder, or what a path leads to, calls forget_known after that. Only real folders are kept, not symbolic links.
 */
struct known {
	struct lkl_statx sx;
	size_t len;
	char text[];		/* the path from Windows, and then the one for Linux */
};

#define MAX_KNOWN 1024		/* a power of 2 */

static SRWLOCK known_lock = SRWLOCK_INIT;
static struct { uint64_t ino; uint32_t dev; struct known *k; } known[MAX_KNOWN];
static volatile LONG64 known_changes;	/* so that an answer from before a change isn't kept after it */
static volatile LONG64 known_used, known_checked, known_wrong;
static int check_every;			/* for tests: compare every Nth answer with what Linux says */

static uint32_t known_slot(const char *path, size_t len)
{
	uint32_t h = 2166136261u;

	for (size_t i = 0; i < len; i++)
		h = (h ^ (unsigned char)path[i]) * 16777619u;

	return (h ^ (h >> 15)) & (MAX_KNOWN - 1);
}

static bool find_known(const char *path, size_t len, char *out, struct lkl_statx *sx)
{
	uint32_t slot = known_slot(path, len);
	const struct known *k;
	bool found;

	AcquireSRWLockShared(&known_lock);
	k = known[slot].k;
	found = k && k->len == len && !memcmp(k->text, path, len);
	if (found) {
		strcpy(out, k->text + len + 1);
		*sx = k->sx;
	}
	ReleaseSRWLockShared(&known_lock);

	return found;
}

/* The changes are what known_changes was before asking Linux. */
static void remember(const char *path, const char *real, const struct lkl_statx *sx, LONG64 changes)
{
	size_t len = strlen(path);
	uint32_t slot = known_slot(path, len);
	struct known *k = malloc(sizeof(*k) + len + strlen(real) + 2), *old = k;

	if (!k)
		return;
	k->sx = *sx;
	k->len = len;
	strcpy(k->text, path);
	strcpy(k->text + len + 1, real);

	AcquireSRWLockExclusive(&known_lock);
	if (known_changes == changes) {
		old = known[slot].k;
		known[slot].k = k;
		known[slot].ino = sx->stx_ino;
		known[slot].dev = sx->stx_dev_minor;
	}
	ReleaseSRWLockExclusive(&known_lock);
	free(old);
}

/* Forgets one folder, or everything if that's NULL. */
static void forget_known(const struct lkl_statx *sx)
{
	AcquireSRWLockExclusive(&known_lock);
	known_changes++;
	for (int i = 0; i < MAX_KNOWN; i++) {
		if (known[i].k && (!sx || (known[i].ino == sx->stx_ino && known[i].dev == sx->stx_dev_minor))) {
			free(known[i].k);
			known[i].k = NULL;
		}
	}
	ReleaseSRWLockExclusive(&known_lock);
}

/*
 * Remembers the names in recently used folders. Otherwise, each new file would mean reading its whole folder to see
 * whether the name is there in another case. Nothing but this program changes the disk, so everything that adds or
 * removes a name does so while holding names_lock, and updates this.
 */
struct name {
	struct name *next;
	uint32_t hash;
	char s[];
};

struct folder {
	uint64_t dev, ino;	/* not its path, as symbolic links give it several, and renaming changes it */
	uint64_t used;		/* 0 if this is free */
	struct name **buckets;
	uint32_t size, count;	/* the size is a power of 2 */
};

#define MAX_FOLDERS 256
#define MAX_NAMES 1000000

static SRWLOCK names_lock = SRWLOCK_INIT;
static struct folder folders[MAX_FOLDERS];
static uint64_t folder_clock, names_total;
static WCHAR (NTAPI *upcase)(WCHAR);	/* what CompareStringOrdinal uses */

static uint32_t hash_name(const char *s)
{
	wchar_t w[256];
	int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, w, 256);
	uint32_t h = 2166136261u;

	if (!n) {	/* only matches exactly */
		for (; *s; s++)
			h = (h ^ (unsigned char)*s) * 16777619u;
		return h;
	}
	for (int i = 0; i < n; i++)
		h = (h ^ upcase(w[i])) * 16777619u;

	return h ^ (h >> 15);
}

static void forget_folder(struct folder *f)
{
	for (uint32_t i = 0; i < f->size; i++) {
		struct name *n = f->buckets[i], *next;

		for (; n; n = next) {
			next = n->next;
			free(n);
		}
	}
	names_total -= f->count;
	free(f->buckets);
	memset(f, 0, sizeof(*f));
}

static struct name **find_in(struct folder *f, const char *s, uint32_t hash, bool exact)
{
	struct name **n = &f->buckets[hash & (f->size - 1)];

	for (; *n; n = &(*n)->next)
		if ((*n)->hash == hash && (exact ? !strcmp((*n)->s, s) : same_name((*n)->s, s)))
			return n;

	return NULL;
}

/* Returns false if there is no memory, and then the folder can't be trusted any more. */
static bool add_name(struct folder *f, const char *s)
{
	uint32_t hash = hash_name(s);
	struct name *n;

	if (f->count >= f->size) {
		uint32_t size = f->size ? f->size * 2 : 16;
		struct name **b = calloc(size, sizeof(*b)), *next;

		if (!b)
			return false;
		for (uint32_t i = 0; i < f->size; i++) {
			for (n = f->buckets[i]; n; n = next) {
				next = n->next;
				n->next = b[n->hash & (size - 1)];
				b[n->hash & (size - 1)] = n;
			}
		}
		free(f->buckets);
		f->buckets = b;
		f->size = size;
	}
	if (find_in(f, s, hash, true))
		return true;

	n = malloc(sizeof(*n) + strlen(s) + 1);
	if (!n)
		return false;
	strcpy(n->s, s);
	n->hash = hash;
	n->next = f->buckets[hash & (f->size - 1)];
	f->buckets[hash & (f->size - 1)] = n;
	f->count++;
	names_total++;

	return true;
}

/* The folder if it's remembered. Tells the least useful one otherwise, if asked. */
static struct folder *known_folder(const char *dir, struct lkl_statx *sx, struct folder **oldest)
{
	/* unlike do_statx this follows a symbolic link */
	if (lkl_sys_statx(LKL_AT_FDCWD, dir, 0, LKL_STATX_BASIC_STATS, sx))
		return NULL;
	if (oldest)
		*oldest = &folders[0];
	for (int i = 0; i < MAX_FOLDERS; i++) {
		struct folder *f = &folders[i];

		if (f->used && f->ino == sx->stx_ino && f->dev == sx->stx_dev_minor)
			return f;
		if (oldest && f->used < (*oldest)->used)
			*oldest = f;
	}

	return NULL;
}

static struct folder *read_folder(const char *dir)
{
	struct lkl_linux_dirent64 *de;
	struct folder *f, *oldest = NULL;
	struct lkl_statx sx;
	struct lkl_dir *d;
	bool ok = true;
	int err;

	f = known_folder(dir, &sx, &oldest);
	if (f || !oldest) {
		if (f)
			f->used = ++folder_clock;
		return f;
	}
	d = lkl_opendir(dir, &err);
	if (!d)
		return NULL;

	f = oldest;
	forget_folder(f);
	if (names_total > MAX_NAMES)
		for (int i = 0; i < MAX_FOLDERS; i++)
			forget_folder(&folders[i]);
	f->dev = sx.stx_dev_minor;
	f->ino = sx.stx_ino;
	f->used = ++folder_clock;
	ok = add_name(f, ".");		/* so that it has buckets even if it's empty */
	while (ok && (de = lkl_readdir(d)))
		ok = add_name(f, de->d_name);
	if (lkl_errdir(d))
		ok = false;
	lkl_closedir(d);
	if (!ok) {
		forget_folder(f);
		return NULL;
	}

	return f;
}

/* Looks in the directory for a name that differs only in case, and copies it over the given one. */
static int find_name(const char *dir, char *name, size_t len, bool *found)
{
	struct folder *f;
	struct name **n;
	int ret = 0;

	*found = false;
	AcquireSRWLockExclusive(&names_lock);
	f = read_folder(dir);
	if (!f) {
		struct lkl_statx sx;

		/* it may be missing or not be a folder, but not being able to read it is no reason to say a name is free */
		ret = lkl_sys_statx(LKL_AT_FDCWD, dir, 0, LKL_STATX_BASIC_STATS, &sx);
		if (ret == -LKL_ENOENT || ret == -LKL_ENOTDIR || (!ret && (sx.stx_mode & 0170000) != 0040000))
			ret = 0;
		else if (!ret)
			ret = -LKL_EIO;
	} else {
		n = find_in(f, name, hash_name(name), false);
		if (n && strlen((*n)->s) < len) {
			strcpy(name, (*n)->s);
			*found = true;
		}
	}
	ReleaseSRWLockExclusive(&names_lock);

	return ret;
}

/* Call this with names_lock held, after a name was added or removed. */
static void name_changed(const char *p, bool added)
{
	struct lkl_statx sx;
	struct folder *f;
	char dir[PATH_LEN];
	char *slash;

	strcpy(dir, p);
	slash = strrchr(dir, '/');
	*slash = 0;
	sx.stx_ino = 0;
	f = known_folder(dir, &sx, NULL);
	forget_known(sx.stx_ino ? &sx : NULL);	/* its times and size are different now */
	if (!f) {
		/* can't tell which folder it was, so nothing can be trusted */
		if (!sx.stx_ino)
			for (int i = 0; i < MAX_FOLDERS; i++)
				forget_folder(&folders[i]);
		return;
	}
	if (added) {
		if (!add_name(f, slash + 1))
			forget_folder(f);
	} else {
		struct name **n = find_in(f, slash + 1, hash_name(slash + 1), true), *gone;

		if (n) {
			gone = *n;
			*n = gone->next;
			free(gone);
			f->count--;
			names_total--;
		}
	}
}

/*
 * Turns a path from Windows into the one Linux knows. An exact match always wins. Whatever doesn't exist is left as
 * it is, below the real name of its folder. Also tells what is there, but the mode is 0 if that isn't known: then
 * there is nothing, or Linux has to be asked again.
 */
static int look_up(const char *path, char *out, struct lkl_statx *sx, bool use_known)
{
	const char *last = strrchr(path, '/');
	char name[1024];
	size_t len = base_len;
	bool found, missing = false;
	int err;

	sx->stx_mode = 0;
	if (base_len + strlen(path) >= PATH_LEN)
		return -LKL_ENAMETOOLONG;
	if (use_known && find_known(path, strlen(path), out, sx))
		return 0;

	if (use_known && last && last[1] && (last == path || last[-1] != '/') &&
	    find_known(path, last == path ? 1 : last - path, out, sx)) {
		/* its folder is known, so start there */
		sx->stx_mode = 0;
		len = strlen(out);
		if (len + strlen(last) >= PATH_LEN)
			return -LKL_ENAMETOOLONG;
		strcpy(out + len, last);
		path = last;
		missing = true;
	} else {
		strcpy(out, base);
		if (strcmp(path, "/"))
			strcat(out, path);
	}
	if (do_statx(LKL_AT_FDCWD, out, sx) != -LKL_ENOENT)
		return 0;

	out[len] = 0;
	while (*path) {
		size_t n;

		while (*path == '/')
			path++;
		n = strcspn(path, "/");
		if (!n)
			break;
		if (n >= sizeof(name))
			return -LKL_ENAMETOOLONG;
		memcpy(name, path, n);
		name[n] = 0;
		path += n;

		if (len + n + 2 >= PATH_LEN)
			return -LKL_ENAMETOOLONG;
		out[len] = '/';
		strcpy(out + len + 1, name);
		if (missing || do_statx(LKL_AT_FDCWD, out, sx) == -LKL_ENOENT) {
			missing = false;	/* that was only about the first one */
			out[len] = 0;
			err = find_name(out, name, sizeof(name), &found);
			if (err)
				return err;
			if (!found) {
				/* the rest doesn't exist */
				if (len + 1 + strlen(name) + strlen(path) >= PATH_LEN)
					return -LKL_ENAMETOOLONG;
				sprintf(out + len, "/%s%s", name, path);
				return 0;
			}
			if (len + strlen(name) + 2 >= PATH_LEN)
				return -LKL_ENAMETOOLONG;
			sprintf(out + len, "/%s", name);
		}
		len += strlen(out + len);
	}

	return 0;
}

/* Also makes out_sx, which says what is there. */
#define RESOLVE(path, out)				\
	struct lkl_statx out##_sx;			\
	char out[PATH_LEN];				\
	do {						\
		int err_ = look_up(path, out, &out##_sx, true);	\
		if (err_)				\
			return err_out(err_);		\
	} while (0)

static int op_getpath(const char *path, char *buf, size_t size, struct fuse_file_info *fi)
{
	RESOLVE(path, p);
	const char *rel = p + base_len;

	if (!*rel)
		rel = "/";
	if (strlen(rel) >= size)
		return err_out(-LKL_ENAMETOOLONG);
	strcpy(buf, rel);

	return 0;
}

/* ---- attributes ---- */

static void fill_stat(const struct lkl_statx *sx, struct fuse_stat *st)
{
	memset(st, 0, sizeof(*st));
	st->st_dev = sx->stx_dev_minor;
	/* inode numbers are only unique within a subvolume, and each of those has its own device number */
	st->st_ino = sx->stx_ino ^ ((uint64_t)sx->stx_dev_minor << 48);
	st->st_mode = sx->stx_mode;
	st->st_nlink = sx->stx_nlink > 0xffff ? 0xffff : sx->stx_nlink;
	st->st_uid = sx->stx_uid;
	st->st_gid = sx->stx_gid;
	st->st_size = sx->stx_size;
	st->st_blksize = sx->stx_blksize;
	st->st_blocks = sx->stx_blocks;
	st->st_atim.tv_sec = sx->stx_atime.tv_sec;
	st->st_atim.tv_nsec = sx->stx_atime.tv_nsec;
	st->st_mtim.tv_sec = sx->stx_mtime.tv_sec;
	st->st_mtim.tv_nsec = sx->stx_mtime.tv_nsec;
	st->st_ctim.tv_sec = sx->stx_ctime.tv_sec;
	st->st_ctim.tv_nsec = sx->stx_ctime.tv_nsec;
	if (sx->stx_mask & LKL_STATX_BTIME) {
		st->st_birthtim.tv_sec = sx->stx_btime.tv_sec;
		st->st_birthtim.tv_nsec = sx->stx_btime.tv_nsec;
	} else {
		st->st_birthtim = st->st_ctim;
	}
}

#define IS_FOLDER(sx) (((sx)->stx_mode & 0170000) == 0040000)
#define IS_FILE(sx) (((sx)->stx_mode & 0170000) == 0100000)

static bool same_time(const struct lkl_statx_timestamp *a, const struct lkl_statx_timestamp *b)
{
	return a->tv_sec == b->tv_sec && a->tv_nsec == b->tv_nsec;
}

static bool same_folder(const struct lkl_statx *a, const struct lkl_statx *b)
{
	return a->stx_mode == b->stx_mode && a->stx_ino == b->stx_ino && a->stx_dev_minor == b->stx_dev_minor &&
		a->stx_uid == b->stx_uid && a->stx_gid == b->stx_gid && a->stx_size == b->stx_size &&
		same_time(&a->stx_mtime, &b->stx_mtime) && same_time(&a->stx_ctime, &b->stx_ctime);
}

/* For tests: compares what was remembered with what Linux says. */
static void check_known(const char *path, const char *real, const struct lkl_statx *sx)
{
	struct lkl_statx now, later;
	char p[PATH_LEN], again[PATH_LEN];
	int err = look_up(path, p, &now, false);

	if (!err && !now.stx_mode)
		err = do_statx(LKL_AT_FDCWD, p, &now);
	InterlockedIncrement64(&known_checked);
	if (!err && !strcmp(p, real) && same_folder(&now, sx))
		return;
	/* it can be changing right now, but then it's forgotten very soon */
	Sleep(1000);
	if (!find_known(path, strlen(path), again, &later) || strcmp(again, real) || !same_folder(&later, sx))
		return;
	if (InterlockedIncrement64(&known_wrong) <= 10)
		fprintf(stderr, "wrong: remembered %s as %s, but it's %s, error %d, mode %o not %o, inode %llu not %llu, "
			"size %llu not %llu, changed %lld.%09u not %lld.%09u\n", path, real, p, err, now.stx_mode, sx->stx_mode,
			(unsigned long long)now.stx_ino, (unsigned long long)sx->stx_ino,
			(unsigned long long)now.stx_size, (unsigned long long)sx->stx_size,
			(long long)now.stx_ctime.tv_sec, now.stx_ctime.tv_nsec,
			(long long)sx->stx_ctime.tv_sec, sx->stx_ctime.tv_nsec);
}

static int op_getattr(const char *path, struct fuse_stat *st)
{
	LONG64 changes = known_changes, n;
	struct lkl_statx sx;
	char p[PATH_LEN];
	int ret;

	if (find_known(path, strlen(path), p, &sx)) {
		n = InterlockedIncrement64(&known_used);
		if (check_every && n % check_every == 0)
			check_known(path, p, &sx);
		fill_stat(&sx, st);
		return 0;
	}

	ret = look_up(path, p, &sx, true);
	if (!ret && !sx.stx_mode)
		ret = do_statx(LKL_AT_FDCWD, p, &sx);
	if (ret)
		return err_out(ret);
	if (IS_FOLDER(&sx))
		remember(path, p, &sx, changes);
	fill_stat(&sx, st);

	return 0;
}

static int use_fd(uint64_t fh);
static void done_fd(uint64_t fh);

static int op_fgetattr(const char *path, struct fuse_stat *st, struct fuse_file_info *fi)
{
	struct lkl_statx sx;
	int ret, fd;

	if (fi->fh == NO_HANDLE)
		return op_getattr(path, st);
	fd = use_fd(fi->fh);
	if (fd < 0)
		return err_out(fd);
	ret = do_statx(fd, "", &sx);
	done_fd(fi->fh);
	if (!ret)
		fill_stat(&sx, st);

	return err_out(ret);
}

static int op_utimens(const char *path, const struct fuse_timespec tv[2])
{
	struct __lkl__kernel_timespec ts[2] = {
		{ .tv_sec = tv[0].tv_sec, .tv_nsec = tv[0].tv_nsec },
		{ .tv_sec = tv[1].tv_sec, .tv_nsec = tv[1].tv_nsec },
	};
	int ret;
	RESOLVE(path, p);

	ret = lkl_sys_utimensat(LKL_AT_FDCWD, p, ts, LKL_AT_SYMLINK_NOFOLLOW);
	if (!IS_FILE(&p_sx))
		forget_known(NULL);

	return err_out(ret);
}

/*
 * Windows permissions don't translate to Linux ones, and programs set them all the time, so accept it but leave the
 * Linux permissions alone. There is no chown either, as the owner would be a number that means nothing to Linux.
 */
static int op_chmod(const char *path, fuse_mode_t mode)
{
	return 0;
}

static int op_statfs(const char *path, struct fuse_statvfs *st)
{
	struct lkl_statfs sf;
	int ret = lkl_sys_statfs(base, &sf);

	if (ret)
		return err_out(ret);
	memset(st, 0, sizeof(*st));
	st->f_bsize = sf.f_bsize;
	st->f_frsize = sf.f_frsize;
	st->f_blocks = sf.f_blocks;
	st->f_bfree = sf.f_bfree;
	st->f_bavail = sf.f_bavail;
	st->f_files = sf.f_files;
	st->f_ffree = sf.f_ffree;
	st->f_favail = sf.f_ffree;
	st->f_namemax = 255;

	return 0;
}

/* ---- files and folders ---- */

/* A new file belongs to whoever owns the folder. This program is root, and would own everything otherwise. */
static void give_to_parent_owner(const char *p)
{
	struct lkl_statx sx;
	char dir[PATH_LEN];
	char *slash;

	strcpy(dir, p);
	slash = strrchr(dir, '/');
	*slash = 0;
	if (!do_statx(LKL_AT_FDCWD, dir, &sx))
		lkl_sys_fchownat(LKL_AT_FDCWD, p, sx.stx_uid, sx.stx_gid, LKL_AT_SYMLINK_NOFOLLOW);
}

/*
 * Windows keeps a file that a program mapped into memory open for as long as it has memory to spare, so there can be
 * very many. Those that aren't in use are closed when there are too many, and opened again by their handle, which
 * stays valid when they are renamed.
 */
struct open_file {
	bool open, writable;
	int fd;			/* -1 when put aside */
	int users;		/* operations that are using fd now */
	uint32_t next_free;
	struct { uint32_t size; int type; unsigned char data[64]; } handle;	/* struct file_handle */
};

#define MAX_FILES (1 << 20)
#define NR_NAME_TO_HANDLE_AT 264	/* LKL's headers leave these two out */
#define NR_OPEN_BY_HANDLE_AT 265

static SRWLOCK files_lock = SRWLOCK_INIT;
static struct open_file *files[MAX_FILES];
static uint32_t files_count, first_free = MAX_FILES, files_hand;
static int fds_open, fds_wanted = 8192, root_fd = -1;
static long files_put_aside, files_reopened;

/* Call this with files_lock held. */
static bool put_aside(struct open_file *f)
{
	struct lkl_statx sx;
	int mount_id, ret;

	if (root_fd < 0)
		return false;
	/* one that is deleted can't be opened again */
	if (do_statx(f->fd, "", &sx) || !sx.stx_nlink)
		return false;
	f->handle.size = sizeof(f->handle.data);
	lkl_long_t p[6] = { f->fd, (lkl_long_t)"", (lkl_long_t)&f->handle, (lkl_long_t)&mount_id, LKL_AT_EMPTY_PATH };
	ret = lkl_syscall(NR_NAME_TO_HANDLE_AT, p);
	if (ret) {
		if (ret == -LKL_ENOSYS || ret == -LKL_EOPNOTSUPP) {	/* never going to work */
			fprintf(stderr, "can't put files aside: %s\n", lkl_strerror(ret));
			fds_wanted = INT_MAX;
		}
		return false;
	}
	lkl_sys_close(f->fd);
	f->fd = -1;
	fds_open--;
	files_put_aside++;

	return true;
}

static void put_some_aside(void)
{
	for (uint32_t i = 0; i < files_count && fds_open > fds_wanted - fds_wanted / 32; i++) {
		struct open_file *f = files[files_hand++ % files_count];

		if (f->open && !f->users && f->fd >= 0)
			put_aside(f);
	}
}

static int keep_fd(int fd, bool writable, struct fuse_file_info *fi)
{
	struct open_file *f = NULL;
	uint32_t n;

	AcquireSRWLockExclusive(&files_lock);
	n = first_free;
	if (n < MAX_FILES) {
		f = files[n];
		first_free = f->next_free;
	} else if (files_count < MAX_FILES) {
		f = malloc(sizeof(*f));
		if (f) {
			n = files_count++;
			files[n] = f;
		}
	}
	if (f) {
		memset(f, 0, sizeof(*f));
		f->open = true;
		f->writable = writable;
		f->fd = fd;
		fi->fh = n;
		if (++fds_open > fds_wanted)
			put_some_aside();
	}
	ReleaseSRWLockExclusive(&files_lock);
	if (!f) {
		lkl_sys_close(fd);
		return err_out(-LKL_EMFILE);
	}

	return 0;
}

/* Returns the file descriptor, or an error. Call done_fd after using it. */
static int use_fd(uint64_t fh)
{
	struct open_file *f;
	int fd = -LKL_EBADF;

	AcquireSRWLockExclusive(&files_lock);
	f = fh < files_count ? files[fh] : NULL;
	if (f && f->open) {
		if (f->fd < 0) {
			lkl_long_t p[6] = { root_fd, (lkl_long_t)&f->handle, f->writable ? LKL_O_RDWR : LKL_O_RDONLY };

			fd = lkl_syscall(NR_OPEN_BY_HANDLE_AT, p);
			if (fd >= 0) {
				f->fd = fd;
				files_reopened++;
				f->users++;	/* so that it isn't the one put aside */
				if (++fds_open > fds_wanted)
					put_some_aside();
				f->users--;
			}
		}
		if (f->fd >= 0) {
			fd = f->fd;
			f->users++;
		}
	}
	ReleaseSRWLockExclusive(&files_lock);

	return fd;
}

static void done_fd(uint64_t fh)
{
	AcquireSRWLockExclusive(&files_lock);
	files[fh]->users--;
	ReleaseSRWLockExclusive(&files_lock);
}

static int close_file(uint64_t fh)
{
	struct open_file *f;
	int ret = 0, fd = -1;

	AcquireSRWLockExclusive(&files_lock);
	f = fh < files_count ? files[fh] : NULL;
	if (f && f->open) {
		f->open = false;
		f->next_free = first_free;
		first_free = fh;
		fd = f->fd;
		if (fd >= 0)
			fds_open--;
	}
	ReleaseSRWLockExclusive(&files_lock);
	if (fd >= 0)
		ret = lkl_sys_close(fd);

	return ret;
}

static int op_create(const char *path, fuse_mode_t mode, struct fuse_file_info *fi)
{
	int fd;
	RESOLVE(path, p);

	AcquireSRWLockExclusive(&names_lock);
	fd = lkl_sys_open(p, LKL_O_RDWR | LKL_O_CREAT | LKL_O_EXCL | LKL_O_NOFOLLOW, 0644);
	if (fd >= 0)
		name_changed(p, true);
	ReleaseSRWLockExclusive(&names_lock);
	if (fd < 0)
		return err_out(fd);
	give_to_parent_owner(p);

	return keep_fd(fd, true, fi);
}

static int op_open(const char *path, struct fuse_file_info *fi)
{
	int fd;
	RESOLVE(path, p);

	/* opening a pipe would wait for the other end, and devices belong to the Linux in here */
	fd = p_sx.stx_mode ? 0 : do_statx(LKL_AT_FDCWD, p, &p_sx);
	if (fd < 0)
		return err_out(fd);
	if (!IS_FILE(&p_sx))
		return err_out(-LKL_EACCES);

	fd = lkl_sys_open(p, ((fi->flags & 3) ? LKL_O_RDWR : LKL_O_RDONLY) | LKL_O_NOFOLLOW, 0);
	if (fd < 0)
		return err_out(fd);

	return keep_fd(fd, fi->flags & 3, fi);
}

static int op_release(const char *path, struct fuse_file_info *fi)
{
	return fi->fh == NO_HANDLE ? 0 : err_out(close_file(fi->fh));
}

static int op_read(const char *path, char *buf, size_t size, fuse_off_t off, struct fuse_file_info *fi)
{
	size_t done = 0;
	long long ret = 1;
	int fd = use_fd(fi->fh);

	if (fd < 0)
		return err_out(fd);
	while (done < size && ret > 0) {
		ret = lkl_sys_pread64(fd, buf + done, size - done, off + done);
		if (ret > 0)
			done += ret;
	}
	done_fd(fi->fh);

	return ret < 0 ? err_out(ret) : (int)done;
}

static int op_write(const char *path, const char *buf, size_t size, fuse_off_t off, struct fuse_file_info *fi)
{
	size_t done = 0;
	long long ret = 1;
	int fd = use_fd(fi->fh);

	if (fd < 0)
		return err_out(fd);
	while (done < size && ret > 0) {
		ret = lkl_sys_pwrite64(fd, buf + done, size - done, off + done);
		if (ret > 0)
			done += ret;
		else if (!ret)
			ret = -LKL_EIO;
	}
	done_fd(fi->fh);

	return ret < 0 ? err_out(ret) : (int)done;	/* a partly failed write counts as failed */
}

static int op_fsync(const char *path, int datasync, struct fuse_file_info *fi)
{
	int ret, fd;

	if (fi->fh == NO_HANDLE)
		return 0;
	fd = use_fd(fi->fh);
	if (fd < 0)
		return err_out(fd);
	ret = datasync ? lkl_sys_fdatasync(fd) : lkl_sys_fsync(fd);
	done_fd(fi->fh);

	return err_out(ret);
}

static int op_truncate(const char *path, fuse_off_t size)
{
	RESOLVE(path, p);

	return err_out(lkl_sys_truncate(p, size));
}

static int op_ftruncate(const char *path, fuse_off_t size, struct fuse_file_info *fi)
{
	int ret = -LKL_EINVAL, fd;

	if (fi->fh != NO_HANDLE) {
		fd = use_fd(fi->fh);
		if (fd < 0)
			return err_out(fd);
		ret = lkl_sys_ftruncate(fd, size);
		done_fd(fi->fh);
	}
	/* Windows can replace a file through a handle that only reads, and Linux can't */
	if (ret == -LKL_EINVAL || ret == -LKL_EBADF)
		return op_truncate(path, size);

	return err_out(ret);
}

static int op_mkdir(const char *path, fuse_mode_t mode)
{
	int ret;
	RESOLVE(path, p);

	AcquireSRWLockExclusive(&names_lock);
	ret = lkl_sys_mkdir(p, 0755);
	if (!ret)
		name_changed(p, true);
	ReleaseSRWLockExclusive(&names_lock);
	if (!ret) {
		give_to_parent_owner(p);
		forget_known(NULL);	/* someone may have asked before it had its owner */
	}

	return err_out(ret);
}

static int op_unlink(const char *path)
{
	struct lkl_statx sx;
	int ret;
	RESOLVE(path, p);

	AcquireSRWLockExclusive(&names_lock);
	do_statx(LKL_AT_FDCWD, p, &sx);
	ret = lkl_sys_unlink(p);
	if (!ret) {
		name_changed(p, false);
		if (!IS_FILE(&sx))
			forget_known(NULL);	/* paths can go through a symbolic link */
	}
	ReleaseSRWLockExclusive(&names_lock);

	return err_out(ret);
}

static int op_rmdir(const char *path)
{
	struct lkl_statx sx;
	struct folder *f;
	int ret;
	RESOLVE(path, p);

	AcquireSRWLockExclusive(&names_lock);
	f = known_folder(p, &sx, NULL);
	ret = lkl_sys_rmdir(p);
	if (!ret) {
		if (f)
			forget_folder(f);
		name_changed(p, false);
		forget_known(NULL);
	}
	ReleaseSRWLockExclusive(&names_lock);

	return err_out(ret);
}

static int op_rename(const char *from, const char *to)
{
	struct lkl_statx sa, sb;
	int ret;
	RESOLVE(from, a);
	RESOLVE(to, b);

	/* only the case changes, so use the new name as it was given */
	if (!strcmp(a, b)) {
		char *last = strrchr(b, '/') + 1;
		const char *given = strrchr(to, '/') + 1;

		if (last - b + strlen(given) >= PATH_LEN)
			return err_out(-LKL_ENAMETOOLONG);
		strcpy(last, given);
	}

	AcquireSRWLockExclusive(&names_lock);
	do_statx(LKL_AT_FDCWD, a, &sa);
	do_statx(LKL_AT_FDCWD, b, &sb);
	ret = lkl_sys_renameat2(LKL_AT_FDCWD, a, LKL_AT_FDCWD, b, 0);
	if (!ret && strcmp(a, b)) {
		name_changed(a, false);
		name_changed(b, true);
	}
	/* no path leads through a file, but anything else can be part of one */
	if (!IS_FILE(&sa) || (sb.stx_mode && !IS_FILE(&sb)))
		forget_known(NULL);
	ReleaseSRWLockExclusive(&names_lock);

	return err_out(ret);
}

static int op_symlink(const char *target, const char *path)
{
	int ret;
	RESOLVE(path, p);

	AcquireSRWLockExclusive(&names_lock);
	ret = lkl_sys_symlink(target, p);
	if (!ret)
		name_changed(p, true);
	ReleaseSRWLockExclusive(&names_lock);
	if (!ret)
		give_to_parent_owner(p);

	return err_out(ret);
}

static int op_readlink(const char *path, char *buf, size_t size)
{
	long long ret;
	RESOLVE(path, p);

	ret = lkl_sys_readlink(p, buf, size - 1);
	if (ret < 0)
		return err_out(ret);
	buf[ret] = 0;

	return 0;
}

static int op_readdir(const char *path, void *buf, fuse_fill_dir_t fill, fuse_off_t off, struct fuse_file_info *fi)
{
	struct lkl_linux_dirent64 *de;
	struct lkl_dir *dir;
	int err = 0;
	RESOLVE(path, p);

	dir = lkl_opendir(p, &err);
	if (!dir)
		return err_out(err);

	while ((de = lkl_readdir(dir))) {
		struct fuse_stat st;
		struct lkl_statx sx;
		bool dotdot = !strcmp(de->d_name, "..");
		bool ok = !dotdot && !do_statx(lkl_dirfd(dir), de->d_name, &sx);

		if (ok)
			fill_stat(&sx, &st);
		if (fill(buf, de->d_name, ok ? &st : NULL, 0)) {
			lkl_closedir(dir);
			return err_out(-LKL_ENOMEM);
		}
	}
	err = lkl_errdir(dir);
	lkl_closedir(dir);

	return err_out(err);
}

static void *op_init(struct fuse_conn_info *conn)
{
	conn->want |= conn->capable & (FSP_FUSE_CAP_READDIR_PLUS | FSP_FUSE_CAP_CASE_INSENSITIVE);

	return NULL;
}

#define TIMED(op, params, args, bytes)					\
	static struct timing time_##op = { .name = #op };			\
	static int timed_##op params						\
	{									\
		LONG64 start = ticks_now();					\
		int ret = op_##op args;					\
										\
		took(&time_##op, start, bytes);				\
		return ret;							\
	}

TIMED(getattr, (const char *path, struct fuse_stat *st), (path, st), 0)
TIMED(fgetattr, (const char *path, struct fuse_stat *st, struct fuse_file_info *fi), (path, st, fi), 0)
TIMED(getpath, (const char *path, char *buf, size_t size, struct fuse_file_info *fi), (path, buf, size, fi), 0)
TIMED(utimens, (const char *path, const struct fuse_timespec tv[2]), (path, tv), 0)
TIMED(statfs, (const char *path, struct fuse_statvfs *st), (path, st), 0)
TIMED(create, (const char *path, fuse_mode_t mode, struct fuse_file_info *fi), (path, mode, fi), 0)
TIMED(open, (const char *path, struct fuse_file_info *fi), (path, fi), 0)
TIMED(release, (const char *path, struct fuse_file_info *fi), (path, fi), 0)
TIMED(read, (const char *path, char *buf, size_t size, fuse_off_t off, struct fuse_file_info *fi), (path, buf, size, off, fi), ret)
TIMED(write, (const char *path, const char *buf, size_t size, fuse_off_t off, struct fuse_file_info *fi), (path, buf, size, off, fi), ret)
TIMED(fsync, (const char *path, int datasync, struct fuse_file_info *fi), (path, datasync, fi), 0)
TIMED(truncate, (const char *path, fuse_off_t size), (path, size), 0)
TIMED(ftruncate, (const char *path, fuse_off_t size, struct fuse_file_info *fi), (path, size, fi), 0)
TIMED(mkdir, (const char *path, fuse_mode_t mode), (path, mode), 0)
TIMED(unlink, (const char *path), (path), 0)
TIMED(rmdir, (const char *path), (path), 0)
TIMED(rename, (const char *from, const char *to), (from, to), 0)
TIMED(symlink, (const char *target, const char *path), (target, path), 0)
TIMED(readlink, (const char *path, char *buf, size_t size), (path, buf, size), 0)
TIMED(readdir, (const char *path, void *buf, fuse_fill_dir_t fill, fuse_off_t off, struct fuse_file_info *fi), (path, buf, fill, off, fi), 0)

static const struct timing *const timings[] = {
	&time_getattr, &time_fgetattr, &time_getpath, &time_utimens, &time_statfs, &time_create, &time_open,
	&time_release, &time_read, &time_write, &time_fsync, &time_truncate, &time_ftruncate, &time_mkdir,
	&time_unlink, &time_rmdir, &time_rename, &time_symlink, &time_readlink, &time_readdir,
};

static const struct fuse_operations ops = {
	.init = op_init,
	.getattr = timed_getattr,
	.fgetattr = timed_fgetattr,
	.getpath = timed_getpath,
	.utimens = timed_utimens,
	.chmod = op_chmod,
	.statfs = timed_statfs,
	.create = timed_create,
	.open = timed_open,
	.release = timed_release,
	.read = timed_read,
	.write = timed_write,
	.fsync = timed_fsync,
	.truncate = timed_truncate,
	.ftruncate = timed_ftruncate,
	.mkdir = timed_mkdir,
	.unlink = timed_unlink,
	.rmdir = timed_rmdir,
	.rename = timed_rename,
	.symlink = timed_symlink,
	.readlink = timed_readlink,
	.readdir = timed_readdir,
};

/* ---- the disk ---- */

static bool ioctl(HANDLE h, DWORD code, void *out, DWORD size)
{
	DWORD n;

	return DeviceIoControl(h, code, NULL, 0, out, size, &n, NULL);
}

static int disk_capacity(struct lkl_disk disk, unsigned long long *res)
{
	GET_LENGTH_INFORMATION len;
	LARGE_INTEGER size;

	if (ioctl(disk.handle, IOCTL_DISK_GET_LENGTH_INFO, &len, sizeof(len)))
		*res = len.Length.QuadPart;
	else if (GetFileSizeEx(disk.handle, &size))
		*res = size.QuadPart;
	else
		return -1;

	return 0;
}

/* The header is the type (1 write, 2 flush), the length and the offset, and the data of a write follows. */
static bool record_event(uint32_t type, uint64_t offset, const void *data, uint32_t len)
{
	struct { uint32_t type, len; uint64_t offset; } head = { type, len, offset };
	DWORD n;

	return record == INVALID_HANDLE_VALUE ||
		(WriteFile(record, &head, sizeof(head), &n, NULL) && n == sizeof(head) &&
		 (!len || (WriteFile(record, data, len, &n, NULL) && n == len)));
}

static bool transfer(HANDLE h, bool write, unsigned long long offset, void *data, DWORD len)
{
	OVERLAPPED ov = { .Offset = (DWORD)offset, .OffsetHigh = (DWORD)(offset >> 32) };
	DWORD n = 0;
	BOOL ok = write ? WriteFile(h, data, len, &n, &ov) : ReadFile(h, data, len, &n, &ov);

	if (ok && n == len)
		return true;
	fprintf(stderr, "disk %s failed at %llu: error %lu, %lu of %lu bytes\n", write ? "write" : "read", offset,
		ok ? 0 : GetLastError(), n, len);

	return false;
}

/*
 * What Linux wants at once is next to each other on the disk, but not in memory. Windows takes long for each request,
 * however small, so make it one.
 */
static char joined[1 << 20] __attribute__((aligned(4096)));
static SRWLOCK joined_lock = SRWLOCK_INIT;

static bool transfer_joined(HANDLE h, bool write, unsigned long long offset, struct lkl_blk_req *req, size_t total)
{
	char *at = joined;
	bool ok;

	AcquireSRWLockExclusive(&joined_lock);
	for (int i = 0; write && i < req->count; at += req->buf[i++].iov_len)
		memcpy(at, req->buf[i].iov_base, req->buf[i].iov_len);
	ok = transfer(h, write, offset, joined, total);
	for (int i = 0; ok && !write && i < req->count; at += req->buf[i++].iov_len)
		memcpy(req->buf[i].iov_base, at, req->buf[i].iov_len);
	ReleaseSRWLockExclusive(&joined_lock);

	return ok;
}

static int do_request(struct lkl_disk disk, struct lkl_blk_req *req)
{
	unsigned long long offset = req->sector * 512;
	bool write = req->type == LKL_DEV_BLK_TYPE_WRITE, join;
	size_t total = 0;
	int i;

	switch (req->type) {
	case LKL_DEV_BLK_TYPE_READ:
	case LKL_DEV_BLK_TYPE_WRITE:
		for (i = 0; i < req->count; i++)
			total += req->buf[i].iov_len;
		join = req->count > 1 && total <= sizeof(joined);
		if (join && !transfer_joined(disk.handle, write, offset, req, total))
			return LKL_DEV_BLK_STATUS_IOERR;
		for (i = 0; i < req->count; i++) {
			struct iovec *b = &req->buf[i];

			if (!join && !transfer(disk.handle, write, offset, b->iov_base, b->iov_len))
				return LKL_DEV_BLK_STATUS_IOERR;
			/* recorded in parts, as a real disk may also have written only some of it when the power goes */
			if (write && !record_event(1, offset, b->iov_base, b->iov_len))
				return LKL_DEV_BLK_STATUS_IOERR;
			offset += b->iov_len;
		}
		return LKL_DEV_BLK_STATUS_OK;
	case LKL_DEV_BLK_TYPE_FLUSH:
	case LKL_DEV_BLK_TYPE_FLUSH_OUT:
		if (!FlushFileBuffers(disk.handle)) {
			fprintf(stderr, "disk flush failed: error %lu\n", GetLastError());
			return LKL_DEV_BLK_STATUS_IOERR;
		}
		return record_event(2, 0, NULL, 0) ? LKL_DEV_BLK_STATUS_OK : LKL_DEV_BLK_STATUS_IOERR;
	}

	return LKL_DEV_BLK_STATUS_UNSUP;
}

static struct timing time_disk[3] = { { .name = "disk read" }, { .name = "disk write" }, { .name = "disk flush" } };

static int timed_request(struct lkl_disk disk, struct lkl_blk_req *req)
{
	LONG64 start = ticks_now();
	long long bytes = 0;
	int kind = req->type == LKL_DEV_BLK_TYPE_READ ? 0 : req->type == LKL_DEV_BLK_TYPE_WRITE ? 1 : 2, ret;

	for (int i = 0; kind < 2 && i < req->count; i++)
		bytes += req->buf[i].iov_len;
	ret = do_request(disk, req);
	took(&time_disk[kind], start, bytes);

	return ret;
}

static int disk_request(struct lkl_disk disk, struct lkl_blk_req *req)
{
	int ret;

	if (record == INVALID_HANDLE_VALUE)
		return timed_request(disk, req);
	/* one at a time, or the order in the record could differ from the real one */
	AcquireSRWLockExclusive(&record_lock);
	ret = timed_request(disk, req);
	ReleaseSRWLockExclusive(&record_lock);

	return ret;
}

static struct lkl_dev_blk_ops disk_ops = { .get_capacity = disk_capacity, .request = disk_request };

static HANDLE open_disk(const char *path, bool ro)
{
	bool device = !strncmp(path, "\\\\.\\", 4) || !strncmp(path, "\\\\?\\", 4);
	/* nobody else may write to it. A partition has to be shared to open it at all, but is locked below. */
	HANDLE h = CreateFileA(path, GENERIC_READ | (ro ? 0 : GENERIC_WRITE),
			       FILE_SHARE_READ | (device ? FILE_SHARE_WRITE : 0), NULL, OPEN_EXISTING, 0, NULL);

	if (h == INVALID_HANDLE_VALUE) {
		fprintf(stderr, "can't open %s: error %lu\n", path, GetLastError());
		return h;
	}
	if (!device)
		return h;

	/* fails if anything else is using the partition, such as another btrfs driver */
	if (!ioctl(h, FSCTL_LOCK_VOLUME, NULL, 0)) {
		fprintf(stderr, "can't lock %s, so something else is using it: error %lu\n", path, GetLastError());
		CloseHandle(h);
		return INVALID_HANDLE_VALUE;
	}
	ioctl(h, FSCTL_DISMOUNT_VOLUME, NULL, 0);
	ioctl(h, FSCTL_ALLOW_EXTENDED_DASD_IO, NULL, 0);

	return h;
}

/* ---- starting and stopping ---- */

static void event_name(char *out, size_t size, const char *drive)
{
	snprintf(out, size, "Global\\linuxbtrfs-stop-%c", toupper((unsigned char)drive[0]));
}

static struct __lkl__kernel_timespec windows_time(void)
{
	struct __lkl__kernel_timespec ts;
	ULARGE_INTEGER now;
	FILETIME ft;

	GetSystemTimePreciseAsFileTime(&ft);
	now.LowPart = ft.dwLowDateTime;
	now.HighPart = ft.dwHighDateTime;
	now.QuadPart -= 116444736000000000ULL;	/* 1601 to 1970 */
	ts.tv_sec = now.QuadPart / 10000000;
	ts.tv_nsec = now.QuadPart % 10000000 * 100;

	return ts;
}

/* Linux only counts from the time it was given, so follow Windows after sleep or when someone sets the clock. */
static DWORD WINAPI follow_clock(void *unused)
{
	while (WaitForSingleObject(stop_event, 5000) == WAIT_TIMEOUT) {
		struct __lkl__kernel_timespec linux_now, now;
		long long ms;

		if (lkl_sys_clock_gettime(LKL_CLOCK_REALTIME, &linux_now))
			continue;
		now = windows_time();
		ms = (now.tv_sec - linux_now.tv_sec) * 1000LL + (now.tv_nsec - linux_now.tv_nsec) / 1000000;
		if (ms > -500 && ms < 500)
			continue;
		if (!lkl_sys_clock_settime(LKL_CLOCK_REALTIME, &now))
			printf("moved the clock by %lld ms\n", ms);
	}

	return 0;
}

static DWORD WINAPI wait_for_stop(void *event)
{
	WaitForSingleObject(event, INFINITE);
	printf("asked to stop\n");
	fuse_exit(the_fuse);

	return 0;
}

static int start_linux(int mem, int disk_id, bool ro, const char *opts)
{
	struct lkl_rlimit64 files = { MAX_FDS, MAX_FDS };
	struct __lkl__kernel_timespec ts;
	long long ret;

	ret = lkl_start_kernel("mem=%dM loglevel=5", mem);
	if (ret) {
		fprintf(stderr, "can't start Linux: %s\n", lkl_strerror(ret));
		return -1;
	}

	ts = windows_time();
	ret = lkl_sys_clock_settime(LKL_CLOCK_REALTIME, &ts);
	if (ret)
		fprintf(stderr, "can't set the clock: %s\n", lkl_strerror(ret));

	ret = lkl_sys_prlimit64(0, LKL_RLIMIT_NOFILE, &files, NULL);
	if (ret)
		fprintf(stderr, "can't raise the limit of open files: %s\n", lkl_strerror(ret));

	reached("Linux started");
	ret = lkl_mount_dev(disk_id, 0, "btrfs", LKL_MS_NOATIME | (ro ? LKL_MS_RDONLY : 0), opts, base, sizeof(base));
	if (ret) {
		fprintf(stderr, "can't mount the disk: %s\n", lkl_strerror(ret));
		lkl_sys_halt();
		return -1;
	}
	base_len = strlen(base);
	root_fd = lkl_sys_open(base, LKL_O_RDONLY, 0);

	return 0;
}

static int stop_linux(int disk_id)
{
	long long ret;
	int left = 0;

	for (uint32_t i = 0; i < files_count; i++) {
		if (files[i]->open) {
			close_file(i);
			left++;
		}
	}
	if (left || files_put_aside)
		printf("closed %d files that were still open. Before, %ld were put aside, and %ld opened again\n",
		       left, files_put_aside, files_reopened);
	lkl_sys_close(root_fd);

	lkl_sys_sync();
	ret = lkl_umount_dev(disk_id, 0, 0, 30000);
	if (ret)
		fprintf(stderr, "can't unmount: %s\n", lkl_strerror(ret));
	reached("unmounted");
	lkl_sys_halt();
	reached("Linux stopped");

	return ret ? -1 : 0;
}

/* ---- crashes: says where, as offsets into this program that addr2line understands ---- */

static LONG CALLBACK report_crash(EXCEPTION_POINTERS *e)
{
	static volatile LONG once;
	const EXCEPTION_RECORD *r = e->ExceptionRecord;
	const char *image = (const char *)GetModuleHandleA(NULL);
	const IMAGE_NT_HEADERS *nt = (const void *)(image + ((const IMAGE_DOS_HEADER *)image)->e_lfanew);
	uintptr_t start = (uintptr_t)image, size = nt->OptionalHeader.SizeOfImage;
	uintptr_t ip = e->ContextRecord->Rip;
	const uintptr_t *sp = (const void *)(e->ContextRecord->Rsp & ~(uintptr_t)7);
	const uintptr_t *end = ((NT_TIB *)NtCurrentTeb())->StackBase;
	static char text[4096];
	int n, found = 0;
	DWORD done;

	if ((r->ExceptionCode != EXCEPTION_ACCESS_VIOLATION && r->ExceptionCode != EXCEPTION_ILLEGAL_INSTRUCTION) ||
	    InterlockedExchange(&once, 1))
		return EXCEPTION_CONTINUE_SEARCH;

	n = snprintf(text, sizeof(text), "\ncrash: code %lx, %s address %llx, thread %lu, at %s%llx\ncrash stack:",
		     r->ExceptionCode, r->NumberParameters && r->ExceptionInformation[0] ? "writing or running" : "reading",
		     r->NumberParameters > 1 ? (unsigned long long)r->ExceptionInformation[1] : 0, GetCurrentThreadId(),
		     ip - start < size ? "+" : "other module ", (unsigned long long)(ip - start < size ? ip - start : ip));
	for (; sp < end && found < 60; sp++) {
		if (*sp - start < size) {
			n += snprintf(text + n, sizeof(text) - n, " +%llx", (unsigned long long)(*sp - start));
			found++;
		}
	}
	n += snprintf(text + n, sizeof(text) - n, "\n");
	WriteFile(GetStdHandle(STD_ERROR_HANDLE), text, n, &done, NULL);

	return EXCEPTION_CONTINUE_SEARCH;
}

static int usage(void)
{
	fprintf(stderr,
		"usage: linuxbtrfs [options] <partition or image> <drive letter:>\n"
		"       linuxbtrfs --stop <drive letter:>\n"
		"  --ro        read-only\n"
		"  --mem=N     memory for Linux in MB (default 512)\n"
		"  --opts=X    btrfs mount options, such as compress=zstd\n"
		"  --files=N   how many files to keep open in Linux (default 8192)\n"
		"  --test      mount and unmount again, without making a drive\n"
		"  --log=X     write messages to this file\n"
		"  --service   set by a Windows service that runs this, so that Windows unmounts it when shutting down\n"
		"  --check=N   for tests: compare every Nth answer about a folder with what Linux says\n"
		"  --record=X  for tests: save every write and flush to this file\n");
	return 2;
}

static int run(int argc, char **argv)
{
	const char *path = NULL, *drive = NULL, *opts = "", *record_path = NULL;
	bool ro = false, test = false, stop = false;
	int mem = 512, disk_id, ret = 1;
	struct lkl_disk disk = { .ops = &disk_ops };
	HANDLE event = NULL, clock = NULL;
	char name[64];

	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--ro")) ro = true;
		else if (!strcmp(argv[i], "--test")) test = true;
		else if (!strcmp(argv[i], "--stop")) stop = true;
		else if (!strncmp(argv[i], "--mem=", 6)) mem = atoi(argv[i] + 6);
		else if (!strncmp(argv[i], "--opts=", 7)) opts = argv[i] + 7;
		else if (!strncmp(argv[i], "--files=", 8)) fds_wanted = atoi(argv[i] + 8);
		else if (!strncmp(argv[i], "--check=", 8)) check_every = atoi(argv[i] + 8);
		else if (!strncmp(argv[i], "--record=", 9)) record_path = argv[i] + 9;
		else if (!strncmp(argv[i], "--log=", 6) || !strcmp(argv[i], "--service")) continue;	/* see main */
		else if (argv[i][0] == '-') return usage();
		else if (!path && !stop) path = argv[i];
		else if (!drive) drive = argv[i];
		else return usage();
	}
	if (stop ? !drive : (!path || (!drive && !test)))
		return usage();
	if (fds_wanted < 32 || fds_wanted > MAX_FDS / 2)
		return usage();
	if (drive && (!isalpha((unsigned char)drive[0]) || strcmp(drive + 1, ":")))
		return usage();

	if (!test) {
		event_name(name, sizeof(name), drive);
		event = stop ? OpenEventA(EVENT_MODIFY_STATE, FALSE, name) : CreateEventA(NULL, TRUE, FALSE, name);
		if (!event || (!stop && GetLastError() == ERROR_ALREADY_EXISTS)) {
			fprintf(stderr, stop ? "%s isn't mounted\n" : "%s is already mounted\n", drive);
			return 1;
		}
		if (stop)
			return SetEvent(event) ? 0 : 1;
		stop_event = event;
	}
	if (record_path) {
		record = CreateFileA(record_path, GENERIC_WRITE, FILE_SHARE_READ, NULL, CREATE_ALWAYS, 0, NULL);
		if (record == INVALID_HANDLE_VALUE) {
			fprintf(stderr, "can't create %s: error %lu\n", record_path, GetLastError());
			return 1;
		}
	}

	printf("linuxbtrfs. Uses WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos, "
	       "https://github.com/winfsp/winfsp\n");

	reached("running");
	disk.handle = open_disk(path, ro);
	if (disk.handle == INVALID_HANDLE_VALUE)
		return 1;

	upcase = (void *)GetProcAddress(GetModuleHandleA("ntdll.dll"), "RtlUpcaseUnicodeChar");
	if (!upcase)
		return 1;
	ret = lkl_init(&lkl_host_ops);
	if (ret < 0) {
		fprintf(stderr, "can't set up LKL: %s\n", lkl_strerror(ret));
		return 1;
	}
	disk_id = lkl_disk_add(&disk);
	if (disk_id < 0) {
		fprintf(stderr, "can't add the disk: %s\n", lkl_strerror(disk_id));
		return 1;
	}
	if (start_linux(mem, disk_id, ro, opts))
		return 1;
	reached("Linux has mounted it");

	ret = 0;
	if (!test) {
		struct fuse_args args = FUSE_ARGS_INIT(0, NULL);
		struct fuse_chan *ch;
		/*
		 * Written like this, Windows' Mount Manager knows the drive. Without that, programs can't ask for the full
		 * path of a file, which git and others do. It needs administrator rights, as does opening the partition.
		 */
		char where[] = "\\\\.\\X:";

		where[4] = toupper((unsigned char)drive[0]);

		fuse_opt_add_arg(&args, "linuxbtrfs");
		/* everyone who is signed in to this PC may do anything with the files, as with a USB stick */
		fuse_opt_add_arg(&args, "-ouid=-1,gid=-1,umask=000,rellinks,dothidden");
		fuse_opt_add_arg(&args, "-oFileSecurity=D:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;AU)");
		fuse_opt_add_arg(&args, "-oExactFileSystemName=btrfs,SectorSize=512,SectorsPerAllocationUnit=8");
		ch = fuse_mount(where, &args);
		the_fuse = ch ? fuse_new(ch, &args, &ops, sizeof(ops), NULL) : NULL;
		if (!the_fuse) {
			fprintf(stderr, "can't make the drive %s\n", drive);
			ret = 1;
		} else {
			CloseHandle(CreateThread(NULL, 0, wait_for_stop, event, 0, NULL));
			clock = CreateThread(NULL, 0, follow_clock, NULL, 0, NULL);
			printf("starting drive %s\n", drive);
			if (fuse_loop_mt(the_fuse)) {
				fprintf(stderr, "WinFsp stopped with an error\n");
				ret = 1;
			}
			fuse_unmount(where, ch);
			SetEvent(event);
			if (clock)
				WaitForSingleObject(clock, INFINITE);	/* it must not call Linux after that has ended */
		}
	}

	if (stop_linux(disk_id))
		ret = 1;
	if (!FlushFileBuffers(disk.handle) && !ro) {
		fprintf(stderr, "the last flush failed: error %lu\n", GetLastError());
		ret = 1;
	}
	CloseHandle(disk.handle);
	reached("disk closed");
	fflush(stdout);
	/* unbuffered, printf gives Windows one character at a time, and each of them can take 15 ms */
	setvbuf(stdout, NULL, _IOFBF, 1 << 14);
	printf("folders: %lld answers from memory, %lld checked, %lld wrong\n", known_used, known_checked, known_wrong);
	for (size_t i = 0; i < sizeof(timings) / sizeof(*timings); i++)
		print_timing(timings[i]);
	for (int i = 0; i < 3; i++)
		print_timing(&time_disk[i]);
	reached("printed");
	printf("%s\n", ret ? "stopped with errors" : "unmounted cleanly");
	fflush(stdout);

	return ret;
}

/*
 * ---- running as a Windows service ----
 *
 * WinFsp wants to be the one that talks to Windows about services, but doesn't ask for time when Windows shuts down.
 * So the service only starts this program again without --service, and asks it to stop when Windows says so.
 */

static int main_argc;
static char **main_argv;
static SERVICE_STATUS_HANDLE service;
static HANDLE service_stop;

static void service_status(DWORD state, DWORD error)
{
	static volatile LONG checkpoint;
	bool pending = state == SERVICE_START_PENDING || state == SERVICE_STOP_PENDING;
	SERVICE_STATUS st = {
		.dwServiceType = SERVICE_WIN32_OWN_PROCESS,
		.dwCurrentState = state,
		.dwControlsAccepted = state == SERVICE_RUNNING ? SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_PRESHUTDOWN : 0,
		.dwWin32ExitCode = error,
		.dwCheckPoint = pending ? InterlockedIncrement(&checkpoint) : 0,
		.dwWaitHint = pending ? 120000 : 0,
	};

	SetServiceStatus(service, &st);
}

static DWORD WINAPI service_control(DWORD control, DWORD type, void *data, void *context)
{
	switch (control) {
	case SERVICE_CONTROL_STOP:
	case SERVICE_CONTROL_PRESHUTDOWN:
		printf(control == SERVICE_CONTROL_STOP ? "service: stopping\n" : "service: Windows is shutting down\n");
		service_status(SERVICE_STOP_PENDING, 0);
		SetEvent(service_stop);
		return NO_ERROR;
	case SERVICE_CONTROL_INTERROGATE:
		return NO_ERROR;
	}

	return ERROR_CALL_NOT_IMPLEMENTED;
}

/* Windows only waits 10 seconds for a service when shutting down, unless it asks for more. */
static void ask_for_time(const char *name)
{
	SERVICE_PRESHUTDOWN_INFO info = { .dwPreshutdownTimeout = 120000 };
	SC_HANDLE scm = OpenSCManagerA(NULL, NULL, SC_MANAGER_CONNECT);
	SC_HANDLE s = scm ? OpenServiceA(scm, name, SERVICE_CHANGE_CONFIG) : NULL;

	if (!s || !ChangeServiceConfig2A(s, SERVICE_CONFIG_PRESHUTDOWN_INFO, &info))
		fprintf(stderr, "can't ask for more time at shutdown: error %lu\n", GetLastError());
	if (s)
		CloseServiceHandle(s);
	if (scm)
		CloseServiceHandle(scm);
}

static HANDLE start_child(void)
{
	STARTUPINFOA si = { .cb = sizeof(si) };
	PROCESS_INFORMATION pi;
	char exe[MAX_PATH], line[8192];
	int n;

	if (!GetModuleFileNameA(NULL, exe, sizeof(exe)))
		return NULL;
	n = snprintf(line, sizeof(line), "\"%s\"", exe);
	for (int i = 1; i < main_argc && n < (int)sizeof(line); i++)
		if (strcmp(main_argv[i], "--service"))
			n += snprintf(line + n, sizeof(line) - n, " \"%s\"", main_argv[i]);
	if (n >= (int)sizeof(line) || !CreateProcessA(exe, line, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi))
		return NULL;
	CloseHandle(pi.hThread);

	return pi.hProcess;
}

static VOID WINAPI service_main(DWORD argc, char **argv)
{
	const char *drive = main_argv[main_argc - 1];
	char name[64], root[] = "X:\\", fs[32];
	bool running = false, stopping = false;
	DWORD code = 1;
	HANDLE child;

	service_stop = CreateEventA(NULL, TRUE, FALSE, NULL);
	service = RegisterServiceCtrlHandlerExA(argv[0], service_control, NULL);
	if (!service)
		return;
	service_status(SERVICE_START_PENDING, 0);
	ask_for_time(argv[0]);

	root[0] = drive[0];
	event_name(name, sizeof(name), drive);
	child = start_child();
	if (!child)
		fprintf(stderr, "service: can't start the program: error %lu\n", GetLastError());

	while (child) {
		HANDLE wait[2] = { child, service_stop };
		DWORD w = WaitForMultipleObjects(stopping ? 1 : 2, wait, FALSE, running && !stopping ? INFINITE : 250);

		if (w == WAIT_OBJECT_0) {
			GetExitCodeProcess(child, &code);
			if (code || !stopping)
				fprintf(stderr, "service: the program ended with code %lx\n", code);
			break;
		}
		if (w == WAIT_OBJECT_0 + 1) {
			HANDLE event = OpenEventA(EVENT_MODIFY_STATE, FALSE, name);

			if (event) {
				SetEvent(event);
				CloseHandle(event);
				stopping = true;
			} else {
				Sleep(100);
			}
		}
		if (!running && !stopping && GetVolumeInformationA(root, NULL, 0, NULL, NULL, NULL, fs, sizeof(fs)) &&
		    !strcmp(fs, "btrfs")) {
			running = true;
			service_status(SERVICE_RUNNING, 0);
		} else if (!running || stopping) {
			service_status(stopping ? SERVICE_STOP_PENDING : SERVICE_START_PENDING, 0);
		}
	}
	/* ending on its own is a failure too */
	service_status(SERVICE_STOPPED, code || !stopping ? ERROR_GEN_FAILURE : 0);
}

int main(int argc, char **argv)
{
	static const SERVICE_TABLE_ENTRYA table[] = { { "", service_main }, { NULL, NULL } };
	bool as_service = false;

	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--service")) {
			as_service = true;
		} else if (!strncmp(argv[i], "--log=", 6)) {
			if (!freopen(argv[i] + 6, "a", stdout) || !freopen(argv[i] + 6, "a", stderr))
				return 1;
			/* LKL prints to number 1, which a service doesn't have */
			if (_fileno(stdout) != 1)
				_dup2(_fileno(stdout), 1);
			SetStdHandle(STD_ERROR_HANDLE, (HANDLE)_get_osfhandle(_fileno(stderr)));	/* for report_crash */
		}
	}
	setvbuf(stdout, NULL, _IONBF, 0);
	setvbuf(stderr, NULL, _IONBF, 0);
	AddVectoredExceptionHandler(1, report_crash);

	if (!as_service)
		return run(argc, argv);

	if (argc < 4)
		return usage();
	main_argc = argc;
	main_argv = argv;
	if (!StartServiceCtrlDispatcherA(table)) {
		fprintf(stderr, "--service only works when Windows starts it as a service: error %lu\n", GetLastError());
		return 1;
	}

	return 0;
}
