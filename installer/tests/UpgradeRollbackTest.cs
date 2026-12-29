using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Xml;
using Microsoft.Win32;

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
            Put(Path.Combine(root, "data", "config.json.present"), "presence-config");
            Put(Path.Combine(root, "data", "flutter_assets", "usage_history.json.present"), "presence-history");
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
            Dictionary<string, string> custom = null, Action<string> stop = null,
            InstallerEnvironment environment = null, string version = Version, int fileLockRetryMs = 90000,
            byte[] uninstallerBinary = null)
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
                    InstallerTransaction.Install(root, archiveStream, manifestStream, version,
                        "Write-Output \"fixture-maintenance\"", environment != null, environment != null, stop, null, checkpoint, startup, environment, fileLockRetryMs, uninstallerBinary);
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
            Check(File.ReadAllText(Path.Combine(root, "data", "config.json.present")) == "presence-config", "Configuration presence changed");
            Check(File.ReadAllText(Path.Combine(root, "data", "flutter_assets", "usage_history.json.present")) == "presence-history", "History presence changed");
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

        private static InstallerEnvironment MaintenanceEnvironment(string root)
        {
            return new InstallerEnvironment("Software\\EasyTunnelInstallerTests\\" + Digest(Encoding.UTF8.GetBytes(root.ToLowerInvariant())),
                Path.Combine(root + ".maintenance", "desktop"), Path.Combine(root + ".maintenance", "startmenu"));
        }

        private static void PrepareMaintenance(InstallerEnvironment environment)
        {
            Put(Path.Combine(environment.DesktopDirectory, "Easy Tunnel.lnk"), "old-desktop");
            Put(Path.Combine(environment.StartMenuDirectory, "Easy Tunnel.lnk"), "old-startmenu");
            using (RegistryKey key = Registry.CurrentUser.CreateSubKey(environment.RegistryPath))
            {
                key.SetValue("DisplayName", "old-display", RegistryValueKind.String);
                key.SetValue("InstallLocation", "old-location", RegistryValueKind.String);
                key.SetValue("DisplayIcon", "%TEMP%\\old.exe,0", RegistryValueKind.ExpandString);
                key.SetValue("NoModify", 17, RegistryValueKind.DWord);
                key.SetValue("FixtureOnly", "retained", RegistryValueKind.String);
            }
        }

        private static void OldMaintenance(InstallerEnvironment environment)
        {
            Check(File.ReadAllText(Path.Combine(environment.DesktopDirectory, "Easy Tunnel.lnk")) == "old-desktop", "Desktop link not restored");
            Check(File.ReadAllText(Path.Combine(environment.StartMenuDirectory, "Easy Tunnel.lnk")) == "old-startmenu", "Start menu link not restored");
            using (RegistryKey key = Registry.CurrentUser.OpenSubKey(environment.RegistryPath))
            {
                Check((string)key.GetValue("DisplayName") == "old-display", "Display name not restored");
                Check((string)key.GetValue("InstallLocation") == "old-location", "Install location not restored");
                Check(key.GetValueKind("DisplayIcon") == RegistryValueKind.ExpandString &&
                    (string)key.GetValue("DisplayIcon", null, RegistryValueOptions.DoNotExpandEnvironmentNames) == "%TEMP%\\old.exe,0", "Registry kind or raw value not restored");
                Check((int)key.GetValue("NoModify") == 17, "Registry integer not restored");
                Check((string)key.GetValue("FixtureOnly") == "retained", "Unrelated registry value changed");
                Check(key.GetValue("DisplayVersion") == null, "New registry value remained after rollback");
            }
        }

        private static string Snapshot(string root, XmlDocument document, string suffix)
        {
            return Path.Combine(root, ".easy_tunnel_upgrade", document.DocumentElement.GetAttribute("id"), "0." + suffix);
        }

        private static int Main(string[] args)
        {
            if (args.Length >= 3 && (args[0] == "--crash" || args[0] == "--hold" || args[0] == "--crash-maintenance"))
            {
                Install(args[1], delegate(string checkpoint) {
                    if (checkpoint != args[2]) return;
                    if (args[0] != "--hold") Environment.Exit(77);
                    Put(Path.Combine(args[1], "fixture-ready"), "ready");
                    DateTime deadline = DateTime.UtcNow.AddSeconds(15);
                    while (!File.Exists(Path.Combine(args[1], "fixture-release")) && DateTime.UtcNow < deadline) Thread.Sleep(25);
                    Check(File.Exists(Path.Combine(args[1], "fixture-release")), "Held fixture timed out");
                }, null, null, null, args[0] == "--crash-maintenance" ? MaintenanceEnvironment(args[1]) : null);
                return 0;
            }
            if (args.Length != 1) return 2;
            string testRoot = Path.GetFullPath(args[0]);
            string temporaryRoot = Path.GetFullPath(Path.GetTempPath()).TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
            if (!testRoot.StartsWith(temporaryRoot, StringComparison.OrdinalIgnoreCase) || !Path.GetFileName(testRoot).StartsWith("EasyTunnel-UpgradeTests-")) return 2;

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
            foreach (string suffixValue in new string[] { "old", "new" })
                foreach (bool lengthValue in new bool[] { false, true })
                {
                    string suffix = suffixValue;
                    bool changeLength = lengthValue;
                    Case("committed recovery preserves conflicting " + suffix + " snapshot length=" + changeLength, delegate {
                        string root = Path.Combine(testRoot, "Committed snapshot " + suffix + changeLength);
                        Fixture(root);
                        Crash(root, "committed");
                        XmlDocument document = Journal(root);
                        string snapshot = Snapshot(root, document, suffix);
                        byte[] original = File.ReadAllBytes(snapshot);
                        byte[] changed = changeLength ? new byte[original.Length + 1] : (byte[])original.Clone();
                        if (changeLength) Buffer.BlockCopy(original, 0, changed, 0, original.Length);
                        else changed[0] ^= 1;
                        File.WriteAllBytes(snapshot, changed);
                        string directory = Path.GetDirectoryName(snapshot);
                        int count = Directory.GetFileSystemEntries(directory).Length;
                        ExpectFailure(delegate { InstallerTransaction.Recover(root); });
                        Check(File.Exists(Path.Combine(root, ".easy_tunnel_upgrade", "state.xml")), "Conflicting committed journal was moved or deleted");
                        Check(Directory.GetFileSystemEntries(directory).Length == count, "Conflicting committed material was deleted");
                        Check(File.ReadAllText(Path.Combine(root, "easy_tunnel.exe")) == "new-exe", "Committed target was changed");
                        UserData(root);
                        File.WriteAllBytes(snapshot, original);
                        InstallerTransaction.Recover(root);
                        NewComplete(root);
                    });
                }
            foreach (string existenceValue in new string[] { "old", "new" })
            {
                string suffix = existenceValue;
                Case("committed recovery rejects unexpected " + suffix + " existence", delegate {
                    string root = Path.Combine(testRoot, "Committed unexpected " + suffix);
                    Fixture(root);
                    Crash(root, "committed");
                    XmlDocument document = Journal(root);
                    XmlElement entry = (XmlElement)document.DocumentElement.SelectSingleNode("file[@" + suffix + "Exists='false']");
                    Check(entry != null, "Missing absent-file fixture");
                    int index = 0;
                    while (document.DocumentElement.ChildNodes[index] != entry) index++;
                    string directory = Path.Combine(root, ".easy_tunnel_upgrade", document.DocumentElement.GetAttribute("id"));
                    string snapshot = Path.Combine(directory, index.ToString(CultureInfo.InvariantCulture) + "." + suffix);
                    Put(snapshot, "unknown-material");
                    int count = Directory.GetFileSystemEntries(directory).Length;
                    ExpectFailure(delegate { InstallerTransaction.Recover(root); });
                    Check(File.ReadAllText(snapshot) == "unknown-material", "Unexpected snapshot was deleted");
                    Check(File.Exists(Path.Combine(root, ".easy_tunnel_upgrade", "state.xml")), "Existence conflict removed the journal");
                    Check(Directory.GetFileSystemEntries(directory).Length == count, "Existence conflict removed other material");
                    File.Delete(snapshot);
                    InstallerTransaction.Recover(root);
                    NewComplete(root);
                });
            }
            foreach (string phaseValue in new string[] { "prepared", "committed" })
                foreach (bool directoryValue in new bool[] { false, true })
                {
                    string phase = phaseValue;
                    bool unknownDirectory = directoryValue;
                    Case("recovery preserves unknown material phase=" + phase + " directory=" + unknownDirectory, delegate {
                        string root = Path.Combine(testRoot, "Unknown material " + phase + unknownDirectory);
                        Fixture(root);
                        Crash(root, phase);
                        XmlDocument document = Journal(root);
                        string directory = Path.Combine(root, ".easy_tunnel_upgrade", document.DocumentElement.GetAttribute("id"));
                        string unknown = Path.Combine(directory, "unknown");
                        if (unknownDirectory) Put(Path.Combine(unknown, "notes.txt"), "unowned-notes");
                        else Put(unknown, "unowned-notes");
                        int count = Directory.GetFileSystemEntries(directory).Length;
                        ExpectFailure(delegate { InstallerTransaction.Recover(root); });
                        Check(File.Exists(Path.Combine(root, ".easy_tunnel_upgrade", "state.xml")), "Unknown material caused journal deletion");
                        Check(Directory.GetFileSystemEntries(directory).Length == count, "Unknown material caused partial cleanup");
                        Check(File.ReadAllText(Path.Combine(root, "easy_tunnel.exe")) == (phase == "prepared" ? "old-easy_tunnel.exe" : "new-exe"), "Unknown material changed a target");
                        if (unknownDirectory)
                        {
                            File.Delete(Path.Combine(unknown, "notes.txt"));
                            Directory.Delete(unknown);
                        }
                        else File.Delete(unknown);
                        InstallerTransaction.Recover(root);
                        if (phase == "prepared") OldComplete(root);
                        else NewComplete(root);
                    });
                }
            Case("finished recovery tolerates partial snapshot cleanup", delegate {
                string root = Path.Combine(testRoot, "Finished partial cleanup");
                Fixture(root);
                Crash(root, "committed");
                XmlDocument document = Journal(root);
                string directory = Path.GetDirectoryName(Snapshot(root, document, "old"));
                File.Move(Path.Combine(root, ".easy_tunnel_upgrade", "state.xml"), Path.Combine(directory, "finished.xml"));
                File.Delete(Snapshot(root, document, "old"));
                File.Delete(Snapshot(root, document, "new"));
                InstallerTransaction.Recover(root);
                NewComplete(root);
                Check(!Directory.Exists(directory), "Finished partial cleanup did not complete");
            });
            Case("finished recovery preserves modified remaining snapshots", delegate {
                string root = Path.Combine(testRoot, "Finished conflict");
                Fixture(root);
                Crash(root, "committed");
                XmlDocument document = Journal(root);
                string snapshot = Snapshot(root, document, "old");
                string directory = Path.GetDirectoryName(snapshot);
                string finished = Path.Combine(directory, "finished.xml");
                File.Move(Path.Combine(root, ".easy_tunnel_upgrade", "state.xml"), finished);
                byte[] original = File.ReadAllBytes(snapshot);
                byte[] changed = (byte[])original.Clone();
                changed[0] ^= 1;
                File.WriteAllBytes(snapshot, changed);
                int count = Directory.GetFileSystemEntries(directory).Length;
                ExpectFailure(delegate { InstallerTransaction.Recover(root); });
                Check(File.Exists(finished) && File.Exists(snapshot), "Finished conflict deleted evidence");
                Check(Directory.GetFileSystemEntries(directory).Length == count, "Finished conflict partially cleaned evidence");
                File.WriteAllBytes(snapshot, original);
                InstallerTransaction.Recover(root);
                NewComplete(root);
            });
            Case("rolled back recovery checks remaining snapshots before cleanup", delegate {
                string root = Path.Combine(testRoot, "Rolled back conflict");
                Fixture(root);
                Crash(root, "prepared");
                XmlDocument document = Journal(root);
                string originalSnapshot = Snapshot(root, document, "old");
                using (FileStream held = new FileStream(originalSnapshot, FileMode.Open, FileAccess.Read, FileShare.Read))
                    ExpectFailure(delegate { InstallerTransaction.Recover(root); });
                string directory = Path.GetDirectoryName(originalSnapshot);
                string finished = Path.Combine(directory, "finished.xml");
                Check(File.Exists(finished), "Rolled back fixture did not retain a finished journal");
                string snapshot = Snapshot(root, document, "new");
                byte[] original = File.ReadAllBytes(snapshot);
                byte[] changed = (byte[])original.Clone();
                changed[0] ^= 1;
                File.WriteAllBytes(snapshot, changed);
                int count = Directory.GetFileSystemEntries(directory).Length;
                ExpectFailure(delegate { InstallerTransaction.Recover(root); });
                OldComplete(root);
                Check(File.Exists(finished) && Directory.GetFileSystemEntries(directory).Length == count, "Rolled back conflict deleted evidence");
                File.WriteAllBytes(snapshot, original);
                InstallerTransaction.Recover(root);
                OldComplete(root);
                Check(!File.Exists(finished), "Rolled back cleanup did not complete");
            });
            Case("committed absence metadata must match its existence flag", delegate {
                string root = Path.Combine(testRoot, "Committed absence metadata");
                Fixture(root);
                Crash(root, "committed");
                XmlDocument document = Journal(root);
                string journal = Path.Combine(root, ".easy_tunnel_upgrade", "state.xml");
                byte[] original = File.ReadAllBytes(journal);
                XmlElement entry = (XmlElement)document.DocumentElement.SelectSingleNode("file[@oldExists='false']");
                entry.SetAttribute("oldSize", "1");
                document.Save(journal);
                ExpectFailure(delegate { InstallerTransaction.Recover(root); });
                Check(File.Exists(journal), "Conflicting absence metadata was deleted");
                File.WriteAllBytes(journal, original);
                InstallerTransaction.Recover(root);
                NewComplete(root);
            });
            Case("committed recovery permits all snapshots already removed", delegate {
                string root = Path.Combine(testRoot, "Committed missing snapshots");
                Fixture(root);
                Crash(root, "committed");
                XmlDocument document = Journal(root);
                string directory = Path.GetDirectoryName(Snapshot(root, document, "old"));
                foreach (string file in Directory.GetFiles(directory)) File.Delete(file);
                Directory.Delete(directory);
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
            Case("maintenance failure restores shortcuts and typed registry values", delegate {
                string root = Path.Combine(testRoot, "Maintenance failure");
                Fixture(root);
                InstallerEnvironment environment = MaintenanceEnvironment(root);
                PrepareMaintenance(environment);
                try
                {
                    ExpectFailure(delegate { Install(root, delegate(string phase) { if (phase == "maintenance") throw new IOException("fixture failure"); }, null, null, null, environment); });
                    OldComplete(root);
                    OldMaintenance(environment);
                }
                finally { Registry.CurrentUser.DeleteSubKeyTree(environment.RegistryPath, false); }
            });
            Case("successful maintenance writes candidate version and preserves other values", delegate {
                string root = Path.Combine(testRoot, "Maintenance success");
                Fixture(root);
                InstallerEnvironment environment = MaintenanceEnvironment(root);
                PrepareMaintenance(environment);
                try
                {
                    Install(root, null, null, null, null, environment);
                    NewComplete(root);
                    using (RegistryKey key = Registry.CurrentUser.OpenSubKey(environment.RegistryPath))
                    {
                        Check((string)key.GetValue("DisplayVersion") == Version, "Registered version differs");
                        Check((string)key.GetValue("InstallLocation") == root, "Registered location differs");
                        Check((string)key.GetValue("FixtureOnly") == "retained", "Other registration value was removed");
                    }
                    Type shellType = Type.GetTypeFromProgID("WScript.Shell");
                    dynamic shell = Activator.CreateInstance(shellType);
                    dynamic link = shell.CreateShortcut(Path.Combine(environment.DesktopDirectory, "Easy Tunnel.lnk"));
                    try { Check(string.Equals((string)link.TargetPath, Path.Combine(root, "easy_tunnel.exe"), StringComparison.OrdinalIgnoreCase), "Shortcut points elsewhere"); }
                    finally { System.Runtime.InteropServices.Marshal.FinalReleaseComObject(link); System.Runtime.InteropServices.Marshal.FinalReleaseComObject(shell); }
                }
                finally { Registry.CurrentUser.DeleteSubKeyTree(environment.RegistryPath, false); }
            });
            Case("maintenance interruption recovers using the same environment", delegate {
                string root = Path.Combine(testRoot, "Maintenance crash");
                Fixture(root);
                InstallerEnvironment environment = MaintenanceEnvironment(root);
                PrepareMaintenance(environment);
                try
                {
                    ProcessStartInfo start = new ProcessStartInfo(Assembly.GetExecutingAssembly().Location);
                    start.Arguments = "--crash-maintenance \"" + root + "\" \"maintenance\"";
                    start.UseShellExecute = false;
                    start.CreateNoWindow = true;
                    using (Process process = Process.Start(start))
                    {
                        if (!process.WaitForExit(15000)) { process.Kill(); throw new IOException("Maintenance crash timed out"); }
                        Check(process.ExitCode == 77, "Maintenance crash checkpoint failed");
                    }
                    InstallerEnvironment changed = new InstallerEnvironment(environment.RegistryPath, environment.DesktopDirectory + "-changed", environment.StartMenuDirectory);
                    ExpectFailure(delegate { InstallerTransaction.Recover(root, changed); });
                    Check(File.Exists(Path.Combine(root, ".easy_tunnel_upgrade", "state.xml")), "Changed scope deleted recovery evidence");
                    InstallerTransaction.Recover(root, environment);
                    OldComplete(root);
                    OldMaintenance(environment);
                }
                finally { Registry.CurrentUser.DeleteSubKeyTree(environment.RegistryPath, false); }
            });
            Case("rollback removes a registration key created by this transaction", delegate {
                string root = Path.Combine(testRoot, "New maintenance key");
                Fixture(root);
                InstallerEnvironment environment = MaintenanceEnvironment(root);
                try
                {
                    ExpectFailure(delegate { Install(root, delegate(string phase) { if (phase == "maintenance") throw new IOException("fixture failure"); }, null, null, null, environment); });
                    OldComplete(root);
                    using (RegistryKey key = Registry.CurrentUser.OpenSubKey(environment.RegistryPath)) Check(key == null, "New registration key survived rollback");
                    Check(!File.Exists(Path.Combine(environment.DesktopDirectory, "Easy Tunnel.lnk")), "New desktop link survived rollback");
                }
                finally { Registry.CurrentUser.DeleteSubKeyTree(environment.RegistryPath, false); }
            });
            foreach (bool oldShortcut in new bool[] { false, true })
            {
                Case("Shell refresh followed by startup failure restores shortcuts, existing=" + oldShortcut, delegate {
                    string root = Path.Combine(testRoot, "Refreshed shortcuts " + oldShortcut);
                    Fixture(root);
                    InstallerEnvironment environment = MaintenanceEnvironment(root);
                    if (oldShortcut) PrepareMaintenance(environment);
                    try
                    {
                        bool refreshed = false;
                        ExpectFailure(delegate {
                            Install(root, null, delegate(string _) {
                                foreach (string folder in new[] { environment.StartMenuDirectory, environment.DesktopDirectory })
                                {
                                    string path = Path.Combine(folder, "Easy Tunnel.lnk");
                                    byte[] bytes = File.ReadAllBytes(path);
                                    // Shell Link header's WriteTime may be refreshed without changing the target.
                                    Check(bytes.Length >= 76 && bytes[0] == 76, "Missing Shell Link header");
                                    bytes[44] ^= 1;
                                    File.WriteAllBytes(path, bytes);
                                }
                                refreshed = true;
                                throw new IOException("fixture startup failure");
                            }, null, null, environment);
                        });
                        Check(refreshed, "Did not reach startup validation");
                        OldComplete(root);
                        Check(!File.Exists(Path.Combine(root, ".easy_tunnel_upgrade", "state.xml")), "Rollback was blocked");
                        if (oldShortcut) OldMaintenance(environment);
                        else
                        {
                            Check(!File.Exists(Path.Combine(environment.StartMenuDirectory, "Easy Tunnel.lnk")), "New start link remained");
                            Check(!File.Exists(Path.Combine(environment.DesktopDirectory, "Easy Tunnel.lnk")), "New desktop link remained");
                            using (RegistryKey key = Registry.CurrentUser.OpenSubKey(environment.RegistryPath))
                                Check(key == null, "New registration survived rollback");
                        }
                    }
                    finally { Registry.CurrentUser.DeleteSubKeyTree(environment.RegistryPath, false); }
                });
            }
            Case("silent installer refuses non-app target directory without touching files", delegate {
                string emptyDir = Path.Combine(testRoot, "Silent non-app target");
                Directory.CreateDirectory(emptyDir);
                int installCalls = 0, launchCalls = 0;
                int code = SilentInstallerRunner.Execute(
                    emptyDir,
                    target => { installCalls++; },
                    target => { launchCalls++; });
                Check(code != 0, "Non-app target was accepted");
                Check(installCalls == 0 && launchCalls == 0, "Install/launch ran on invalid target");
            });
            Case("silent installer installs and relaunches app on success", delegate {
                string root = Path.Combine(testRoot, "Silent success");
                Directory.CreateDirectory(root);
                Put(Path.Combine(root, "easy_tunnel.exe"), "old-app");
                int installCalls = 0, launchCalls = 0;
                string launchedTarget = null;
                int code = SilentInstallerRunner.Execute(
                    root,
                    target => { installCalls++; File.WriteAllText(Path.Combine(root, "easy_tunnel.exe"), "new-app"); },
                    target => { launchCalls++; launchedTarget = target; });
                Check(code == 0, "Silent success returned non-zero: " + code);
                Check(installCalls == 1 && launchCalls == 1, "Install/launch count mismatch");
                Check(Path.GetFullPath(launchedTarget) == Path.GetFullPath(root), "Wrong relaunch target");
                Check(File.ReadAllText(Path.Combine(root, "easy_tunnel.exe")) == "new-app", "App was not updated");
            });
            Case("silent installer returns failure and attempts relaunch of rolled-back app on error", delegate {
                string root = Path.Combine(testRoot, "Silent failure");
                Directory.CreateDirectory(root);
                Put(Path.Combine(root, "easy_tunnel.exe"), "old-app");
                int launchCalls = 0;
                int code = SilentInstallerRunner.Execute(
                    root,
                    target => {
                        File.WriteAllText(Path.Combine(root, "easy_tunnel.exe"), "rolled-back-old");
                        throw new IOException("simulated upgrade failure");
                    },
                    target => { launchCalls++; });
                Check(code == 1, "Expected exit code 1 on install failure, got " + code);
                Check(launchCalls == 1, "Old app was not relaunched after failure");
                Check(File.ReadAllText(Path.Combine(root, "easy_tunnel.exe")) == "rolled-back-old", "Rollback content lost");
            });
            Case("Unicode shortcut roundtrip preserves characters outside ANSI codepage", delegate {
                string folder = Path.Combine(testRoot, "Unicode shortcut roundtrip");
                Directory.CreateDirectory(folder);
                string path = Path.Combine(folder, "Easy Tunnel.lnk");
                string target = Path.Combine(folder, "easy_tunnel.exe");
                string description = "Easy Tunnel - 内网穿透管家안녕";
                InstallerTransaction.ShellLinkFiles.Write(path, target, folder, description, target, 0);
                InstallerTransaction.ShellLinkFiles.Info info = InstallerTransaction.ShellLinkFiles.Read(path);
                Check(info != null && info.Description == description, "Shortcut description mangled: [" + (info == null ? "null" : info.Description) + "]");
                Check(info.Target == target, "Shortcut target differs");
            });
            Case("external shortcut appears before first install write", delegate {
                string root = Path.Combine(testRoot, "New shortcut review");
                Fixture(root);
                InstallerEnvironment environment = MaintenanceEnvironment(root);
                string path = Path.Combine(environment.StartMenuDirectory, "Easy Tunnel.lnk");
                byte[] saved = null;
                try {
                    ExpectFailure(delegate {
                        Install(root, delegate(string step) {
                            if (step != "prepared") return;
                            Directory.CreateDirectory(environment.StartMenuDirectory);
                            dynamic shell = Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell"));
                            dynamic link = shell.CreateShortcut(path);
                            try {
                                link.TargetPath=Path.Combine(root,"easy_tunnel.exe");
                                link.WorkingDirectory=root;
                                link.Description="Easy Tunnel - 内网穿透管家";
                                link.IconLocation=Path.Combine(root,"easy_tunnel.exe")+",0";
                                link.WindowStyle=7;
                                link.Save();
                            } finally {
                                System.Runtime.InteropServices.Marshal.FinalReleaseComObject(link);
                                System.Runtime.InteropServices.Marshal.FinalReleaseComObject(shell);
                            }
                            saved=File.ReadAllBytes(path);
                            throw new IOException("fixture interruption before any installer link writes");
                        }, null,null,null,environment);
                    });
                    Check(saved!=null,"fixture did not create an external link");
                    OldComplete(root);
                    Check(!File.Exists(Path.Combine(root, ".easy_tunnel_upgrade", "state.xml")), "Rollback did not complete");
                    Check(File.Exists(path), "rollback removed the external shortcut that predated any installer writes");
                    Check(Digest(File.ReadAllBytes(path))==Digest(saved),"external shortcut was overwritten");
                } finally { Registry.CurrentUser.DeleteSubKeyTree(environment.RegistryPath, false); }
            });

            Case("rollback protects a newly created shortcut with changed arguments", delegate {
                string root = Path.Combine(testRoot, "Changed shortcut");
                Fixture(root);
                InstallerEnvironment environment = MaintenanceEnvironment(root);
                string path = Path.Combine(environment.StartMenuDirectory, "Easy Tunnel.lnk");
                byte[] saved = null;
                try
                {
                    ExpectFailure(delegate {
                        Install(root, null, delegate(string _) {
                            dynamic shell = Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell"));
                            dynamic link = shell.CreateShortcut(path);
                            try { link.Arguments = "--different"; link.Save(); }
                            finally { System.Runtime.InteropServices.Marshal.FinalReleaseComObject(link); System.Runtime.InteropServices.Marshal.FinalReleaseComObject(shell); }
                            saved = File.ReadAllBytes(path);
                            throw new IOException("fixture startup failure");
                        }, null, null, environment);
                    });
                    Check(saved != null && Digest(File.ReadAllBytes(path)) == Digest(saved), "Changed shortcut was removed");
                    ExpectFailure(delegate { InstallerTransaction.Recover(root, environment); });
                    Check(File.Exists(Path.Combine(root, ".easy_tunnel_upgrade", "state.xml")), "Missing recovery journal");
                }
                finally { Registry.CurrentUser.DeleteSubKeyTree(environment.RegistryPath, false); }
            });
            Case("zero numbered prerelease completes a verified installation", delegate {
                string root = Path.Combine(testRoot, "Prerelease zero");
                Fixture(root);
                Install(root, null, version: "1.2.1-beta.0");
                Check(File.ReadAllText(Path.Combine(root, "install_integrity.txt")).StartsWith("version=1.2.1-beta.0"), "Prerelease version differs");
                UserData(root);
            });
            Case("commit notifies shell icon cache for exe and shortcuts", delegate {
                string root = Path.Combine(testRoot, "Icon cache commit");
                Fixture(root);
                InstallerEnvironment environment = MaintenanceEnvironment(root);
                List<string> updates = new List<string>();
                List<uint> flagsSeen = new List<uint>();
                bool assocChanged = false;
                ShellIconNotifier.Hook = delegate(int eventId, uint flags, IntPtr item1, IntPtr item2) {
                    if (eventId == 0x2000) {
                        string path = item1 != IntPtr.Zero ? Marshal.PtrToStringUni(item1) : null;
                        updates.Add(path ?? "");
                        flagsSeen.Add(flags);
                    } else if (eventId == 0x08000000) {
                        assocChanged = true;
                    }
                };
                try {
                    Install(root, null, null, null, null, environment);
                } finally {
                    ShellIconNotifier.Hook = null;
                    Registry.CurrentUser.DeleteSubKeyTree(environment.RegistryPath, false);
                }
                string exe = Path.Combine(root, "easy_tunnel.exe");
                string startLink = Path.Combine(environment.StartMenuDirectory, "Easy Tunnel.lnk");
                string deskLink = Path.Combine(environment.DesktopDirectory, "Easy Tunnel.lnk");
                Check(updates.Contains(exe), "Commit did not notify exe icon update");
                Check(updates.Contains(startLink), "Commit did not notify Start Menu shortcut icon update");
                Check(updates.Contains(deskLink), "Commit did not notify Desktop shortcut icon update");
                Check(assocChanged, "Commit did not notify association icon cache change");
                foreach (uint flags in flagsSeen) Check((flags & 0x0005) == 0x0005, "Path notification flags must be Unicode (SHCNF_PATHW)");
                NewComplete(root);
            });

            Case("rollback notifies shell icon cache after restoring old files", delegate {
                string root = Path.Combine(testRoot, "Icon cache rollback");
                Fixture(root);
                InstallerEnvironment environment = MaintenanceEnvironment(root);
                List<string> updates = new List<string>();
                bool assocChanged = false;
                ShellIconNotifier.Hook = delegate(int eventId, uint flags, IntPtr item1, IntPtr item2) {
                    if (eventId == 0x2000 && item1 != IntPtr.Zero) updates.Add(Marshal.PtrToStringUni(item1));
                    if (eventId == 0x08000000) assocChanged = true;
                };
                try {
                    ExpectFailure(delegate {
                        Install(root, null, delegate(string _) { throw new IOException("fixture startup failure for icon cache"); }, null, null, environment);
                    });
                } finally {
                    ShellIconNotifier.Hook = null;
                    Registry.CurrentUser.DeleteSubKeyTree(environment.RegistryPath, false);
                }
                OldComplete(root);
                Check(updates.Contains(Path.Combine(root, "easy_tunnel.exe")), "Rollback did not notify restored exe icon update");
                Check(assocChanged, "Rollback did not notify association icon cache change");
            });

            Case("shell icon cache notification errors never fail installation", delegate {
                string root = Path.Combine(testRoot, "Icon cache best effort");
                Fixture(root);
                ShellIconNotifier.Hook = delegate(int eventId, uint flags, IntPtr item1, IntPtr item2) {
                    throw new IOException("simulated shell icon cache failure");
                };
                try {
                    Install(root, null);
                } finally {
                    ShellIconNotifier.Hook = null;
                }
                NewComplete(root);
            });
            Case("binary file lock during commit is retried until released", delegate {
                string root = Path.Combine(testRoot, "Lock retry success");
                Fixture(root);
                Put(Path.Combine(root, "cnativeapi.dll"), "old-cnative");
                File.SetLastWriteTimeUtc(Path.Combine(root, "cnativeapi.dll"), new DateTime(2020, 1, 1, 0, 0, 0, DateTimeKind.Utc));
                Dictionary<string, string> custom = NewProgram();
                custom["cnativeapi.dll"] = "new-cnative";
                string lockedPath = Path.Combine(root, "cnativeapi.dll");
                using (FileStream lockHandle = new FileStream(lockedPath, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
                {
                    Timer releaser = new Timer(delegate(object _) { try { lockHandle.Dispose(); } catch { } }, null, 2500, Timeout.Infinite);
                    try {
                        Stopwatch timer = Stopwatch.StartNew();
                        Install(root, null, custom: custom, fileLockRetryMs: 25000);
                        timer.Stop();
                        Check(timer.ElapsedMilliseconds >= 2000, "Install did not wait for lock release (elapsed " + timer.ElapsedMilliseconds + "ms)");
                    } finally { releaser.Dispose(); }
                }
                Check(File.ReadAllText(lockedPath) == "new-cnative", "Locked binary was not updated after lock release");
                Check(File.ReadAllText(Path.Combine(root, "easy_tunnel.exe")) == "new-exe", "Exe was not updated");
                UserData(root);
            });

            Case("persistent binary lock beyond retry budget rolls back cleanly", delegate {
                string root = Path.Combine(testRoot, "Lock retry rollback");
                Fixture(root);
                Put(Path.Combine(root, "cnativeapi.dll"), "old-cnative");
                File.SetLastWriteTimeUtc(Path.Combine(root, "cnativeapi.dll"), new DateTime(2020, 1, 1, 0, 0, 0, DateTimeKind.Utc));
                Dictionary<string, string> custom = NewProgram();
                custom["cnativeapi.dll"] = "new-cnative";
                string lockedPath = Path.Combine(root, "cnativeapi.dll");
                using (FileStream lockHandle = new FileStream(lockedPath, FileMode.Open, FileAccess.ReadWrite, FileShare.None)) {
                    Stopwatch timer = Stopwatch.StartNew();
                    ExpectFailure(delegate { Install(root, null, custom: custom, fileLockRetryMs: 3500); });
                    timer.Stop();
                    Check(timer.ElapsedMilliseconds >= 3000, "Retry budget was not honored before failing (elapsed " + timer.ElapsedMilliseconds + "ms)");
                    Check(timer.ElapsedMilliseconds < 30000, "Lock retry did not stay within bounded time");
                }
                OldComplete(root);
                Check(File.ReadAllText(lockedPath) == "old-cnative", "Locked binary changed after failed install");
            });

            Case("GUI uninstaller binary is installed and registered in UninstallString", delegate {
                string root = Path.Combine(testRoot, "Gui uninstall install");
                Fixture(root);
                InstallerEnvironment environment = MaintenanceEnvironment(root);
                byte[] guiBytes = Encoding.UTF8.GetBytes("MZ-fixture-gui-uninstaller");
                try {
                    Install(root, null, environment: environment, uninstallerBinary: guiBytes);
                    string guiPath = Path.Combine(root, "Uninstall.exe");
                    Check(File.Exists(guiPath) && Encoding.UTF8.GetString(File.ReadAllBytes(guiPath)) == "MZ-fixture-gui-uninstaller", "GUI uninstaller file was not written");
                    using (RegistryKey key = Registry.CurrentUser.OpenSubKey(environment.RegistryPath)) {
                        string uninstallString = Convert.ToString(key.GetValue("UninstallString"));
                        Check(uninstallString == "\"" + guiPath + "\"", "UninstallString does not point to GUI uninstaller: " + uninstallString);
                    }
                    NewComplete(root);
                } finally {
                    Registry.CurrentUser.DeleteSubKeyTree(environment.RegistryPath, false);
                }
            });

            Case("rollback removes new GUI uninstaller and restores legacy UninstallString", delegate {
                string root = Path.Combine(testRoot, "Gui uninstall rollback");
                Fixture(root);
                InstallerEnvironment environment = MaintenanceEnvironment(root);
                try {
                    Install(root, null, environment: environment);
                    string legacyCmd = Path.Combine(root, "Uninstall.cmd");
                    string guiPath = Path.Combine(root, "Uninstall.exe");
                    string expectedOldUninstall = "\"" + legacyCmd + "\"";
                    byte[] guiBytes = Encoding.UTF8.GetBytes("MZ-fixture-gui-uninstaller-v2");
                    ExpectFailure(delegate {
                        Install(root, null, delegate(string _) { throw new IOException("fail after gui uninstaller swap"); }, null, null, environment, "1.2.2", 90000, guiBytes);
                    });
                    Check(!File.Exists(guiPath), "Newly added GUI uninstaller was not removed during rollback");
                    Check(File.Exists(legacyCmd), "Legacy Uninstall.cmd was not preserved during rollback");
                    using (RegistryKey key = Registry.CurrentUser.OpenSubKey(environment.RegistryPath)) {
                        string uninstallString = Convert.ToString(key.GetValue("UninstallString"));
                        Check(uninstallString == expectedOldUninstall, "UninstallString was not rolled back: " + uninstallString);
                    }
                    Check(File.ReadAllText(Path.Combine(root, "easy_tunnel.exe")) == "new-exe", "Pre-upgrade baseline exe was not restored");
                    Check(!File.Exists(Path.Combine(root, ".easy_tunnel_upgrade", "state.xml")), "Rollback journal remained");
                    UserData(root);
                } finally {
                    Registry.CurrentUser.DeleteSubKeyTree(environment.RegistryPath, false);
                }
            });

            Console.WriteLine("PASS upgrade rollback suite (" + passed + " cases), failures=" + failed);
            return failed == 0 ? 0 : 1;
        }
    }
}
