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
