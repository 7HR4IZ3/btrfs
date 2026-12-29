// Workload for issue #838. Kept to C# 5 / .NET Framework APIs so it also runs in Windows PowerShell.
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public static class Stress {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool MoveFileExW(string from, string to, uint flags);

    const uint MOVEFILE_REPLACE_EXISTING = 1;

    [StructLayout(LayoutKind.Sequential)]
    struct UnicodeString { public ushort Length, MaximumLength; public IntPtr Buffer; }

    [StructLayout(LayoutKind.Sequential)]
    struct ObjectAttributes {
        public int Length; public IntPtr RootDirectory, ObjectName; public uint Attributes;
        public IntPtr SecurityDescriptor, SecurityQualityOfService;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct IoStatusBlock { public IntPtr Status, Information; }

    [DllImport("ntdll.dll")]
    static extern int NtCreateFile(out SafeFileHandle handle, uint access, ref ObjectAttributes oa, out IoStatusBlock iosb,
                                   ref long allocationSize, uint attributes, uint share, uint disposition, uint options,
                                   IntPtr ea, uint eaLength);

    [DllImport("ntdll.dll")]
    static extern int NtWriteFile(SafeFileHandle handle, IntPtr evt, IntPtr apc, IntPtr apcContext, out IoStatusBlock iosb,
                                  IntPtr buffer, uint length, ref long offset, IntPtr key);

    // Open-or-create for writing, sharing everything. Unlike FileStream this can preallocate, and allows streams.
    static FileStream NtOpenIf(string path, long allocationSize) {
        return new FileStream(NtOpen(path, allocationSize, 0x40000000, 0), FileAccess.Write); // GENERIC_WRITE
    }

    static SafeFileHandle NtOpen(string path, long allocationSize, uint access, uint options) {
        string nt = "\\??\\" + path;
        IntPtr buf = Marshal.StringToHGlobalUni(nt), name = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(UnicodeString)));
        try {
            var us = new UnicodeString();
            us.Length = (ushort)(nt.Length * 2); us.MaximumLength = us.Length; us.Buffer = buf;
            Marshal.StructureToPtr(us, name, false);

            var oa = new ObjectAttributes();
            oa.Length = Marshal.SizeOf(typeof(ObjectAttributes)); oa.ObjectName = name; oa.Attributes = 0x40; // case-insensitive

            SafeFileHandle h; IoStatusBlock iosb;
            // SYNCHRONIZE, FILE_OPEN_IF, FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT
            int status = NtCreateFile(out h, access | 0x100000, ref oa, out iosb, ref allocationSize, 0x80, 7, 3, options | 0x60,
                                      IntPtr.Zero, 0);
            if (status < 0) throw new IOException("NtCreateFile", status);
            return h;
        } finally { Marshal.FreeHGlobal(name); Marshal.FreeHGlobal(buf); }
    }

    static int errors;
    static readonly Dictionary<string, int> errorKinds = new Dictionary<string, int>();

    static void Note(string op, Exception e) {
        Interlocked.Increment(ref errors);
        string k = op + ": " + e.GetType().Name + " 0x" + e.HResult.ToString("x8");
        lock (errorKinds) {
            int n;
            errorKinds.TryGetValue(k, out n);
            errorKinds[k] = n + 1;
        }
    }

    public static string ErrorReport() {
        var sb = new StringBuilder("unexpected I/O errors: " + errors);
        lock (errorKinds) {
            foreach (var kv in errorKinds)
                sb.Append("\n  " + kv.Value + " x " + kv.Key);
        }
        return sb.ToString();
    }

    public static int Errors { get { return errors; } }

    static void RunThreads(int count, Action<int> body) {
        var threads = new List<Thread>();
        for (int i = 0; i < count; i++) {
            int id = i;
            var t = new Thread(delegate() {
                try { body(id); } catch (Exception e) { Note("thread", e); }
            });
            t.IsBackground = true;
            t.Start();
            threads.Add(t);
        }

        // nothing here should take minutes, so if it does then the driver has locked up
        var end = DateTime.UtcNow.AddMinutes(8);
        foreach (var t in threads) {
            var left = end - DateTime.UtcNow;
            if (!t.Join(left > TimeSpan.Zero ? left : TimeSpan.Zero)) throw new TimeoutException("a thread is stuck in the driver");
        }
    }

    static byte[] RandomBytes(Random r, int len) {
        var b = new byte[len];
        r.NextBytes(b);
        return b;
    }

    // Create, overwrite, truncate, preallocate, rename and delete files of mixed sizes.
    public static void Churn(string dir, int threads, int ops, int seed) {
        Directory.CreateDirectory(dir);

        RunThreads(threads, delegate(int id) {
            var r = new Random(seed + id);
            string mine = Path.Combine(dir, "Thread" + id);
            Directory.CreateDirectory(mine);
            var files = new List<string>();
            int next = 0;

            for (int i = 0; i < ops; i++) {
                int op = files.Count < 20 ? 0 : r.Next(100);
                string what = "";

                try {
                    if (op < 40) {
                        what = "create";
                        string fn = Path.Combine(mine, "File_" + (next++) + ".Dat");
                        int len = r.Next(10) == 0 ? r.Next(1 << 20, 4 << 20) : r.Next(0, 200000);
                        File.WriteAllBytes(fn, RandomBytes(r, len));
                        files.Add(fn);
                    } else {
                        int n = r.Next(files.Count);
                        string fn = files[n];

                        if (op < 55) {
                            what = "overwrite";
                            using (var f = new FileStream(fn, FileMode.Open, FileAccess.Write)) {
                                f.Position = r.Next(0, 100000);
                                var b = RandomBytes(r, r.Next(1, 100000));
                                f.Write(b, 0, b.Length);
                            }
                        } else if (op < 62) {
                            what = "resize";
                            using (var f = new FileStream(fn, FileMode.Open, FileAccess.Write))
                                f.SetLength(r.Next(0, 500000));
                        } else if (op < 72) {
                            what = "rename";
                            string to = Path.Combine(mine, "Renamed_" + (next++) + ".Dat");
                            File.Move(fn, to);
                            files[n] = to;
                        } else {
                            what = "delete";
                            File.Delete(fn);
                            files.RemoveAt(n);
                        }
                    }
                } catch (Exception e) {
                    Note(what, e);
                }
            }
        });
    }

    // Many threads create the same new name at once. Exactly one may win each time.
    public static string RaceCreate(string dir, int threads, int rounds) {
        Directory.CreateDirectory(dir);
        var wins = new int[rounds];

        using (var barrier = new Barrier(threads)) {
            RunThreads(threads, delegate(int id) {
                for (int i = 0; i < rounds; i++) {
                    barrier.SignalAndWait();
                    try {
                        using (var f = new FileStream(Path.Combine(dir, "Race_" + i + ".Tmp"), FileMode.CreateNew,
                                                      FileAccess.Write, FileShare.ReadWrite | FileShare.Delete)) {
                            f.WriteByte((byte)id);
                        }
                        Interlocked.Increment(ref wins[i]);
                    } catch (IOException) { // the losers
                    } catch (UnauthorizedAccessException) {
                    }
                }
            });
        }

        int none = 0, several = 0;
        foreach (int w in wins) {
            if (w == 0) none++;
            else if (w > 1) several++;
        }

        return "rounds=" + rounds + " several_winners=" + several + " no_winner=" + none;
    }

    // Many threads open-or-create the same new name at once, in two spellings. All must succeed, on one file.
    public static string RaceOpen(string dir, int threads, int rounds) {
        Directory.CreateDirectory(dir);
        int failed = 0;
        var wrote = new bool[rounds, threads];

        using (var barrier = new Barrier(threads)) {
            RunThreads(threads, delegate(int id) {
                for (int i = 0; i < rounds; i++) {
                    barrier.SignalAndWait();
                    try {
                        string name = (id % 2 == 0 ? "Open_" : "OPEN_") + i + ".Tmp";
                        using (var f = new FileStream(Path.Combine(dir, name), FileMode.OpenOrCreate,
                                                      FileAccess.Write, FileShare.ReadWrite | FileShare.Delete)) {
                            f.Position = id;
                            f.WriteByte((byte)(id + 1));
                        }
                        wrote[i, id] = true;
                    } catch (Exception e) {
                        Interlocked.Increment(ref failed);
                        Note("race open", e);
                    }
                }
            });
        }

        // every thread wrote its own byte, so one shared file must hold all of them
        int files = 0, wrong = 0;
        foreach (string fn in Directory.GetFiles(dir)) {
            files++;
            var b = File.ReadAllBytes(fn);
            bool ok = b.Length == threads;
            for (int i = 0; ok && i < threads; i++) ok = b[i] == i + 1;
            if (!ok) wrong++;
        }

        return "rounds=" + rounds + " files=" + files + " failed_opens=" + failed + " wrong_contents=" + wrong
               + " lost_writes=" + CountLost(wrote, delegate(int i) { return File.ReadAllBytes(Path.Combine(dir, "Open_" + i + ".Tmp")); });
    }

    // How many bytes are missing whose writer was told that all went well?
    static int CountLost(bool[,] wrote, Func<int, byte[]> read) {
        int lost = 0;
        for (int i = 0; i < wrote.GetLength(0); i++) {
            byte[] b;
            try { b = read(i); } catch (Exception e) { Note("read back", e); b = new byte[0]; }
            for (int id = 0; id < wrote.GetLength(1); id++)
                if (wrote[i, id] && (b.Length <= id || b[id] != id + 1)) lost++;
        }
        return lost;
    }

    // The same, but asking for space up front. The losers must give theirs back.
    public static string RacePrealloc(string dir, int threads, int rounds) {
        Directory.CreateDirectory(dir);
        return RaceNt(dir, threads, rounds, 256 << 10, "");
    }

    // The same, on a stream of a file that doesn't exist yet. Locks up the original driver.
    public static string RaceStream(string dir, int threads, int rounds) {
        Directory.CreateDirectory(dir);
        return RaceNt(dir, threads, rounds, 0, ":Stream");
    }

    static string RaceNt(string dir, int threads, int rounds, long alloc, string suffix) {
        int failed = 0;
        var wrote = new bool[rounds, threads];

        using (var barrier = new Barrier(threads)) {
            RunThreads(threads, delegate(int id) {
                for (int i = 0; i < rounds; i++) {
                    barrier.SignalAndWait();
                    try {
                        string name = (id % 2 == 0 ? "Nt_" + i + ".Tmp" + suffix : "NT_" + i + ".TMP" + suffix.ToUpperInvariant());
                        using (var f = NtOpenIf(dir + "\\" + name, alloc)) {
                            f.Position = id;
                            f.WriteByte((byte)(id + 1));
                        }
                        wrote[i, id] = true;
                    } catch (Exception e) {
                        Interlocked.Increment(ref failed);
                        Note("race nt" + suffix, e);
                    }
                }
            });
        }

        return "rounds=" + rounds + " files=" + Directory.GetFiles(dir).Length + " failed_opens=" + failed
               + " lost_writes=" + CountLost(wrote, delegate(int i) {
                   using (var h = CreateFileW(dir + "\\Nt_" + i + ".Tmp" + suffix, 0x80000000, 7, IntPtr.Zero, 3, 0, IntPtr.Zero)) {
                       if (h.IsInvalid) throw new IOException("CreateFile", Marshal.GetHRForLastWin32Error());
                       using (var f = new FileStream(h, FileAccess.Read)) {
                           var b = new byte[threads];
                           int n = f.Read(b, 0, threads);
                           Array.Resize(ref b, n);
                           return b;
                       }
                   }
               });
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);

    // Threads keep opening, writing one byte to and closing the same few files, so that one is often
    // closing its last handle just as another starts to write.
    // With keepOpen, another handle to each file stays open, so none of the closes is the last one.
    public static string RaceWrite(string dir, int files, int threads, int rounds, bool keepOpen) {
        Directory.CreateDirectory(dir);
        int failed = 0, lost = 0;
        var wrote = new bool[threads, rounds];
        var lostPages = new HashSet<string>();
        var kept = new List<FileStream>();

        for (int i = 0; i < files; i++) {
            string p = Path.Combine(dir, "Write_" + i + ".Bin");
            File.WriteAllBytes(p, new byte[threads * rounds]);
            if (keepOpen) kept.Add(new FileStream(p, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete));
        }

        RunThreads(threads, delegate(int id) {
            for (int i = 0; i < rounds; i++) {
                try {
                    using (var f = new FileStream(Path.Combine(dir, "Write_" + (i % files) + ".Bin"), FileMode.Open,
                                                  FileAccess.Write, FileShare.ReadWrite | FileShare.Delete)) {
                        f.Position = id * rounds + i;
                        f.WriteByte(1);
                    }
                    wrote[id, i] = true;
                } catch (Exception e) {
                    Interlocked.Increment(ref failed);
                    Note("race write", e);
                }
            }
        });

        foreach (var f in kept) f.Dispose();

        for (int n = 0; n < files; n++) {
            var b = File.ReadAllBytes(Path.Combine(dir, "Write_" + n + ".Bin"));
            for (int id = 0; id < threads; id++)
                for (int i = n; i < rounds; i += files)
                    if (wrote[id, i] && b[id * rounds + i] != 1) {
                        lost++;
                        lostPages.Add(n + ":" + (id * rounds + i) / 4096);
                    }
        }

        return "writes=" + (threads * rounds) + " failed_opens=" + failed + " lost_writes=" + lost + " lost_pages=" + lostPages.Count;
    }

    static void NtWrite(SafeFileHandle h, IntPtr buffer, int length, long offset) {
        IoStatusBlock iosb;
        int status = NtWriteFile(h, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, out iosb, buffer, (uint)length, ref offset, IntPtr.Zero);
        if (status < 0) throw new IOException("NtWriteFile", status);
    }

    // Threads append records to the same file, like programs sharing a log. None may overwrite another.
    public static string RaceAppend(string dir, int threads, int rounds) {
        const int size = 40;
        Directory.CreateDirectory(dir);
        string p = Path.Combine(dir, "Append.Log");
        File.WriteAllBytes(p, new byte[0]);
        int failed = 0;

        RunThreads(threads, delegate(int id) {
            IntPtr b = Marshal.AllocHGlobal(size);
            using (var h = NtOpen(p, 0, 4, 0)) { // FILE_APPEND_DATA
                for (int i = 0; i < rounds; i++) {
                    Marshal.Copy(Encoding.ASCII.GetBytes((id + ":" + i).PadRight(size - 1) + "\n"), 0, b, size);
                    try { NtWrite(h, b, size, -1); } catch (Exception e) { Interlocked.Increment(ref failed); Note("append", e); }
                }
            }
            Marshal.FreeHGlobal(b);
        });

        var all = File.ReadAllBytes(p);
        var seen = new HashSet<string>();
        for (int i = 0; i + size <= all.Length; i += size) seen.Add(Encoding.ASCII.GetString(all, i, size));
        seen.RemoveWhere(delegate(string s) { return s.IndexOf(':') < 0; });
        return "writes=" + (threads * rounds) + " failed=" + failed + " lost_writes=" + (threads * rounds - failed - seen.Count)
               + " length_wrong_by=" + (all.Length - (long)size * (threads * rounds - failed));
    }

    // Half the threads bypass the cache and half use it, each writing its own 512 bytes of every page,
    // while another thread keeps reading.
    public static string RaceUncached(string dir, int threads, int pages) {
        const int sector = 512, page = 4096;
        Directory.CreateDirectory(dir);
        string p = Path.Combine(dir, "Uncached.Bin");
        File.WriteAllBytes(p, new byte[pages * page]);
        int failed = 0;
        bool done = false;

        var reader = new Thread(delegate() {
            var b = new byte[page * 16];
            var r = new Random(1);
            try {
                using (var f = new FileStream(p, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, page * 16))
                    while (!Volatile.Read(ref done)) { f.Position = (long)r.Next(pages) * page; f.Read(b, 0, b.Length); }
            } catch (Exception e) { Note("uncached reader", e); }
        });
        reader.IsBackground = true;
        reader.Start();

        RunThreads(threads, delegate(int id) {
            IntPtr raw = Marshal.AllocHGlobal(page * 2), b = new IntPtr((raw.ToInt64() + page - 1) & ~(long)(page - 1));
            for (int i = 0; i < sector; i++) Marshal.WriteByte(b, i, (byte)(id + 1));
            using (var h = NtOpen(p, 0, 2, id % 2 == 0 ? 8u : 0u)) { // FILE_WRITE_DATA, FILE_NO_INTERMEDIATE_BUFFERING
                for (int i = 0; i < pages; i++) {
                    try { NtWrite(h, b, sector, (long)i * page + id * sector); }
                    catch (Exception e) { Interlocked.Increment(ref failed); Note("uncached", e); }
                }
            }
            Marshal.FreeHGlobal(raw);
        });

        Volatile.Write(ref done, true);
        if (!reader.Join(60000)) throw new TimeoutException("the reader is stuck in the driver");

        var all = File.ReadAllBytes(p);
        int lostCached = 0, lostUncached = 0;
        for (int i = 0; i < pages; i++)
            for (int id = 0; id < threads; id++)
                if (all[i * page + id * sector] != id + 1 || all[i * page + id * sector + sector - 1] != id + 1) {
                    if (id % 2 == 0) lostUncached++; else lostCached++;
                }
        return "writes=" + (threads * pages) + " failed=" + failed + " lost_cached=" + lostCached + " lost_uncached=" + lostUncached;
    }

    // Files given more space than they use. Each is written, emptied or never touched, and then
    // deleted at once, deleted once it's on the disk, or written to again and kept.
    public static string PreallocDelete(string dir, int files) {
        Directory.CreateDirectory(dir);
        int atOnce = 0, later = 0, rewritten = 0;

        for (int i = 0; i < files; i++) {
            string p = Path.Combine(dir, "Prealloc_" + i + ".Part");
            try {
                using (var f = NtOpenIf(p, 1 << 20)) {
                    if (i % 3 != 0) {
                        f.Write(new byte[5000], 0, 5000);
                        f.Flush();
                    }
                    if (i % 3 == 1) f.SetLength(0);
                }
                if (i / 3 % 3 == 0) { File.Delete(p); atOnce++; }
            } catch (Exception e) { Note("prealloc", e); }
        }

        Thread.Sleep(15000); // let it reach the disk, and the driver forget about the files

        for (int i = 0; i < files; i++) {
            string p = Path.Combine(dir, "Prealloc_" + i + ".Part");
            try {
                if (i / 3 % 3 == 1) { File.Delete(p); later++; }
                else if (i / 3 % 3 == 2) { WriteInPlace(p, 5000); rewritten++; }
            } catch (Exception e) { Note("prealloc second pass", e); }
        }
        return "deleted_at_once=" + atOnce + " deleted_later=" + later + " rewritten=" + rewritten;
    }

    static void WriteInPlace(string path, int length) {
        using (var f = new FileStream(path, FileMode.Open, FileAccess.Write))
            f.Write(RandomBytes(new Random(length), length), 0, length);
    }

    // The same for files that Linux preallocated before Windows ever saw them.
    public static string LinuxPrealloc(string dir) {
        var files = Directory.GetFiles(dir);
        Array.Sort(files, StringComparer.Ordinal);
        for (int i = 0; i < files.Length; i++) {
            try {
                if (i % 4 == 0) File.Delete(files[i]);
                else if (i % 4 == 1) WriteInPlace(files[i], 5000);
                else if (i % 4 == 2) File.WriteAllBytes(files[i], new byte[9000]);
            } catch (Exception e) { Note("linux prealloc", e); }
        }
        return "files=" + files.Length;
    }

    // How long an ordinary open, write and close takes when nothing else is using the file.
    public static string OpenWriteClose(string dir, int rounds) {
        Directory.CreateDirectory(dir);
        string p = Path.Combine(dir, "Timing.Bin");
        File.WriteAllBytes(p, new byte[rounds]);
        var t = System.Diagnostics.Stopwatch.StartNew();
        for (int i = 0; i < rounds; i++) {
            using (var f = new FileStream(p, FileMode.Open, FileAccess.Write)) {
                f.Position = i;
                f.WriteByte(1);
            }
        }
        double ms = t.Elapsed.TotalMilliseconds;
        int lost = 0;
        foreach (byte x in File.ReadAllBytes(p)) if (x != 1) lost++;
        return "rounds=" + rounds + " ms_each=" + (ms / rounds).ToString("0.00") + " lost_writes=" + lost;
    }

    [DllImport("ntdll.dll")]
    static extern int NtQuerySystemInformation(int cls, IntPtr buf, int length, out int needed);

    // How much kernel memory each of these pool tags has in use: live allocations / MB
    public static string PoolTags(string tags) {
        int size = 1 << 20, needed;
        IntPtr b = Marshal.AllocHGlobal(size);
        try {
            while (true) {
                int status = NtQuerySystemInformation(0x16, b, size, out needed); // SystemPoolTagInformation
                if (status == 0) break;
                if (status != unchecked((int)0xC0000004)) throw new IOException("NtQuerySystemInformation", status);
                size *= 2;
                Marshal.FreeHGlobal(b);
                b = Marshal.AllocHGlobal(size);
            }

            var sb = new StringBuilder();
            int count = Marshal.ReadInt32(b);
            foreach (string tag in tags.Split(' ')) {
                int want = BitConverter.ToInt32(Encoding.ASCII.GetBytes(tag), 0);
                for (int i = 0; i < count; i++) {
                    IntPtr e = IntPtr.Add(b, 8 + i * 40); // SYSTEM_POOLTAG on x64
                    if (Marshal.ReadInt32(e) != want) continue;
                    uint live = unchecked((uint)Marshal.ReadInt32(e, 4) - (uint)Marshal.ReadInt32(e, 8)
                                        + (uint)Marshal.ReadInt32(e, 24) - (uint)Marshal.ReadInt32(e, 28));
                    double mb = (Marshal.ReadInt64(e, 16) + Marshal.ReadInt64(e, 32)) / 1048576.0;
                    sb.AppendFormat("{0}={1}/{2:0.0}MB ", tag, live, mb);
                    break;
                }
            }
            return sb.ToString().Trim();
        } finally { Marshal.FreeHGlobal(b); }
    }

    public static int MakeFiles(string dir, int count) {
        for (int i = 0; i < count; i++) {
            string d = Path.Combine(dir, "Dir" + i / 100);
            if (i % 100 == 0) Directory.CreateDirectory(d);
            File.WriteAllBytes(Path.Combine(d, "File" + i + ".Bin"), new byte[3000]);
        }
        return count;
    }

    static FileStream OpenRead(string path) {
        var f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        f.ReadByte();
        return f;
    }

    // Goes through every file once. how: list = only list the folders, read = open, read and close,
    // overlap = open it a second time before closing the first handle, as a virus scanner might
    public static int Visit(string dir, string how) {
        int n = 0;
        foreach (string fn in Directory.EnumerateFiles(dir, "*", SearchOption.AllDirectories)) {
            n++;
            if (how == "read") OpenRead(fn).Dispose();
            else if (how == "overlap") {
                var first = OpenRead(fn);
                var second = OpenRead(fn);
                first.Dispose();
                second.Dispose();
            }
        }
        return n;
    }

    // Threads replace the same few files by writing a temp file and renaming it over the top.
    public static void RaceReplace(string dir, int threads, int rounds) {
        Directory.CreateDirectory(dir);

        RunThreads(threads, delegate(int id) {
            var r = new Random(id);
            for (int i = 0; i < rounds; i++) {
                string tmp = Path.Combine(dir, "Temp_" + id + ".Lock");
                try {
                    File.WriteAllBytes(tmp, RandomBytes(r, r.Next(1, 30000)));
                    if (!MoveFileExW(tmp, Path.Combine(dir, "Target_" + (i % 10) + ".Cfg"), MOVEFILE_REPLACE_EXISTING))
                        File.Delete(tmp); // the target can be busy, which is fine
                } catch (IOException) {
                } catch (UnauthorizedAccessException) {
                }
            }
        });
    }

    // Allocate new chunks, then empty them again.
    public static void Big(string dir, int files, int mb, bool keepOne) {
        Directory.CreateDirectory(dir);
        var r = new Random(files);
        var b = RandomBytes(r, 1 << 20);

        for (int i = 0; i < files; i++) {
            try {
                using (var f = new FileStream(Path.Combine(dir, "Big_" + i + ".Bin"), FileMode.Create)) {
                    for (int j = 0; j < mb; j++) {
                        b[j % b.Length]++;
                        f.Write(b, 0, b.Length);
                    }
                }
            } catch (Exception e) { Note("big write", e); }
        }

        Thread.Sleep(7000); // let a transaction commit before deleting

        for (int i = keepOne ? 1 : 0; i < files; i++) {
            try { File.Delete(Path.Combine(dir, "Big_" + i + ".Bin")); } catch (Exception e) { Note("big delete", e); }
        }
    }

    // Files whose extents are shared between a subvolume and its snapshot.
    // which: 0 = rewrite part of every third file and delete another third, 1 = delete everything left
    public static int Shared(string dir, int which) {
        int n = 0;
        var files = Directory.GetFiles(dir, "*", SearchOption.AllDirectories);
        Array.Sort(files, StringComparer.Ordinal);
        var r = new Random(838);

        for (int i = 0; i < files.Length; i++) {
            try {
                if (which == 1 || i % 3 == 0) {
                    File.Delete(files[i]);
                    n++;
                } else if (i % 3 == 1) {
                    using (var f = new FileStream(files[i], FileMode.Open, FileAccess.Write)) {
                        var b = RandomBytes(r, 5000);
                        f.Position = 4096;
                        f.Write(b, 0, b.Length);
                    }
                    n++;
                }
            } catch (Exception e) { Note("shared", e); }
        }

        return n;
    }

    // sha256sum format, so that Linux can check that it reads back the same data.
    public static int Manifest(string root, string output) {
        int n = 0;
        root = root.TrimEnd('\\') + "\\";

        using (var sha = SHA256.Create())
        using (var w = new StreamWriter(output, false, new UTF8Encoding(false))) {
            w.NewLine = "\n";
            foreach (string fn in Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories)) {
                try {
                    using (var f = File.OpenRead(fn)) {
                        string h = BitConverter.ToString(sha.ComputeHash(f)).Replace("-", "").ToLowerInvariant();
                        w.WriteLine(h + "  " + fn.Substring(root.Length).Replace('\\', '/'));
                    }
                    n++;
                } catch (Exception e) { Note("manifest", e); }
            }
        }

        return n;
    }
}
