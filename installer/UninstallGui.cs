using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Reflection;
using System.Text;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace EasyTunnelInstaller
{
    internal static class UninstallGui
    {
        private static readonly Color WindowBg = Color.FromArgb(20, 20, 22);
        private static readonly Color CardBg = Color.FromArgb(28, 28, 32);
        private static readonly Color BorderColor = Color.FromArgb(42, 42, 48);
        private static readonly Color TextMain = Color.FromArgb(243, 244, 246);
        private static readonly Color TextSub = Color.FromArgb(161, 161, 170);
        private static readonly Color Accent = Color.FromArgb(59, 130, 246);
        private static readonly Color Danger = Color.FromArgb(220, 38, 38);

        internal static string BuildWorkerArguments(string scriptPath, string installRoot)
        {
            if (string.IsNullOrWhiteSpace(scriptPath) || scriptPath.Contains("\"") ||
                string.IsNullOrWhiteSpace(installRoot) || installRoot.Contains("\""))
                throw new ArgumentException("路径参数无效。");
            return "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" +
                Path.GetFullPath(scriptPath) + "\" -InstallDirectory \"" +
                Path.GetFullPath(installRoot) + "\" -Worker -Quiet";
        }

        internal static ProcessStartInfo CreateHiddenPowerShellStartInfo(string scriptPath, string installRoot)
        {
            string systemDirectory = Environment.Is64BitOperatingSystem && !Environment.Is64BitProcess ? "Sysnative" : "System32";
            string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows),
                systemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe");
            ProcessStartInfo start = new ProcessStartInfo(powershell);
            start.Arguments = BuildWorkerArguments(scriptPath, installRoot);
            start.WorkingDirectory = Path.GetDirectoryName(Path.GetFullPath(scriptPath));
            start.UseShellExecute = false;
            start.CreateNoWindow = true;
            start.WindowStyle = ProcessWindowStyle.Hidden;
            start.RedirectStandardOutput = true;
            start.RedirectStandardError = true;
            start.StandardOutputEncoding = Encoding.UTF8;
            start.StandardErrorEncoding = Encoding.Default;
            return start;
        }

        internal static string ValidateInstallRoot(string directory)
        {
            if (string.IsNullOrWhiteSpace(directory) || !Path.IsPathRooted(directory))
                throw new InvalidDataException("安装路径必须是绝对路径。");
            string root = Path.GetFullPath(directory).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            string volume = Path.GetPathRoot(root).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            if (string.Equals(root, volume, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("安装目录不能是磁盘或共享根目录。");
            string current = root;
            while (!string.IsNullOrEmpty(current))
            {
                if (Directory.Exists(current) && ((File.GetAttributes(current) & FileAttributes.ReparsePoint) != 0))
                    throw new InvalidDataException("安装目录包含重解析点，已拒绝执行。");
                DirectoryInfo parent = Directory.GetParent(current);
                if (parent == null) break;
                current = parent.FullName;
            }
            if (!File.Exists(Path.Combine(root, "install_manifest.txt")))
                throw new InvalidDataException("未找到安装清单，无法确认卸载目录。");
            return root;
        }

        internal static string CreateWorkerDirectory(string installRoot)
        {
            string tempRoot = Path.GetFullPath(Path.GetTempPath()).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            string full = Path.GetFullPath(Path.Combine(tempRoot, "EasyTunnel-Uninstall-" + Guid.NewGuid().ToString("N")));
            if (!full.StartsWith(tempRoot + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase) ||
                full.StartsWith(installRoot + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("无法确认卸载临时目录。");
            Directory.CreateDirectory(full);

            string scriptTarget = Path.Combine(full, "Uninstall.ps1");
            byte[] scriptBytes = null;
            using (Stream resource = Assembly.GetExecutingAssembly().GetManifestResourceStream("Uninstall.ps1"))
            {
                if (resource != null)
                    using (MemoryStream buffer = new MemoryStream()) { resource.CopyTo(buffer); scriptBytes = buffer.ToArray(); }
            }
            if (scriptBytes == null) scriptBytes = File.ReadAllBytes(Path.Combine(installRoot, "Uninstall.ps1"));
            using (FileStream stream = new FileStream(scriptTarget, FileMode.Create, FileAccess.Write, FileShare.None))
            {
                bool hasBom = scriptBytes.Length >= 3 && scriptBytes[0] == 0xEF && scriptBytes[1] == 0xBB && scriptBytes[2] == 0xBF;
                if (!hasBom) { byte[] bom = new byte[] { 0xEF, 0xBB, 0xBF }; stream.Write(bom, 0, 3); }
                stream.Write(scriptBytes, 0, scriptBytes.Length);
                stream.Flush(true);
            }

            string exeTarget = Path.Combine(full, "Uninstall.exe");
            File.Copy(Assembly.GetExecutingAssembly().Location, exeTarget, false);
            return full;
        }

        internal static void ScheduleWorkerCleanup(string workDir)
        {
            try
            {
                string full = Path.GetFullPath(workDir);
                string tempRoot = Path.GetFullPath(Path.GetTempPath()).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
                if (!full.StartsWith(tempRoot + Path.DirectorySeparatorChar + "EasyTunnel-Uninstall-", StringComparison.OrdinalIgnoreCase))
                    return;
                ProcessStartInfo clean = new ProcessStartInfo("cmd.exe",
                    "/c ping 127.0.0.1 -n 2 >nul & rd /s /q \"" + full + "\"");
                clean.WorkingDirectory = tempRoot;
                clean.UseShellExecute = false;
                clean.CreateNoWindow = true;
                Process.Start(clean);
            }
            catch { }
        }

        [System.Runtime.InteropServices.DllImport("user32.dll")]
        private static extern bool SetProcessDPIAware();

        [STAThread]
        internal static int Main(string[] args)
        {
            try { SetProcessDPIAware(); } catch { }
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);

            bool worker = HasFlag(args, "--worker");
            bool silent = HasFlag(args, "--silent") || HasFlag(args, "--yes") || HasFlag(args, "/S");
            string target = ReadOption(args, "--target");
            if (string.IsNullOrWhiteSpace(target)) target = ReadOption(args, "-InstallDirectory");

            try
            {
                if (worker)
                {
                    string workDir = ReadOption(args, "--workdir");
                    return RunWorker(target, workDir, silent);
                }

                string defaultRoot = Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location);
                string root = ValidateInstallRoot(string.IsNullOrWhiteSpace(target) ? defaultRoot : target);

                if (!silent)
                {
                    DialogResult choice = ShowConfirmDialog();
                    if (choice != DialogResult.OK) return 0;
                }

                string workerDir = CreateWorkerDirectory(root);
                string workerExe = Path.Combine(workerDir, "Uninstall.exe");
                ProcessStartInfo launch = new ProcessStartInfo(workerExe,
                    "--worker --target=\"" + root + "\" --workdir=\"" + workerDir + "\"" + (silent ? " --silent" : ""));
                launch.WorkingDirectory = workerDir;
                launch.UseShellExecute = false;
                launch.CreateNoWindow = true;
                Process.Start(launch);
                return 0;
            }
            catch (Exception error)
            {
                ShowResultDialog(false, error.Message);
                return 1;
            }
        }

        private static int RunWorker(string target, string workDir, bool silent)
        {
            string fullWorkDir;
            try
            {
                string root = ValidateInstallRoot(target);
                fullWorkDir = Path.GetFullPath(workDir);
                string tempRoot = Path.GetFullPath(Path.GetTempPath()).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
                if (!fullWorkDir.StartsWith(tempRoot + Path.DirectorySeparatorChar + "EasyTunnel-Uninstall-", StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("卸载临时目录路径无效。");
                string ownDir = Path.GetFullPath(Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location));
                if (!string.Equals(ownDir, fullWorkDir, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("卸载程序必须从临时目录运行。");
                string scriptPath = Path.Combine(fullWorkDir, "Uninstall.ps1");
                if (!File.Exists(scriptPath)) throw new InvalidDataException("卸载脚本不存在。");

                ProcessStartInfo psi = CreateHiddenPowerShellStartInfo(scriptPath, root);
                Process process = new Process { StartInfo = psi, EnableRaisingEvents = false };
                if (!process.Start()) throw new InvalidOperationException("无法启动卸载进程。");
                Task<string> outTask = process.StandardOutput.ReadToEndAsync();
                Task<string> errTask = process.StandardError.ReadToEndAsync();

                Stopwatch timerWatch = Stopwatch.StartNew();
                bool timedOut = false;
                int exitCode = 1;
                string errorText = "";

                if (silent)
                {
                    while (true)
                    {
                        bool exited = false;
                        try { exited = process.HasExited; } catch { exited = true; }
                        if (exited) break;
                        if (timerWatch.Elapsed.TotalMinutes >= 6) { timedOut = true; break; }
                        System.Threading.Thread.Sleep(200);
                    }
                }

                if (!silent)
                {
                    using (Form form = MakeForm("卸载 Easy Tunnel", 480, 146))
                    {
                        form.ControlBox = false;
                        form.Controls.Add(MakeLabel("正在卸载 Easy Tunnel...", 24, 22, 432, 32, 11, true, TextMain));
                        form.Controls.Add(MakeLabel("正在停止相关进程并移除程序文件，请稍候…", 24, 60, 432, 26, 9, false, TextSub));
                        form.Controls.Add(new ProgressBar { Location = new Point(24, 104), Size = new Size(432, 8), Style = ProgressBarStyle.Marquee, MarqueeAnimationSpeed = 30 });

                        using (System.Windows.Forms.Timer poll = new System.Windows.Forms.Timer { Interval = 150 })
                        {
                            poll.Tick += delegate
                            {
                                bool exited = false;
                                try { exited = process.HasExited; } catch { exited = true; }
                                if (exited) { poll.Stop(); form.Close(); return; }
                                if (timerWatch.Elapsed.TotalMinutes >= 6) { timedOut = true; poll.Stop(); form.Close(); }
                            };
                            poll.Start();
                            Application.Run(form);
                        }
                    }
                }

                if (timedOut)
                {
                    exitCode = 1;
                    errorText = "卸载等待超时，请稍后重试。";
                    try { if (!process.HasExited) process.Kill(); } catch { }
                }
                else
                {
                    try { Task.WaitAll(new Task[] { outTask, errTask }, 8000); } catch { }
                    try { exitCode = process.ExitCode; } catch { exitCode = 1; }
                    if (exitCode != 0)
                    {
                        string detail = "";
                        try { detail = errTask.Result ?? ""; } catch { }
                        errorText = FirstUsefulLine(detail);
                    }
                }

                try { process.Dispose(); } catch { }

                if (!silent)
                {
                    if (exitCode == 0) ShowResultDialog(true, "您的隧道配置、凭据与统计数据已保留。");
                    else ShowResultDialog(false, string.IsNullOrWhiteSpace(errorText) ? "卸载进程返回异常状态。" : errorText);
                }

                try { Environment.CurrentDirectory = tempRoot; } catch { }
                ScheduleWorkerCleanup(fullWorkDir);
                return exitCode == 0 ? 0 : 1;
            }
            catch (Exception error)
            {
                if (!silent) ShowResultDialog(false, error.Message);
                try { if (workDir != null) ScheduleWorkerCleanup(workDir); } catch { }
                return 1;
            }
        }

        private static string FirstUsefulLine(string text)
        {
            if (string.IsNullOrWhiteSpace(text)) return "";
            string[] lines = text.Split(new string[] { "\r\n", "\n" }, StringSplitOptions.RemoveEmptyEntries);
            foreach (string line in lines)
            {
                string trimmed = line.Trim();
                if (trimmed.Length > 0 && trimmed.IndexOf("CategoryInfo", StringComparison.OrdinalIgnoreCase) < 0 &&
                    trimmed.IndexOf("FullyQualifiedErrorId", StringComparison.OrdinalIgnoreCase) < 0)
                    return trimmed.Length > 220 ? trimmed.Substring(0, 220) + "…" : trimmed;
            }
            return "";
        }

        private static DialogResult ShowConfirmDialog()
        {
            using (Form form = MakeForm("卸载 Easy Tunnel", 480, 240))
            {
                form.Controls.Add(MakeLabel("卸载 Easy Tunnel", 24, 22, 432, 32, 12, true, TextMain));
                form.Controls.Add(MakeLabel("确定要卸载 Easy Tunnel 吗？", 24, 62, 432, 28, 10, false, TextMain));
                form.Controls.Add(MakeLabel("将移除程序文件、快捷方式和开机启动项。\n您的隧道配置、凭据和统计数据会完整保留。", 24, 100, 432, 50, 9, false, TextSub));

                Button cancel = MakeButton("取消", 248, 178, CardBg, TextMain);
                cancel.DialogResult = DialogResult.Cancel;
                Button ok = MakeButton("卸载", 356, 178, Danger, Color.White);
                ok.DialogResult = DialogResult.OK;
                form.Controls.Add(cancel);
                form.Controls.Add(ok);
                form.CancelButton = cancel;
                return form.ShowDialog();
            }
        }

        private static void ShowResultDialog(bool success, string detail)
        {
            try
            {
                using (Form form = MakeForm(success ? "卸载完成" : "卸载未完成", 480, 224))
                {
                    form.Controls.Add(MakeLabel(success ? "Easy Tunnel 已卸载" : "卸载未完成", 24, 22, 432, 32, 12, true, success ? TextMain : Color.FromArgb(252, 165, 165)));
                    form.Controls.Add(MakeLabel(string.IsNullOrWhiteSpace(detail) ? "" : detail, 24, 64, 432, 80, 9, false, TextSub));
                    Button ok = MakeButton("确定", 356, 164, Accent, Color.White);
                    ok.DialogResult = DialogResult.OK;
                    form.Controls.Add(ok);
                    form.AcceptButton = ok;
                    form.CancelButton = ok;
                    form.ShowDialog();
                }
            }
            catch { }
        }

        private static Form MakeForm(string title, int clientWidth, int clientHeight)
        {
            Form form = new Form
            {
                Text = title,
                ClientSize = new Size(clientWidth, clientHeight),
                AutoScaleMode = AutoScaleMode.None,
                BackColor = WindowBg,
                ForeColor = TextMain,
                FormBorderStyle = FormBorderStyle.FixedDialog,
                MaximizeBox = false,
                MinimizeBox = false,
                StartPosition = FormStartPosition.CenterScreen,
                Font = new Font("Microsoft YaHei UI", 9F, FontStyle.Regular, GraphicsUnit.Point)
            };
            try
            {
                Icon icon = Icon.ExtractAssociatedIcon(Assembly.GetExecutingAssembly().Location);
                if (icon != null) form.Icon = icon;
            }
            catch { }
            return form;
        }

        private static Label MakeLabel(string text, int x, int y, int width, int height, float fontSize, bool bold, Color color)
        {
            return new Label
            {
                Text = text,
                Font = new Font("Microsoft YaHei UI", fontSize, bold ? FontStyle.Bold : FontStyle.Regular, GraphicsUnit.Point),
                ForeColor = color,
                BackColor = Color.Transparent,
                AutoSize = false,
                TextAlign = ContentAlignment.TopLeft,
                Location = new Point(x, y),
                Size = new Size(width, height)
            };
        }

        private static Button MakeButton(string text, int x, int y, Color backColor, Color foreColor)
        {
            Button button = new Button
            {
                Text = text,
                Location = new Point(x, y),
                Size = new Size(100, 36),
                BackColor = backColor,
                ForeColor = foreColor,
                FlatStyle = FlatStyle.Flat,
                UseVisualStyleBackColor = false,
                Font = new Font("Microsoft YaHei UI", 9F, FontStyle.Regular, GraphicsUnit.Point)
            };
            button.FlatAppearance.BorderSize = 0;
            return button;
        }

        private static bool HasFlag(string[] args, string flag)
        {
            if (args == null) return false;
            foreach (string a in args) if (string.Equals(a, flag, StringComparison.OrdinalIgnoreCase)) return true;
            return false;
        }

        private static string ReadOption(string[] args, string name)
        {
            if (args == null) return null;
            for (int i = 0; i < args.Length; i++)
            {
                string a = args[i];
                if (string.Equals(a, name, StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length) return args[i + 1].Trim('"');
                if (a != null && a.StartsWith(name + "=", StringComparison.OrdinalIgnoreCase)) return a.Substring(name.Length + 1).Trim('"');
            }
            return null;
        }
    }
}
