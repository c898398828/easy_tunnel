using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Xml;

namespace EasyTunnelInstaller
{
    internal static class UpgradeRollbackTest
    {
        private const string Version = "1.2.1-rc.1";
        private static int passed;
        private static int failed;

        private static readonly string[] OldProgram = {
            "easy_tunnel.exe", "flutter_windows.dll", "data\\app.so", "data\\icudtl.dat",
            "data\\flutter_assets\\current.txt", "obsolete.dll"
        };

        private static void Check(bool condition, string message)
        {
            if (!condition) throw new InvalidOperationException(message);
        }

        private static void Put(string path, string value)
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path));
            File.WriteAllText(path, value, new UTF8Encoding(false));
        }

        private static void Fixture(string root)
        {
            foreach (string name in OldProgram) Put(Path.Combine(root, name), "old-" + Path.GetFileName(name));
            Put(Path.Combine(root, "Uninstall.ps1"), "old-maintenance");
            Put(Path.Combine(root, "Uninstall.cmd"), "old-wrapper");
            Put(Path.Combine(root, "install_integrity.txt"), "old-integrity");
            File.WriteAllLines(Path.Combine(root, "install_manifest.txt"), OldProgram, new UTF8Encoding(true));
            Put(Path.Combine(root, "data", "config.json"), "{\"token\":\"fixture-only\"}");
            Put(Path.Combine(root, "data", "usage_history.json"), "{\"days\":{}}");
            Put(Path.Combine(root, "data", "config.json.bak"), "user-backup");
            Put(Path.Combine(root, "notes.txt"), "user-notes");
            foreach (string name in OldProgram)
                File.SetLastWriteTimeUtc(Path.Combine(root, name), new DateTime(2020, 1, 1, 0, 0, 0, DateTimeKind.Utc));
        }

        private static Dictionary<string, string> NewProgram()
        {
            return new Dictionary<string, string> {
                { "easy_tunnel.exe", "new-exe" }, { "flutter_windows.dll", "new-dll" },
                { "data/app.so", "new-so" }, { "data/icudtl.dat", "new-icu" },
                { "data/flutter_assets/current.txt", "new-asset" },
                { "data/flutter_assets/added.txt", "new-added" }
            };
        }

        private static string Digest(byte[] bytes)
        {
            using (SHA256 algorithm = SHA256.Create())
                return BitConverter.ToString(algorithm.ComputeHash(bytes)).Replace("-", "").ToLowerInvariant();
        }

        private static void Install(string root, Action<string> checkpoint, Action<string> startup = null,
            Dictionary<string, string> custom = null, Action<string> stop = null)
        {
            Dictionary<string, string> files = custom ?? NewProgram();
            using (MemoryStream archiveStream = new MemoryStream())
            {
                StringBuilder manifest = new StringBuilder();
                using (ZipArchive archive = new ZipArchive(archiveStream, ZipArchiveMode.Create, true))
                {
                    foreach (KeyValuePair<string, string> file in files)
                    {
                        byte[] bytes = Encoding.UTF8.GetBytes(file.Value);
                        ZipArchiveEntry entry = archive.CreateEntry(file.Key);
                        using (Stream output = entry.Open()) output.Write(bytes, 0, bytes.Length);
                        manifest.Append(file.Key).Append('\t').Append(bytes.Length.ToString(CultureInfo.InvariantCulture))
                            .Append('\t').Append(Digest(bytes)).Append('\n');
                    }
                }
                archiveStream.Position = 0;
                using (MemoryStream manifestStream = new MemoryStream(Encoding.UTF8.GetBytes(manifest.ToString())))
                    InstallerTransaction.Install(root, archiveStream, manifestStream, Version,
                        "Write-Output \"fixture-maintenance\"", false, false, stop, null, checkpoint, startup);
            }
        }

        private static void ExpectFailure(Action action)
        {
            bool rejected = false;
            try { action(); } catch (Exception) { rejected = true; }
            Check(rejected, "Expected installation failure");
        }

        private static void UserData(string root)
        {
            Check(File.ReadAllText(Path.Combine(root, "data", "config.json")) == "{\"token\":\"fixture-only\"}", "Configuration changed");
            Check(File.ReadAllText(Path.Combine(root, "data", "usage_history.json")) == "{\"days\":{}}", "History changed");
            Check(File.ReadAllText(Path.Combine(root, "data", "config.json.bak")) == "user-backup", "User backup changed");
            Check(File.ReadAllText(Path.Combine(root, "notes.txt")) == "user-notes", "User file changed");
        }

        private static void OldComplete(string root)
        {
            foreach (string name in OldProgram)
            {
                Check(File.ReadAllText(Path.Combine(root, name)) == "old-" + Path.GetFileName(name), "Old file not restored " + name);
                Check(File.GetLastWriteTimeUtc(Path.Combine(root, name)) == new DateTime(2020, 1, 1, 0, 0, 0, DateTimeKind.Utc), "Old file time not restored");
            }
            Check(File.ReadAllText(Path.Combine(root, "Uninstall.ps1")) == "old-maintenance", "Maintenance script not restored");
            Check(File.ReadAllText(Path.Combine(root, "Uninstall.cmd")) == "old-wrapper", "Maintenance wrapper not restored");
            Check(File.ReadAllText(Path.Combine(root, "install_integrity.txt")) == "old-integrity", "Integrity manifest not restored");
            Check(string.Join(",", File.ReadAllLines(Path.Combine(root, "install_manifest.txt"))) == string.Join(",", OldProgram), "Old manifest not restored");
            Check(!File.Exists(Path.Combine(root, "data", "flutter_assets", "added.txt")), "New file was not removed during rollback");
            UserData(root);
        }

        private static void NewComplete(string root)
        {
            foreach (KeyValuePair<string, string> file in NewProgram())
                Check(File.ReadAllText(Path.Combine(root, file.Key)) == file.Value, "New file differs " + file.Key);
            Check(!File.Exists(Path.Combine(root, "obsolete.dll")), "Deprecated managed file remained");
            Check(File.ReadAllText(Path.Combine(root, "install_integrity.txt")).StartsWith("version=" + Version), "Integrity version differs");
            Check(!File.Exists(Path.Combine(root, ".easy_tunnel_upgrade", "state.xml")), "Active upgrade journal remained");
            UserData(root);
        }

        private static void Case(string name, Action action)
        {
            try { action(); passed++; Console.WriteLine("PASS " + name); }
            catch (Exception error) { failed++; Console.WriteLine("FAIL " + name + " " + error.Message); }
        }

        private static Process Child(string root, string checkpoint, bool held)
        {
            ProcessStartInfo start = new ProcessStartInfo(Assembly.GetExecutingAssembly().Location);
            start.Arguments = (held ? "--hold" : "--crash") + " \"" + root + "\" \"" + checkpoint + "\"";
            start.UseShellExecute = false;
            start.CreateNoWindow = true;
            Process process = Process.Start(start);
            Check(process != null, "Child process did not start");
            return process;
        }

        private static void Crash(string root, string checkpoint)
        {
            using (Process process = Child(root, checkpoint, false))
            {
                if (!process.WaitForExit(15000))
                {
                    process.Kill();
                    throw new InvalidOperationException("Crash fixture timed out");
                }
                Check(process.ExitCode == 77, "Crash checkpoint did not execute");
            }
        }

        private static XmlDocument Journal(string root)
        {
            XmlDocument document = new XmlDocument();
            document.Load(Path.Combine(root, ".easy_tunnel_upgrade", "state.xml"));
            return document;
        }

        private static string Snapshot(string root, XmlDocument document, string suffix)
        {
            return Path.Combine(root, ".easy_tunnel_upgrade", document.DocumentElement.GetAttribute("id"), "0." + suffix);
        }

        private static int Main(string[] args)
        {
            if (args.Length >= 3 && (args[0] == "--crash" || args[0] == "--hold"))
            {
                Install(args[1], delegate(string checkpoint) {
                    if (checkpoint != args[2]) return;
                    if (args[0] == "--crash") Environment.Exit(77);
                    Put(Path.Combine(args[1], "fixture-ready"), "ready");
                    DateTime deadline = DateTime.UtcNow.AddSeconds(15);
                    while (!File.Exists(Path.Combine(args[1], "fixture-release")) && DateTime.UtcNow < deadline) Thread.Sleep(25);
                    Check(File.Exists(Path.Combine(args[1], "fixture-release")), "Held fixture timed out");
                });
                return 0;
            }
            if (args.Length != 1) return 2;
            string testRoot = Path.GetFullPath(args[0]);

            Case("successful update removes only obsolete managed files", delegate {
                string root = Path.Combine(testRoot, "Successful & 'quoted'");
                Fixture(root);
                Install(root, null);
                NewComplete(root);
            });
            foreach (string point in new string[] { "prepared", "file:0", "file:1", "maintenance", "startup" })
            {
                string checkpoint = point;
                Case("failure rollback " + point, delegate {
                    string root = Path.Combine(testRoot, "Failure-" + checkpoint.Replace(':', '-'));
                    Fixture(root);
                    ExpectFailure(delegate {
                        Install(root, delegate(string phase) { if (phase == checkpoint) throw new IOException("fixture failure"); });
                    });
                    OldComplete(root);
                    Check(!File.Exists(Path.Combine(root, ".easy_tunnel_upgrade", "state.xml")), "Rollback journal remained");
                    Install(root, null);
                    NewComplete(root);
                });
            }
            Case("startup failure restores complete old installation", delegate {
                string root = Path.Combine(testRoot, "Startup failure");
                Fixture(root);
                ExpectFailure(delegate { Install(root, null, delegate(string _) { throw new IOException("fixture startup failure"); }); });
                OldComplete(root);
            });
            Case("locked file after preflight rolls back earlier writes", delegate {
                string root = Path.Combine(testRoot, "Locked second file");
                Fixture(root);
                FileStream held = null;
                try
                {
                    ExpectFailure(delegate {
                        Install(root, delegate(string checkpoint) {
                            if (checkpoint == "file:0")
                                held = new FileStream(Path.Combine(root, "flutter_windows.dll"), FileMode.Open, FileAccess.Read, FileShare.Read);
                        });
                    });
                    OldComplete(root);
                }
                finally { if (held != null) held.Dispose(); }
                Install(root, null);
                NewComplete(root);
            });
            Case("unsafe archive is rejected before stopping processes", delegate {
                string root = Path.Combine(testRoot, "Unsafe archive");
                Fixture(root);
                Dictionary<string, string> files = NewProgram();
                files.Add("../other-project/shared.dll", "outside");
                int stops = 0;
                ExpectFailure(delegate { Install(root, null, null, files, delegate(string _) { stops++; }); });
                Check(stops == 0, "Invalid package stopped an application");
                OldComplete(root);
            });
            foreach (string point in new string[] { "prepared", "file:0", "maintenance" })
            {
                string checkpoint = point;
                Case("process interruption recovers old installation " + point, delegate {
                    string root = Path.Combine(testRoot, "Crash-" + checkpoint.Replace(':', '-'));
                    Fixture(root);
                    Crash(root, checkpoint);
                    Check(File.Exists(Path.Combine(root, ".easy_tunnel_upgrade", "state.xml")), "Crash did not leave journal");
                    InstallerTransaction.Recover(root);
                    OldComplete(root);
                    Install(root, null);
                    NewComplete(root);
                });
            }
            Case("committed recovery tolerates already cleaned snapshots", delegate {
                string root = Path.Combine(testRoot, "Committed crash");
                Fixture(root);
                Crash(root, "committed");
                XmlDocument document = Journal(root);
                File.Delete(Snapshot(root, document, "old"));
                InstallerTransaction.Recover(root);
                NewComplete(root);
            });
            Case("equal-length snapshot corruption preserves recovery evidence", delegate {
                string root = Path.Combine(testRoot, "Equal length corruption");
                Fixture(root);
                Crash(root, "file:0");
                XmlDocument document = Journal(root);
                string backup = Snapshot(root, document, "old");
                byte[] original = File.ReadAllBytes(backup);
                byte[] modified = (byte[])original.Clone();
                modified[0] ^= 1;
                File.WriteAllBytes(backup, modified);
                ExpectFailure(delegate { InstallerTransaction.Recover(root); });
                Check(File.ReadAllText(Path.Combine(root, "easy_tunnel.exe")) == "new-exe", "Partial recovery changed target");
                Check(File.Exists(Path.Combine(root, ".easy_tunnel_upgrade", "state.xml")), "Evidence was deleted");
                File.WriteAllBytes(backup, original);
                InstallerTransaction.Recover(root);
                OldComplete(root);
            });
            Case("wrong existence flag preserves recovery evidence", delegate {
                string root = Path.Combine(testRoot, "Wrong existence");
                Fixture(root);
                Crash(root, "prepared");
                XmlDocument document = Journal(root);
                string journal = Path.Combine(root, ".easy_tunnel_upgrade", "state.xml");
                string original = File.ReadAllText(journal);
                ((XmlElement)document.DocumentElement.SelectSingleNode("file")).SetAttribute("oldExists", "false");
                document.Save(journal);
                ExpectFailure(delegate { InstallerTransaction.Recover(root); });
                OldComplete(root);
                Check(File.Exists(journal), "Conflicting journal was deleted");
                File.WriteAllText(journal, original);
                InstallerTransaction.Recover(root);
                OldComplete(root);
            });
            Case("external target changes are preserved without partial rollback", delegate {
                string root = Path.Combine(testRoot, "External target change");
                Fixture(root);
                Crash(root, "file:0");
                string target = Path.Combine(root, "flutter_windows.dll");
                Put(target, "external-dll");
                ExpectFailure(delegate { InstallerTransaction.Recover(root); });
                Check(File.ReadAllText(target) == "external-dll", "External target was overwritten");
                Check(File.ReadAllText(Path.Combine(root, "easy_tunnel.exe")) == "new-exe", "Partially restored target");
                UserData(root);
                Put(target, "old-flutter_windows.dll");
                InstallerTransaction.Recover(root);
                OldComplete(root);
            });
            Case("unrelated old manifest entries are rejected before mutation", delegate {
                string root = Path.Combine(testRoot, "Unknown old manifest");
                Fixture(root);
                File.AppendAllText(Path.Combine(root, "install_manifest.txt"), "notes.txt\n");
                ExpectFailure(delegate { Install(root, null); });
                Check(File.ReadAllText(Path.Combine(root, "easy_tunnel.exe")) == "old-easy_tunnel.exe", "Old application was overwritten");
                UserData(root);
            });
            Case("same installation mutex serializes independent installers", delegate {
                string root = Path.Combine(testRoot, "Concurrent installers");
                Fixture(root);
                using (Process first = Child(root, "prepared", true))
                {
                    DateTime deadline = DateTime.UtcNow.AddSeconds(10);
                    while (!File.Exists(Path.Combine(root, "fixture-ready")) && DateTime.UtcNow < deadline) Thread.Sleep(25);
                    Check(File.Exists(Path.Combine(root, "fixture-ready")), "First installer did not acquire mutex");
                    using (Process second = Child(root, "unused", true))
                    {
                        Thread.Sleep(150);
                        Check(!second.HasExited, "Second installer bypassed mutex");
                        Put(Path.Combine(root, "fixture-release"), "release");
                        if (!first.WaitForExit(15000)) { first.Kill(); throw new IOException("First installer timed out"); }
                        if (!second.WaitForExit(15000)) { second.Kill(); throw new IOException("Second installer timed out"); }
                        Check(first.ExitCode == 0 && second.ExitCode == 0, "Concurrent installer failed");
                    }
                }
                NewComplete(root);
            });
            Console.WriteLine("PASS upgrade rollback suite (" + passed + " cases), failures=" + failed);
            return failed == 0 ? 0 : 1;
        }
    }
}
