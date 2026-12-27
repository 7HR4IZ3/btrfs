// Workload for issue #838. Kept to C# 5 / .NET Framework APIs so it also runs in Windows PowerShell.
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;

public static class Stress {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool MoveFileExW(string from, string to, uint flags);

    const uint MOVEFILE_REPLACE_EXISTING = 1;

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
            t.Start();
            threads.Add(t);
        }
        foreach (var t in threads) t.Join();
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

        return "rounds=" + rounds + " files=" + files + " failed_opens=" + failed + " wrong_contents=" + wrong;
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
