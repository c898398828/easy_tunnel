using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Threading;

namespace EasyTunnelInstaller
{
    internal static class InstallerSafetyTest
    {
        private static void Check(bool condition, string message)
        {
            if (!condition) throw new InvalidOperationException(message);
        }

        private static Process StartFixture(string file, string arguments)
        {
            ProcessStartInfo start = new ProcessStartInfo(file);
            start.Arguments = arguments;
            start.UseShellExecute = false;
            start.CreateNoWindow = true;
            Process process = Process.Start(start);
            Check(process != null, "Fixture failed to start");
            return process;
        }

        private static int Main(string[] arguments)
        {
            if (arguments.Length > 0 && arguments[0] == "--fixture-sleep")
            {
                Thread.Sleep(Timeout.Infinite);
                return 0;
            }
            if (arguments.Length > 0 && arguments[0] == "--fixture-parent")
            {
                string parentDirectory = Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location);
                using (Process child = StartFixture(Path.Combine(parentDirectory, "bin", "cloudflared.exe"), "--fixture-sleep"))
                {
                    File.WriteAllText(Path.Combine(parentDirectory, "fixture-child.pid"), child.Id.ToString());
                    Thread.Sleep(Timeout.Infinite);
                }
                return 0;
            }
            string temporaryRoot = Path.GetFullPath(Path.GetTempPath());
            string directory = Path.GetFullPath(Path.Combine(temporaryRoot, "EasyTunnel-script-test-" + Guid.NewGuid().ToString("N"), "Easy Tunnel [safe] & 'quoted'"));
            List<Process> fixtures = new List<Process>();
            try
            {
                Directory.CreateDirectory(directory);
                MethodInfo method = typeof(ModernInstallerForm).GetMethod("CreateUninstallerScript", BindingFlags.NonPublic | BindingFlags.Static);
                Check(method != null, "Missing uninstaller generation method");
                method.Invoke(null, new object[] { directory });
                string wrapper = File.ReadAllText(Path.Combine(directory, "Uninstall.cmd"));
                string script = File.ReadAllText(Path.Combine(directory, "Uninstall.ps1"));
                Check(!wrapper.Contains("taskkill") && !wrapper.Contains(" /IM "), "Uninstaller must not kill processes globally");
                Check(wrapper.Contains("-File \"%~dp0Uninstall.ps1\""), "Uninstaller must quote its script path");
                Check(wrapper.Contains("setlocal DisableDelayedExpansion"), "Uninstaller must preserve literal exclamation marks in paths");
                Check(!wrapper.Contains(directory), "Uninstaller must derive its directory from the script location");
                Check(script.Contains("Get-EasyTunnelOwnedProcesses") && script.Contains("Remove-EasyTunnelFiles"), "Missing scoped maintenance resource");
                File.WriteAllText(Path.Combine(directory, "easy_tunnel.exe"), "test fixture, not an executable");
                string systemDirectory = Environment.Is64BitOperatingSystem && !Environment.Is64BitProcess ? "Sysnative" : "System32";
                string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), systemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe");
                ProcessStartInfo start = new ProcessStartInfo(powershell);
                start.Arguments = "-NoProfile -ExecutionPolicy Bypass -File \"" + Path.Combine(directory, "Uninstall.ps1") + "\" -InstallDirectory \"" + directory + "\" -StopOnly";
                start.UseShellExecute = false;
                start.CreateNoWindow = true;
                using (Process process = Process.Start(start))
                {
                    Check(process != null, "Maintenance process failed to start");
                    Check(process.WaitForExit(30000), "Maintenance process timed out");
                    Check(process.ExitCode == 0, "Stop-only maintenance failed");
                }
                Check(File.Exists(Path.Combine(directory, "easy_tunnel.exe")), "Stop-only maintenance must preserve files");
                Console.WriteLine("PASS C# generated uninstaller resource and stop-only execution");
                string assemblyPath = Assembly.GetExecutingAssembly().Location;
                string applicationPath = Path.Combine(directory, "easy_tunnel.exe");
                string binDirectory = Path.Combine(directory, "bin");
                string otherDirectory = Path.Combine(Path.GetDirectoryName(directory), "OtherProject");
                Directory.CreateDirectory(binDirectory);
                Directory.CreateDirectory(otherDirectory);
                File.Copy(assemblyPath, applicationPath, true);
                File.Copy(assemblyPath, Path.Combine(binDirectory, "cloudflared.exe"));
                File.Copy(assemblyPath, Path.Combine(otherDirectory, "easy_tunnel.exe"));
                Process application = StartFixture(applicationPath, "--fixture-parent");
                fixtures.Add(application);
                Process external = StartFixture(Path.Combine(otherDirectory, "easy_tunnel.exe"), "--fixture-sleep");
                fixtures.Add(external);
                string childPidPath = Path.Combine(directory, "fixture-child.pid");
                DateTime deadline = DateTime.UtcNow.AddSeconds(10);
                while (!File.Exists(childPidPath) && DateTime.UtcNow < deadline) Thread.Sleep(50);
                Check(File.Exists(childPidPath), "Fixture child did not start");
                Process tunnel = Process.GetProcessById(int.Parse(File.ReadAllText(childPidPath)));
                fixtures.Add(tunnel);
                using (Process process = Process.Start(start))
                {
                    Check(process != null && process.WaitForExit(30000), "Scoped maintenance process timed out");
                    Check(process.ExitCode == 0, "Scoped maintenance failed");
                }
                Check(application.WaitForExit(5000), "Owned application remained alive");
                Check(tunnel.WaitForExit(5000), "Owned tunnel remained alive");
                Check(!external.HasExited, "Another installation was terminated");
                Console.WriteLine("PASS C# native process isolation preserves another installation");

                File.WriteAllText(Path.Combine(directory, "install_manifest.txt"), "easy_tunnel.exe");
                string validated = UninstallGui.ValidateInstallRoot(directory);
                Check(validated == Path.GetFullPath(directory).TrimEnd(Path.DirectorySeparatorChar), "ValidateInstallRoot normalized path differs");
                bool rootRejected = false;
                try { UninstallGui.ValidateInstallRoot(Path.GetPathRoot(Path.GetTempPath())); } catch (InvalidDataException) { rootRejected = true; }
                Check(rootRejected, "UninstallGui must reject volume root as uninstall target");
                bool noManifestRejected = false;
                string bareDir = Path.Combine(Path.GetDirectoryName(directory), "BareNoManifest");
                Directory.CreateDirectory(bareDir);
                try { UninstallGui.ValidateInstallRoot(bareDir); } catch (InvalidDataException) { noManifestRejected = true; }
                Check(noManifestRejected, "UninstallGui must reject directory without install manifest");

                ProcessStartInfo hidden = UninstallGui.CreateHiddenPowerShellStartInfo(Path.Combine(directory, "Uninstall.ps1"), directory);
                Check(!hidden.UseShellExecute && hidden.CreateNoWindow, "Worker PowerShell must use CREATE_NO_WINDOW without ShellExecute");
                Check(hidden.WindowStyle == ProcessWindowStyle.Hidden, "Worker PowerShell WindowStyle must be Hidden");
                Check(hidden.Arguments.Contains("-Worker -Quiet") && !hidden.Arguments.Contains("-WaitForProcessId"),
                    "GUI uninstaller must run worker directly without nested launcher or self-PID wait: " + hidden.Arguments);
                Check(!hidden.Arguments.Contains("taskkill") && !hidden.Arguments.Contains(" /IM "), "Worker arguments must not contain global taskkill");

                string workDir = UninstallGui.CreateWorkerDirectory(directory);
                try {
                    string tempPrefix = Path.GetFullPath(Path.GetTempPath()).TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar + "EasyTunnel-Uninstall-";
                    Check(workDir.StartsWith(tempPrefix, StringComparison.OrdinalIgnoreCase), "Worker directory must be under TEMP EasyTunnel-Uninstall prefix");
                    Check(!workDir.StartsWith(directory, StringComparison.OrdinalIgnoreCase), "Worker directory must be outside install root");
                    string copiedScript = Path.Combine(workDir, "Uninstall.ps1");
                    byte[] scriptBytes = File.ReadAllBytes(copiedScript);
                    byte[] expectedBytes;
                    using (Stream embedded = Assembly.GetExecutingAssembly().GetManifestResourceStream("Uninstall.ps1"))
                    using (MemoryStream ms = new MemoryStream()) { embedded.CopyTo(ms); expectedBytes = ms.ToArray(); }
                    if (!(expectedBytes.Length >= 3 && expectedBytes[0] == 0xEF && expectedBytes[1] == 0xBB && expectedBytes[2] == 0xBF))
                    {
                        byte[] prefixed = new byte[expectedBytes.Length + 3];
                        prefixed[0] = 0xEF; prefixed[1] = 0xBB; prefixed[2] = 0xBF;
                        Buffer.BlockCopy(expectedBytes, 0, prefixed, 3, expectedBytes.Length);
                        expectedBytes = prefixed;
                    }
                    Check(scriptBytes.Length == expectedBytes.Length, "Extracted Uninstall.ps1 must not duplicate BOM (got " + scriptBytes.Length + " expected " + expectedBytes.Length + ")");
                    for (int i = 0; i < expectedBytes.Length; i++) Check(scriptBytes[i] == expectedBytes[i], "Script byte differs at " + i);
                    Check(scriptBytes.Length > 6 && !(scriptBytes[3] == 0xEF && scriptBytes[4] == 0xBB && scriptBytes[5] == 0xBF), "Double UTF-8 BOM detected");
                } finally {
                    UninstallGui.ScheduleWorkerCleanup(workDir);
                    for (int attempt = 0; attempt < 30 && Directory.Exists(workDir); attempt++) Thread.Sleep(200);
                }
                Check(!Directory.Exists(workDir), "Worker temporary directory cleanup did not run");
                // Unsafe cleanup path outside EasyTunnel-Uninstall must never be removed
                UninstallGui.ScheduleWorkerCleanup(bareDir);
                Check(Directory.Exists(bareDir), "ScheduleWorkerCleanup must refuse directories outside its temp prefix");
                Console.WriteLine("PASS GUI uninstaller no-window launch settings and worker directory guards");
                return 0;
            }
            finally
            {
                foreach (Process fixture in fixtures)
                {
                    try
                    {
                        if (!fixture.HasExited)
                        {
                            fixture.Kill();
                            fixture.WaitForExit(5000);
                        }
                    }
                    finally { fixture.Dispose(); }
                }
                string fixtureRoot = Path.GetDirectoryName(directory);
                if (fixtureRoot.StartsWith(temporaryRoot, StringComparison.OrdinalIgnoreCase) && Path.GetFileName(fixtureRoot).StartsWith("EasyTunnel-script-test-", StringComparison.Ordinal))
                {
                    if (Directory.Exists(fixtureRoot)) Directory.Delete(fixtureRoot, true);
                }
            }
        }
    }
}
