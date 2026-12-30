// More workloads: edits checked against a copy kept in memory, and filling the disk up. C# 5, like Stress.cs.
using System;
using System.Collections.Generic;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Threading;

public static partial class More {
    // What each file should hold, so that the manifest doesn't depend on what the driver reads back
    static readonly SortedDictionary<string, string> known = new SortedDictionary<string, string>(StringComparer.Ordinal);
    static readonly Dictionary<string, int> errors = new Dictionary<string, int>();
    static int full;

    static bool IsDiskFull(Exception e) { return e.HResult == unchecked((int)0x80070070) || e.HResult == unchecked((int)0x80070027); }

    static void Note(string op, Exception e) {
        if (IsDiskFull(e)) { Interlocked.Increment(ref full); return; }
        string k = op + ": " + e.GetType().Name + " 0x" + e.HResult.ToString("x8");
        lock (errors) { int n; errors.TryGetValue(k, out n); errors[k] = n + 1; }
    }

    public static string ErrorReport() {
        var sb = new StringBuilder("disk full errors: " + full + "\nunexpected I/O errors: ");
        int total = 0;
        foreach (var kv in errors) total += kv.Value;
        sb.Append(total);
        foreach (var kv in errors) sb.Append("\n  " + kv.Value + " x " + kv.Key);
        return sb.ToString();
    }

    static string Hash(byte[] b) {
        using (var sha = SHA256.Create()) return BitConverter.ToString(sha.ComputeHash(b)).Replace("-", "").ToLowerInvariant();
    }

    // Text, zeros or noise, so that some of it compresses and some doesn't
    static byte[] Data(Random r, int len) {
        var b = new byte[len];
        int kind = r.Next(4);
        if (kind == 0) r.NextBytes(b);
        else if (kind < 3) for (int i = 0; i < len; i++) b[i] = (byte)(97 + (i * 7 + i / 90 + r.Next(3)) % 26);
        return b;
    }

    static int Size(Random r) { return r.Next(4) == 0 ? r.Next(1, 3000) : r.Next(10) == 0 ? r.Next(1 << 20, 3 << 20) : r.Next(1, 300000); }

    static bool Same(byte[] a, byte[] b) {
        if (a.Length != b.Length) return false;
        for (int i = 0; i < a.Length; i++) if (a[i] != b[i]) return false;
        return true;
    }

    // Each thread edits its own files, some of which may exist already. With flush, a write only counts once the
    // disk has it. A file whose write failed can hold anything, so it's deleted.
    public static string Edit(string dir, string[] existing, int threads, int ops, int seed, bool flush) {
        Directory.CreateDirectory(dir);
        int wrong = 0, dropped = 0, undeletable = 0, files = 0;
        long bytes = 0;
        var list = new List<Thread>();

        for (int t = 0; t < threads; t++) {
            int id = t;
            var th = new Thread(delegate() {
                var r = new Random(seed * 100 + id);
                var model = new Dictionary<string, byte[]>();
                var names = new List<string>();
                int next = 0;

                for (int i = id; i < existing.Length; i += threads) {
                    try { model[existing[i]] = File.ReadAllBytes(existing[i]); names.Add(existing[i]); }
                    catch (Exception e) { Note("first read", e); }
                }

                for (int i = 0; i < ops; i++) {
                    int op = names.Count < 10 ? 0 : r.Next(100);
                    string fn = names.Count > 0 ? names[r.Next(names.Count)] : null, what = "";
                    try {
                        if (op < 25) {
                            what = "create";
                            fn = Path.Combine(dir, "Edit" + seed + "_" + id + "_" + (next++) + ".Dat");
                            names.Add(fn);
                            model[fn] = null;
                            var b = Data(r, Size(r));
                            using (var f = new FileStream(fn, FileMode.CreateNew)) { f.Write(b, 0, b.Length); if (flush) f.Flush(true); }
                            model[fn] = b;
                        } else if (op < 65) { // over existing data, past the end, or leaving a hole
                            what = "write";
                            var old = model[fn];
                            int at = op < 35 ? old.Length : r.Next(0, old.Length + (op < 40 ? 200000 : 1));
                            var b = Data(r, Size(r));
                            model[fn] = null;
                            using (var f = new FileStream(fn, FileMode.Open, FileAccess.Write)) {
                                f.Position = at;
                                f.Write(b, 0, b.Length);
                                if (flush) f.Flush(true);
                            }
                            var now = new byte[Math.Max(old.Length, at + b.Length)];
                            Buffer.BlockCopy(old, 0, now, 0, old.Length);
                            Buffer.BlockCopy(b, 0, now, at, b.Length);
                            model[fn] = now;
                        } else if (op < 75) {
                            what = "resize";
                            var old = model[fn];
                            var now = new byte[r.Next(0, old.Length + 100000)];
                            model[fn] = null;
                            using (var f = new FileStream(fn, FileMode.Open, FileAccess.Write)) { f.SetLength(now.Length); if (flush) f.Flush(true); }
                            Buffer.BlockCopy(old, 0, now, 0, Math.Min(old.Length, now.Length));
                            model[fn] = now;
                        } else if (op < 90) {
                            what = "read";
                            if (!Same(File.ReadAllBytes(fn), model[fn])) Interlocked.Increment(ref wrong);
                        } else {
                            what = "delete";
                            File.Delete(fn);
                            names.Remove(fn);
                            model.Remove(fn);
                        }
                    } catch (Exception e) {
                        Note(what, e);
                        if (model.ContainsKey(fn) && model[fn] == null) {
                            names.Remove(fn);
                            model.Remove(fn);
                            Interlocked.Increment(ref dropped);
                            try { File.Delete(fn); } catch (Exception e2) { Note("delete after failure", e2); Interlocked.Increment(ref undeletable); }
                        }
                    }
                    if (model.Count > 80) { // keep memory and disk use down
                        try { File.Delete(names[0]); model.Remove(names[0]); names.RemoveAt(0); } catch (Exception e) { Note("trim", e); }
                    }
                }

                lock (known) {
                    for (int i = id; i < existing.Length; i += threads) known.Remove(existing[i]);
                    foreach (var kv in model) {
                        try { if (!Same(File.ReadAllBytes(kv.Key), kv.Value)) wrong++; } catch (Exception e) { Note("last read", e); }
                        known[kv.Key] = Hash(kv.Value);
                        files++;
                        bytes += kv.Value.Length;
                    }
                }
            });
            th.IsBackground = true;
            th.Start();
            list.Add(th);
        }
        var end = DateTime.UtcNow.AddMinutes(8);
        foreach (var th in list) {
            var left = end - DateTime.UtcNow;
            if (!th.Join(left > TimeSpan.Zero ? left : TimeSpan.Zero)) throw new TimeoutException("a thread is stuck in the driver");
        }
        return "files=" + files + " mb=" + (bytes >> 20) + " read_back_wrong=" + wrong + " dropped=" + dropped + " undeletable=" + undeletable;
    }

    // Writes files until even the smallest no longer fits.
    public static string Fill(string dir, int seed) {
        Directory.CreateDirectory(dir);
        int n = 0, stuck = 0;
        long bytes = 0;
        foreach (int size in new int[] { 8 << 20, 1 << 20, 100000, 4096, 500 }) {
            int misses = 0;
            for (int i = 0; misses < 3 && i < 5000; i++) {
                string fn = Path.Combine(dir, "Fill" + seed + "_" + size + "_" + i + ".Bin");
                var b = new byte[size];
                new Random(seed + size + i).NextBytes(b);
                try {
                    using (var f = new FileStream(fn, FileMode.CreateNew)) { f.Write(b, 0, b.Length); f.Flush(true); }
                    known[fn] = Hash(b);
                    n++;
                    bytes += size;
                } catch (Exception e) {
                    Note("fill", e);
                    misses++;
                    try { File.Delete(fn); } catch (Exception e2) { Note("delete after failure", e2); stuck++; }
                }
            }
        }
        return "files=" + n + " mb=" + (bytes >> 20) + " undeletable=" + stuck;
    }

    // Deletes every nth file that Fill made
    public static string Thin(string dir, int nth) {
        int n = 0, failed = 0;
        var files = Directory.GetFiles(dir);
        Array.Sort(files, StringComparer.Ordinal);
        for (int i = 0; i < files.Length; i += nth) {
            try { File.Delete(files[i]); known.Remove(files[i]); n++; } catch (Exception e) { Note("thin", e); failed++; }
        }
        return "deleted=" + n + " failed=" + failed;
    }

    // Compares files with a list that Linux made with sha256sum
    public static string CheckList(string dir, string list) {
        int n = 0, wrong = 0;
        foreach (string line in File.ReadAllLines(list)) {
            if (line.Length < 67) continue;
            n++;
            try { if (Hash(File.ReadAllBytes(Path.Combine(dir, line.Substring(66)))) != line.Substring(0, 64)) wrong++; }
            catch (Exception e) { Note("linux read", e); wrong++; }
        }
        return "files=" + n + " wrong=" + wrong;
    }

    public static int WriteManifest(string root, string output) {
        root = root.TrimEnd('\\') + "\\";
        using (var w = new StreamWriter(output, false, new UTF8Encoding(false))) {
            w.NewLine = "\n";
            foreach (var kv in known) w.WriteLine(kv.Value + "  " + kv.Key.Substring(root.Length).Replace('\\', '/'));
        }
        return known.Count;
    }

    static volatile bool stop;
    static Thread churn;
    static int rounds;

    // Keeps the disk busy until StopChurn
    public static void StartChurn(string dir) {
        stop = false;
        churn = new Thread(delegate() {
            for (int i = 0; !stop; i++) {
                string d = Path.Combine(dir, "Round" + i);
                try {
                    Stress.Churn(d, 4, 250, 1000 + i);
                    if (i > 0) Directory.Delete(Path.Combine(dir, "Round" + (i - 1)), true);
                } catch (Exception e) { Note("churn", e); }
                rounds = i + 1;
            }
        });
        churn.IsBackground = true;
        churn.Start();
    }

    public static string StopChurn() {
        stop = true;
        if (!churn.Join(120000)) throw new TimeoutException("a thread is stuck in the driver");
        return "rounds=" + rounds;
    }
}
