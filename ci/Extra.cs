// More workloads: a journal of what must survive a power cut, very large folders, copied folders, and freezing a program.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.MemoryMappedFiles;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static partial class More {
    [DllImport("ntdll.dll")] static extern int NtSuspendProcess(IntPtr process);
    [DllImport("ntdll.dll")] static extern int NtResumeProcess(IntPtr process);

    // Stops all threads of a program for a while, so that its time jumps as it does after sleep
    public static void Freeze(int pid, int seconds) {
        using (var p = Process.GetProcessById(pid)) {
            if (NtSuspendProcess(p.Handle) < 0) throw new Exception("could not freeze the program");
            Thread.Sleep(seconds * 1000);
            if (NtResumeProcess(p.Handle) < 0) throw new Exception("could not resume the program");
        }
    }

    static byte[] LogLines(int id, int from, int to) {
        var sb = new StringBuilder();
        for (int i = from; i < to; i++) sb.Append(id).Append(':').Append(i.ToString("d8")).Append('\n');
        return Encoding.ASCII.GetBytes(sb.ToString());
    }

    // Writes files and flushes each, and then notes how long the record of disk writes is. If the power goes at any
    // later point of that record, the file must be there. The lines in the journal:
    //   file <position> <sha256> <name>      never changes again
    //   version <position> <sha256> <name>   replaced by renaming, so it always has to be one of its versions
    //   log <position> <lines> <name>        only grows, and has at least this many lines
    public static string Journal(string dir, int threads, int seconds, string record, string journal) {
        Directory.CreateDirectory(dir);
        int files = 0, versions = 0, appends = 0, failed = 0;
        var end = DateTime.UtcNow.AddSeconds(seconds);
        var list = new List<Thread>();
        using (var rec = new FileStream(record, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
        using (var output = new StreamWriter(journal, false, new UTF8Encoding(false))) {
            output.NewLine = "\n";
            Action<string, string, string> note = delegate(string kind, string what, string name) {
                lock (output) output.WriteLine(kind + " " + rec.Length + " " + what + " " + name);
            };
            for (int t = 0; t < threads; t++) {
                int id = t;
                var th = new Thread(delegate() {
                    var r = new Random(5000 + id);
                    string current = "Current" + id + ".Txt", log = "Log" + id + ".Txt";
                    var noise = new Queue<string>();
                    int lines = 0;
                    bool logOk = true;
                    for (int n = 0; DateTime.UtcNow < end; n++) {
                        int op = n == 0 ? 50 : n == 1 ? 70 : r.Next(100);
                        try {
                            if (op < 45) {
                                string name = "File" + id + "_" + n + ".Dat";
                                var b = Data(r, r.Next(5) == 0 ? r.Next(100000, 900000) : r.Next(1, 40000));
                                using (var f = new FileStream(Path.Combine(dir, name), FileMode.CreateNew)) { f.Write(b, 0, b.Length); f.Flush(true); }
                                note("file", Hash(b), name);
                                lock (known) known[Path.Combine(dir, name)] = Hash(b);
                                Interlocked.Increment(ref files);
                            } else if (op < 60) {
                                // how programs save a document: write a new file, flush it, and rename it over the old one
                                var b = Data(r, r.Next(1, 60000));
                                string tmp = Path.Combine(dir, "Saving" + id + ".Tmp"), to = Path.Combine(dir, current);
                                using (var f = new FileStream(tmp, FileMode.Create)) { f.Write(b, 0, b.Length); f.Flush(true); }
                                note("version", Hash(b), current);
                                File.Move(tmp, to, true);
                                if (n == 0) {
                                    using (var f = new FileStream(to, FileMode.Open, FileAccess.ReadWrite)) f.Flush(true);
                                    note("exists", "-", current);
                                }
                                lock (known) known[to] = Hash(b);
                                Interlocked.Increment(ref versions);
                            } else if (op < 80 && logOk) {
                                int more = r.Next(1, 3000);
                                logOk = false;   // unless this works
                                using (var f = new FileStream(Path.Combine(dir, log), FileMode.Append)) {
                                    var b = LogLines(id, lines, lines + more);
                                    f.Write(b, 0, b.Length);
                                    f.Flush(true);
                                }
                                lines += more;
                                logOk = true;
                                note("log", lines.ToString(), log);
                                Interlocked.Increment(ref appends);
                            } else {   // never flushed, so it may or may not survive
                                string fn = Path.Combine(dir, "Noise" + id + "_" + n + ".Dat");
                                File.WriteAllBytes(fn, Data(r, r.Next(1, 200000)));
                                noise.Enqueue(fn);
                                if (noise.Count > 15) File.Delete(noise.Dequeue());
                            }
                        } catch (Exception e) { Note("journal", e); Interlocked.Increment(ref failed); }
                    }
                });
                th.IsBackground = true;
                th.Start();
                list.Add(th);
            }
            foreach (var th in list) if (!th.Join((seconds + 120) * 1000)) throw new TimeoutException("a thread is stuck in the driver");
        }
        return "files=" + files + " versions=" + versions + " appends=" + appends + " failed=" + failed
            + " record_mb=" + (new FileInfo(record).Length >> 20);
    }

    // One folder with very many files. Says how long each file takes as the folder grows.
    public static string LargeFolder(string dir, int count, int maxSeconds) {
        Directory.CreateDirectory(dir);
        var sb = new StringBuilder("ms per new file:");
        var all = Stopwatch.StartNew();
        int n = 0;
        while (n < count && all.Elapsed.TotalSeconds < maxSeconds) {
            var t = Stopwatch.StartNew();
            for (int i = 0; i < count / 10; i++, n++) File.WriteAllBytes(Path.Combine(dir, "Entry_" + n + ".Txt"), BitConverter.GetBytes(n));
            sb.Append(" " + n + "=" + (t.Elapsed.TotalMilliseconds / (count / 10)).ToString("f2"));
        }
        var s = Stopwatch.StartNew();
        int listed = Directory.GetFiles(dir).Length;
        sb.Append("; listing ms=" + s.ElapsedMilliseconds + " wrong_count=" + (listed == n ? 0 : 1));
        int wrong = 0, looks = 300;
        var r = new Random(1);
        s = Stopwatch.StartNew();
        for (int i = 0; i < looks; i++) { int k = r.Next(n); if (BitConverter.ToInt32(File.ReadAllBytes(Path.Combine(dir, "Entry_" + k + ".Txt")), 0) != k) wrong++; }
        sb.Append("; ms to read=" + (s.Elapsed.TotalMilliseconds / looks).ToString("f2"));
        s = Stopwatch.StartNew();
        for (int i = 0; i < looks; i++) { int k = r.Next(n); if (BitConverter.ToInt32(File.ReadAllBytes(Path.Combine(dir, "ENTRY_" + k + ".TXT")), 0) != k) wrong++; }
        sb.Append(", with other case=" + (s.Elapsed.TotalMilliseconds / looks).ToString("f2"));
        s = Stopwatch.StartNew();
        for (int i = 0; i < looks; i++) if (File.Exists(Path.Combine(dir, "Missing_" + i))) wrong++;
        sb.Append(", missing=" + (s.Elapsed.TotalMilliseconds / looks).ToString("f2"));
        s = Stopwatch.StartNew();
        for (int i = 0; i < n / 2; i++) File.Delete(Path.Combine(dir, "Entry_" + i + ".Txt"));
        sb.Append(", delete=" + (s.Elapsed.TotalMilliseconds / Math.Max(1, n / 2)).ToString("f2"));
        listed = Directory.GetFiles(dir).Length;
        if (listed != n - n / 2) wrong++;
        for (int i = n / 2; i < n; i++) known[Path.Combine(dir, "Entry_" + i + ".Txt")] = Hash(BitConverter.GetBytes(i));
        return sb.Append(" wrong=" + wrong).ToString();
    }

    // Reads and writes files by mapping them into memory. Windows keeps such files open long after the program is done.
    public static string Mapped(string dir, int count, int threads) {
        int wrong = 0;
        var list = new List<Thread>();
        for (int t = 0; t < threads; t++) {
            int id = t;
            var th = new Thread(delegate() {
                var r = new Random(900 + id);
                var model = new Dictionary<string, byte[]>();
                string mine = Path.Combine(dir, "Part" + id);
                Directory.CreateDirectory(mine);
                try {
                    for (int i = 0; i < count / threads; i++) {
                        var b = Data(r, r.Next(1, 20000));
                        string fn = Path.Combine(mine, "Map" + i + ".Dat");
                        File.WriteAllBytes(fn, b);
                        model[fn] = b;
                    }
                    foreach (int round in new int[] { 1, 2, 3 }) {
                        int n = 0;
                        foreach (string fn in new List<string>(model.Keys)) {
                            var b = model[fn];
                            bool change = round == 2 && n++ % 3 == 0;
                            using (var m = MemoryMappedFile.CreateFromFile(fn, FileMode.Open, null, 0, change ? MemoryMappedFileAccess.ReadWrite : MemoryMappedFileAccess.Read))
                            using (var v = m.CreateViewAccessor(0, b.Length, change ? MemoryMappedFileAccess.ReadWrite : MemoryMappedFileAccess.Read)) {
                                var now = new byte[b.Length];
                                v.ReadArray(0, now, 0, now.Length);
                                if (!Same(now, b)) Interlocked.Increment(ref wrong);
                                if (change) {   // never flushed, so Windows writes it when it likes, after the file was closed
                                    int at = r.Next(b.Length);
                                    for (int k = at; k < b.Length; k++) b[k] ^= 0x5a;
                                    v.WriteArray(at, b, at, b.Length - at);
                                }
                            }
                            if (round == 2 && n % 7 == 0) {   // renaming must not lose track of it
                                string to = Path.Combine(mine, "Moved" + n + ".Dat");
                                File.Move(fn, to);
                                model.Remove(fn);
                                model[to] = b;
                            }
                        }
                    }
                } catch (Exception e) { Note("mapped", e); Interlocked.Increment(ref wrong); }
                lock (known) foreach (var kv in model) known[kv.Key] = Hash(kv.Value);
            });
            th.IsBackground = true;
            th.Start();
            list.Add(th);
        }
        foreach (var th in list) if (!th.Join(600000)) throw new TimeoutException("a thread is stuck in the driver");
        return "files=" + count + " wrong=" + wrong;
    }

    // For a folder that was deleted on purpose
    public static void Forget(string prefix) {
        foreach (string k in new List<string>(known.Keys)) if (k.StartsWith(prefix, StringComparison.Ordinal)) known.Remove(k);
    }

    // Compares a copied folder with the original, and expects the copy to stay as it is
    public static string CompareTree(string from, string to) {
        int files = 0, wrong = 0, extra = 0;
        long bytes = 0;
        from = from.TrimEnd('\\'); to = to.TrimEnd('\\');
        foreach (string f in Directory.GetFiles(from, "*", SearchOption.AllDirectories)) {
            string copy = to + f.Substring(from.Length), want = Hash(File.ReadAllBytes(f));
            files++;
            bytes += new FileInfo(f).Length;
            known[copy] = want;
            try { if (Hash(File.ReadAllBytes(copy)) != want) wrong++; } catch (Exception e) { Note("compare", e); wrong++; }
        }
        extra = Directory.GetFiles(to, "*", SearchOption.AllDirectories).Length - files;
        return "files=" + files + " mb=" + (bytes >> 20) + " wrong=" + wrong + " extra=" + extra;
    }
}
