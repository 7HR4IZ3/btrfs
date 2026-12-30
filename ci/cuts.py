#!/usr/bin/env python3
"""Cuts the power at many random points of a recorded run, and lets Linux check each of the resulting disks. Run as root.

A real drive may hold everything back that was written since the last flush, and write it in any order. So for each cut,
everything before the last flush is on the disk, and of the writes after that a random part is, down to 4 KB blocks.

Usage: cuts.py <untouched disk, raw> <record> <journal> <folder inside the disk> <number of cuts> <seed>
"""
import bisect, hashlib, os, random, struct, subprocess, sys, tempfile, threading, time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor

disk, record_path, journal_path, folder, count, seed = sys.argv[1:7]
count = int(count)
rnd = random.Random(int(seed))
tmp = tempfile.mkdtemp(dir=os.environ.get('CUTS_DIR'))
SUPER = 65536
NOISE = 'unable to release extent buffer'   # ignored only if the untouched disk gives it too
noisy = False
mounting = threading.Lock()


def sh(*args, timeout=300):
    r = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout, text=True, errors='replace')
    return r.returncode, r.stdout


# ---- what was recorded: (type, offset, length, position of the data), and where each event ends
events, ends = [], []
rec = open(record_path, 'rb')
size = os.path.getsize(record_path)
pos = 0
while pos + 16 <= size:
    rec.seek(pos)
    kind, length, offset = struct.unpack('<IIQ', rec.read(16))
    assert kind in (1, 2), f'bad event at {pos}'
    if pos + 16 + length > size:
        break
    events.append((kind, offset, length, pos + 16))
    pos += 16 + length
    ends.append(pos)
rec_fd = rec.fileno()
flushes = [i for i, e in enumerate(events) if e[0] == 2]
supers = [i for i, e in enumerate(events) if e[0] == 1 and e[1] <= SUPER < e[1] + e[2]]

# ---- what must be there
journal = []
for line in open(journal_path, encoding='utf-8'):
    kind, at, what, name = line.rstrip('\n').split(' ', 3)
    journal.append((kind, int(at), what, name))
# the disk doesn't start inside the recording, so begin once there is something to lose
first = bisect.bisect_left(ends, journal[0][1])
print(f'{len(events)} events, {len(flushes)} flushes, {len(supers)} superblock writes, {len(journal)} journal lines, '
      f'{size >> 20} MB; largest gap between flushes: {max(b - a for a, b in zip(flushes, flushes[1:]))} writes')


def write(fd, event, keep=lambda: True):
    kind, offset, length, at = event
    if kind != 1:
        return
    data = os.pread(rec_fd, length, at)
    for i in range(0, length, 4096):
        if keep():
            os.pwrite(fd, data[i:i + 4096], offset + i)


def check_files(root, position):
    """Returns what is wrong with the files, for a cut at this position of the record."""
    wrong, seen = [], Counter()
    hashes, exists, lines = {}, set(), {}
    for kind, at, what, name in journal:
        if kind == 'version':
            hashes.setdefault(name, set()).add(what)   # a later one can already be there, never something else
        if at > position:
            continue
        if kind == 'exists':
            exists.add(name)
        elif kind == 'log':
            lines[name] = max(lines.get(name, 0), int(what))
        elif kind == 'file':
            seen['files'] += 1
            try:
                with open(f'{root}/{name}', 'rb') as f:
                    if hashlib.sha256(f.read()).hexdigest() != what:
                        wrong.append(f'{name} has wrong contents')
            except OSError as e:
                wrong.append(f'{name}: {e.strerror}')
    for name in exists:
        seen['replaced'] += 1
        try:
            with open(f'{root}/{name}', 'rb') as f:
                if hashlib.sha256(f.read()).hexdigest() not in hashes[name]:
                    wrong.append(f'{name} is not one of its versions')
        except OSError as e:
            wrong.append(f'{name}: {e.strerror}')
    for name, n in lines.items():
        seen['logs'] += 1
        want = b''.join(b'%s:%08d\n' % (name[3:-4].encode(), i) for i in range(n))
        try:
            with open(f'{root}/{name}', 'rb') as f:
                if f.read(len(want)) != want:
                    wrong.append(f'{name} lost some of its {n} lines')
        except OSError as e:
            wrong.append(f'{name}: {e.strerror}')
    return wrong, seen


def check(image, position):
    """Returns (problems, counts of what was looked at)."""
    problems, seen = [], Counter()
    try:
        code, out = sh('btrfs', 'check', '--readonly', image)
        if code:
            problems.append('btrfs check before mounting: ' + ' / '.join(out.splitlines()[-6:]))
        with mounting:   # they all have the same ID, so one at a time
            mnt = tempfile.mkdtemp(dir=tmp)
            sh('btrfs', 'device', 'scan', '--forget')
            sh('dmesg', '-C')
            code, out = sh('mount', '-o', 'loop', image, mnt)
            if code:
                problems.append("won't mount: " + out.strip())
            else:
                wrong, seen = check_files(f'{mnt}/{folder}', position)
                problems += wrong[:5] + ([f'and {len(wrong) - 5} more files'] if len(wrong) > 5 else [])
                code, out = sh('umount', mnt)
                if code:
                    problems.append('umount: ' + out.strip())
            log = [l for l in sh('dmesg')[1].splitlines() if 'BTRFS' in l and any(w in l for w in ('error', 'critical', 'warning', 'forced'))]
            problems += [l for l in log if not (NOISE in l and noisy)][:4]
            os.rmdir(mnt)
        code, out = sh('btrfs', 'check', '--check-data-csum', image)
        if code:
            problems.append('btrfs check after mounting: ' + ' / '.join(out.splitlines()[-6:]))
    except Exception as e:
        problems.append(f'{type(e).__name__}: {e}')
    finally:
        os.unlink(image)
    return problems, seen


def untouched():
    """Mounts the disk that Windows never saw, and returns what Linux says about that."""
    mnt = tempfile.mkdtemp(dir=tmp)
    sh('cp', '--sparse=always', disk, f'{tmp}/untouched.raw')
    sh('dmesg', '-C')
    code, out = sh('mount', '-o', 'loop', f'{tmp}/untouched.raw', mnt)
    assert not code, out
    sh('find', mnt, '-type', 'f', '-exec', 'cat', '{}', '+')
    sh('umount', mnt)
    os.unlink(f'{tmp}/untouched.raw')
    return sh('dmesg')[1]


noisy = NOISE in untouched()

# ---- the cuts: half of them anywhere, half around the moment a superblock is written
near = [i for i in supers if i > first]
cuts = sorted(rnd.randrange(first, len(events)) if n % 2 or not near else
              min(len(events) - 1, max(first, rnd.choice(near) + rnd.randint(-3, 2))) for n in range(count))
state = f'{tmp}/state.raw'
sh('cp', '--sparse=always', disk, state)
state_fd = os.open(state, os.O_RDWR)
slots = threading.Semaphore(6)   # each disk takes space until it's checked
pool = ThreadPoolExecutor(4)
jobs, applied = [], 0
started = time.time()


def submit(image, position):
    def work():
        try:
            return check(image, position)
        finally:
            slots.release()
    return pool.submit(work)


for n, cut in enumerate(cuts):
    k = bisect.bisect_right(flushes, cut)
    safe = flushes[k - 1] + 1 if k else 0        # everything before this is certainly on the disk
    for i in range(applied, safe):
        write(state_fd, events[i])
    applied = max(applied, safe)
    slots.acquire()
    image = f'{tmp}/cut{n}.raw'
    sh('cp', '--sparse=always', state, image)
    how = ['none of', 'all of', 'some of', 'pieces of', 'pieces of'][rnd.randrange(5)]
    pending = [e for e in events[safe:cut + 1] if e[0] == 1]
    fd = os.open(image, os.O_RDWR)
    for e in pending:
        if how == 'all of' or how == 'pieces of' or (how == 'some of' and rnd.random() < 0.5):
            write(fd, e, (lambda: rnd.random() < 0.5) if how == 'pieces of' else (lambda: True))
    os.close(fd)
    jobs.append((f'cut {n} at event {cut}, {how} {len(pending)} unflushed writes', submit(image, ends[cut])))

bad, seen, unflushed, details = 0, Counter(), 0, []
for what, job in jobs:
    problems, s = job.result()
    seen += s
    unflushed += not what.endswith(' 0 unflushed writes')
    if problems:
        bad += 1
        if bad <= 6:
            details.append(f'BAD {what}')
            details += ['    ' + p[:400] for p in problems]
print(f'cuts={len(jobs)} bad={bad} with_unflushed_writes={unflushed} checked: ' + ', '.join(f'{v} {k}' for k, v in seen.items())
      + f' ({time.time() - started:.0f} s)')

# ---- would this notice a drive that ignores flushes? If not, the result above means nothing.
caught, control = 0, []
for n in range(6):
    cut = rnd.choice(near)
    slots.acquire()
    image = f'{tmp}/control{n}.raw'
    sh('cp', '--sparse=always', disk, image)
    fd = os.open(image, os.O_RDWR)
    for i in range(cut + 1):
        # the superblock arrives, and a tenth of what was written shortly before it doesn't
        write(fd, events[i], lambda: i < cut - 400 or i == cut or rnd.random() < 0.9)
    os.close(fd)
    control.append(submit(image, ends[cut]))
caught = sum(bool(c.result()[0]) for c in control)
print(f'control: noticed {caught} of {len(control)} disks that ignored flushes')
print('\n'.join(details))
sys.exit(1 if bad or caught < 4 else 0)
