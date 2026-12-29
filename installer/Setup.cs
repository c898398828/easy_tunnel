using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Text;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

namespace EasyTunnelInstaller
{
    static class Program
    {
        [DllImport("user32.dll")]
        private static extern bool SetProcessDPIAware();

        [DllImport("shcore.dll")]
        private static extern int SetProcessDpiAwareness(int value);

        [DllImport("user32.dll")]
        private static extern bool SetProcessDpiAwarenessContext(IntPtr value);

        private static void EnableHighDpi()
        {
            try
            {
                // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = -4
                if (SetProcessDpiAwarenessContext(new IntPtr(-4)))
                {
                    return;
                }
            }
            catch { }

            try
            {
                // PROCESS_PER_MONITOR_DPI_AWARE = 2
                if (SetProcessDpiAwareness(2) == 0)
                {
                    return;
                }
            }
            catch { }

            try
            {
                SetProcessDPIAware();
            }
            catch { }
        }

        [STAThread]
        static void Main(string[] args)
        {
            EnableHighDpi();
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);

            if (HasCommandFlag(args, "--silent") || HasCommandFlag(args, "/S"))
            {
                string target = ReadCommandOption(args, "--target");
                bool restart = !HasCommandFlag(args, "--no-restart") || HasCommandFlag(args, "--restart");
                if (HasCommandFlag(args, "--no-restart")) restart = false;
                int exitCode = ModernInstallerForm.RunSilentUpdate(target, restart);
                Environment.Exit(exitCode);
                return;
            }

            Application.Run(new ModernInstallerForm());
        }

        private static bool HasCommandFlag(string[] args, string flag)
        {
            if (args == null) return false;
            foreach (string a in args)
                if (string.Equals(a, flag, StringComparison.OrdinalIgnoreCase)) return true;
            return false;
        }

        private static string ReadCommandOption(string[] args, string name)
        {
            if (args == null) return null;
            for (int i = 0; i < args.Length; i++)
            {
                string a = args[i];
                if (string.Equals(a, name, StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length)
                    return args[i + 1];
                if (a != null && a.StartsWith(name + "=", StringComparison.OrdinalIgnoreCase))
                    return a.Substring(name.Length + 1).Trim('"');
            }
            return null;
        }
    }

    internal static class UiStyle
    {
        public static readonly Color WindowBg = Color.FromArgb(20, 20, 22);
        public static readonly Color HeaderBg = Color.FromArgb(24, 24, 27);
        public static readonly Color FooterBg = Color.FromArgb(24, 24, 27);
        public static readonly Color CardBg = Color.FromArgb(28, 28, 32);
        public static readonly Color InputBg = Color.FromArgb(18, 18, 20);

        public static readonly Color Border = Color.FromArgb(42, 42, 48);
        public static readonly Color BorderLight = Color.FromArgb(56, 56, 64);
        public static readonly Color Divider = Color.FromArgb(36, 36, 42);

        public static readonly Color TextMain = Color.FromArgb(243, 244, 246);
        public static readonly Color TextSub = Color.FromArgb(161, 161, 170);
        public static readonly Color TextMuted = Color.FromArgb(113, 113, 122);

        public static readonly Color Primary = Color.FromArgb(59, 130, 246);
        public static readonly Color PrimaryHover = Color.FromArgb(37, 99, 235);
        public static readonly Color PrimaryPressed = Color.FromArgb(29, 78, 216);

        public static readonly Color Emerald = Color.FromArgb(16, 185, 129);
        public static readonly Color EmeraldBright = Color.FromArgb(52, 211, 153);
        public static readonly Color Danger = Color.FromArgb(239, 68, 68);

        public static GraphicsPath CreateRoundedRect(Rectangle rect, int radius)
        {
            GraphicsPath path = new GraphicsPath();
            if (radius <= 0)
            {
                path.AddRectangle(rect);
                return path;
            }

            int d = Math.Min(radius * 2, Math.Min(rect.Width, rect.Height));
            if (d <= 0)
            {
                path.AddRectangle(rect);
                return path;
            }

            path.AddArc(rect.X, rect.Y, d, d, 180, 90);
            path.AddArc(rect.Right - d, rect.Y, d, d, 270, 90);
            path.AddArc(rect.Right - d, rect.Bottom - d, d, d, 0, 90);
            path.AddArc(rect.X, rect.Bottom - d, d, d, 90, 90);
            path.CloseFigure();
            return path;
        }
    }

    public class ModernInstallerForm : Form
    {
        private const string AppName = "Easy Tunnel";
        private static readonly string AppVersion = ReadPackageVersion();

        private readonly float dpiScale;
        private bool usesDwmRoundedCorners = false;

        private string defaultInstallDir;
        private bool isUpdating = false;
        private bool isInstalling = false;
        private bool isCompleted = false;

        private Image appLogo;
        private Icon appIcon;

        private RoundedPanel cardPanel;
        private RoundedPanel pathContainer;
        private TextBox txtPath;
        private ModernButton btnBrowse;
        private ModernCheckBox chkDesktop;
        private ModernCheckBox chkLaunch;
        private StatusBannerPanel statusBanner;
        private ModernButton btnCancel;
        private ModernButton btnAction;

        [DllImport("user32.dll")]
        private static extern bool ReleaseCapture();

        [DllImport("user32.dll")]
        private static extern int SendMessage(IntPtr hWnd, int Msg, int wParam, int lParam);

        [DllImport("dwmapi.dll")]
        private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

        private const int WM_NCLBUTTONDOWN = 0xA1;
        private const int HTCAPTION = 0x2;
        private const int DWMWA_WINDOW_CORNER_PREFERENCE = 33;
        private const int DWMWA_BORDER_COLOR = 34;

        private int S(int px)
        {
            return (int)Math.Round(px * dpiScale);
        }

        private float Sf(float px)
        {
            return px * dpiScale;
        }

        public ModernInstallerForm()
        {
            dpiScale = GetSystemDpiScale();

            this.AutoScaleMode = AutoScaleMode.None;
            this.FormBorderStyle = FormBorderStyle.None;
            this.StartPosition = FormStartPosition.CenterScreen;
            this.Size = new Size(S(560), S(434));
            this.BackColor = UiStyle.WindowBg;
            this.Text = AppName + " 安装向导";
            this.DoubleBuffered = true;

            defaultInstallDir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Programs", "EasyTunnel");

            LoadBrandingAssets();
            InitializeModernUI();
            CheckExistingInstallation(defaultInstallDir);
        }

        private static float GetSystemDpiScale()
        {
            try
            {
                using (Graphics g = Graphics.FromHwnd(IntPtr.Zero))
                {
                    return Math.Max(1.0f, g.DpiX / 96.0f);
                }
            }
            catch
            {
                return 1.0f;
            }
        }

        private void LoadBrandingAssets()
        {
            try
            {
                appIcon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
                if (appIcon != null)
                {
                    this.Icon = appIcon;
                }
            }
            catch
            {
                appIcon = SystemIcons.Application;
            }

            try
            {
                Assembly asm = Assembly.GetExecutingAssembly();
                using (Stream stream = asm.GetManifestResourceStream("app_logo.png"))
                {
                    if (stream != null)
                    {
                        using (Image img = Image.FromStream(stream))
                        {
                            appLogo = new Bitmap(img);
                        }
                    }
                }
            }
            catch { }

            if (appLogo == null && appIcon != null)
            {
                try
                {
                    appLogo = appIcon.ToBitmap();
                }
                catch { }
            }
        }

        protected override CreateParams CreateParams
        {
            get
            {
                CreateParams cp = base.CreateParams;
                cp.ClassStyle |= 0x20000; // CS_DROPSHADOW
                return cp;
            }
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            ApplyDwmWindowStyle();
        }

        private void ApplyDwmWindowStyle()
        {
            try
            {
                int preference = 2; // DWMWCP_ROUND
                int hr = DwmSetWindowAttribute(this.Handle, DWMWA_WINDOW_CORNER_PREFERENCE, ref preference, sizeof(int));
                if (hr == 0)
                {
                    usesDwmRoundedCorners = true;
                    // COLORREF is 0x00BBGGRR for #2E2E36
                    int borderColor = 0x00362E2E;
                    DwmSetWindowAttribute(this.Handle, DWMWA_BORDER_COLOR, ref borderColor, sizeof(int));
                }
            }
            catch
            {
                usesDwmRoundedCorners = false;
            }
        }

        protected override void OnShown(EventArgs e)
        {
            base.OnShown(e);
            // 防止启动时自动全选路径框文本导致出现老式蓝色选中背景
            this.ActiveControl = null;
            if (txtPath != null)
            {
                txtPath.SelectionLength = 0;
                txtPath.SelectionStart = txtPath.Text.Length;
            }
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            base.OnPaint(e);
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            g.TextRenderingHint = TextRenderingHint.ClearTypeGridFit;

            int headerH = S(84);
            int footerH = S(64);
            int footerY = this.Height - footerH;

            // 顶部标题栏背景
            using (SolidBrush headerBrush = new SolidBrush(UiStyle.HeaderBg))
            {
                g.FillRectangle(headerBrush, 0, 0, this.Width, headerH);
            }

            // 顶部分割线
            using (Pen divPen = new Pen(UiStyle.Divider, 1))
            {
                g.DrawLine(divPen, 0, headerH, this.Width, headerH);
            }

            // 底部操作栏背景与分割线
            using (SolidBrush footerBrush = new SolidBrush(UiStyle.FooterBg))
            {
                g.FillRectangle(footerBrush, 0, footerY, this.Width, footerH);
            }
            using (Pen divPen = new Pen(UiStyle.Divider, 1))
            {
                g.DrawLine(divPen, 0, footerY, this.Width, footerY);
            }

            // 绘制圆角高清 Logo
            Rectangle logoRect = new Rectangle(S(24), S(21), S(42), S(42));
            if (appLogo != null)
            {
                using (GraphicsPath logoClip = UiStyle.CreateRoundedRect(logoRect, S(10)))
                {
                    GraphicsState state = g.Save();
                    g.SetClip(logoClip);
                    g.DrawImage(appLogo, logoRect);
                    g.Restore(state);

                    using (Pen logoBorder = new Pen(Color.FromArgb(65, 255, 255, 255), 1))
                    {
                        g.DrawPath(logoBorder, logoClip);
                    }
                }
            }

            // 标题与自适应版本胶囊
            int textX = S(78);
            int titleY = S(20);
            using (Font titleFont = new Font("Microsoft YaHei UI", 13f, FontStyle.Bold))
            using (Font badgeFont = new Font("Segoe UI", 8f, FontStyle.Bold))
            using (Font subFont = new Font("Microsoft YaHei UI", 8.5f, FontStyle.Regular))
            {
                TextFormatFlags measureFlags = TextFormatFlags.NoPadding | TextFormatFlags.SingleLine;
                Size titleSize = TextRenderer.MeasureText(g, AppName, titleFont, new Size(int.MaxValue, int.MaxValue), measureFlags);
                TextRenderer.DrawText(g, AppName, titleFont, new Point(textX, titleY), UiStyle.TextMain, measureFlags);

                string versionText = "v" + AppVersion;
                Size badgeTextSize = TextRenderer.MeasureText(g, versionText, badgeFont, new Size(int.MaxValue, int.MaxValue), measureFlags);
                int badgePadX = S(8);
                int badgeW = badgeTextSize.Width + badgePadX * 2;
                int badgeH = Math.Max(S(20), badgeTextSize.Height + S(5));
                int badgeX = textX + titleSize.Width + S(10);
                int badgeY = titleY + (titleSize.Height - badgeH) / 2;

                Rectangle badgeRect = new Rectangle(badgeX, badgeY, badgeW, badgeH);
                using (GraphicsPath badgePath = UiStyle.CreateRoundedRect(badgeRect, S(6)))
                using (SolidBrush badgeBg = new SolidBrush(Color.FromArgb(20, 46, 38)))
                using (Pen badgeBorder = new Pen(Color.FromArgb(32, 82, 66), 1))
                {
                    g.FillPath(badgeBg, badgePath);
                    g.DrawPath(badgeBorder, badgePath);
                }

                TextRenderer.DrawText(
                    g,
                    versionText,
                    badgeFont,
                    badgeRect,
                    UiStyle.EmeraldBright,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPadding);

                // 副标题
                TextRenderer.DrawText(
                    g,
                    "Windows 现代化内网穿透与本地端口管理管家",
                    subFont,
                    new Point(textX, titleY + titleSize.Height + S(5)),
                    UiStyle.TextSub,
                    measureFlags);
            }

            // 底部左侧辅助信息
            using (Font footFont = new Font("Microsoft YaHei UI", 8.2f, FontStyle.Regular))
            {
                Rectangle footRect = new Rectangle(S(24), footerY, S(280), footerH);
                TextRenderer.DrawText(
                    g,
                    "用户级安装 · 无需管理员权限 · 随时可卸载",
                    footFont,
                    footRect,
                    UiStyle.TextMuted,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPadding);
            }

            // Windows 10 无 DWM 原生圆角时绘制 1px 精致外框
            if (!usesDwmRoundedCorners)
            {
                using (Pen borderPen = new Pen(UiStyle.BorderLight, 1))
                {
                    g.DrawRectangle(borderPen, 0, 0, this.Width - 1, this.Height - 1);
                }
            }
        }

        private void InitializeModernUI()
        {
            int headerH = S(84);
            int footerH = S(64);
            int marginX = S(24);
            int cardWidth = this.Width - marginX * 2;

            // 顶栏拖动支持
            this.MouseDown += (s, e) =>
            {
                if (e.Button == MouseButtons.Left && e.Y <= headerH)
                {
                    ReleaseCapture();
                    SendMessage(this.Handle, WM_NCLBUTTONDOWN, HTCAPTION, 0);
                }
            };

            // 右上角矢量窗口按钮
            int winBtnW = S(32);
            int winBtnH = S(28);
            int winBtnY = S(12);

            ModernWindowButton btnClose = new ModernWindowButton(WindowButtonKind.Close, dpiScale);
            btnClose.Size = new Size(winBtnW, winBtnH);
            btnClose.Location = new Point(this.Width - S(12) - winBtnW, winBtnY);
            btnClose.Click += (s, e) =>
            {
                if (!isInstalling)
                {
                    Application.Exit();
                }
            };
            this.Controls.Add(btnClose);

            ModernWindowButton btnMin = new ModernWindowButton(WindowButtonKind.Minimize, dpiScale);
            btnMin.Size = new Size(winBtnW, winBtnH);
            btnMin.Location = new Point(btnClose.Left - S(4) - winBtnW, winBtnY);
            btnMin.Click += (s, e) => this.WindowState = FormWindowState.Minimized;
            this.Controls.Add(btnMin);

            // 主配置卡片
            cardPanel = new RoundedPanel();
            cardPanel.BackColor = UiStyle.WindowBg;
            cardPanel.FillColor = UiStyle.CardBg;
            cardPanel.BorderColor = UiStyle.Border;
            cardPanel.CornerRadius = S(10);
            cardPanel.Location = new Point(marginX, headerH + S(20));
            cardPanel.Size = new Size(cardWidth, S(246));

            int padX = S(20);
            int innerW = cardWidth - padX * 2;

            // 1. 安装路径标题行
            Label lblPath = new Label();
            lblPath.Text = "安装位置";
            lblPath.Font = new Font("Microsoft YaHei UI", 9f, FontStyle.Bold);
            lblPath.ForeColor = UiStyle.TextMain;
            lblPath.BackColor = UiStyle.CardBg;
            lblPath.AutoSize = true;
            lblPath.Location = new Point(padX, S(18));
            cardPanel.Controls.Add(lblPath);

            Label lblPathHint = new Label();
            lblPathHint.Text = "默认用户目录 · 约需 85 MB";
            lblPathHint.Font = new Font("Microsoft YaHei UI", 8f, FontStyle.Regular);
            lblPathHint.ForeColor = UiStyle.TextMuted;
            lblPathHint.BackColor = UiStyle.CardBg;
            lblPathHint.TextAlign = ContentAlignment.MiddleRight;
            lblPathHint.Size = new Size(S(210), S(20));
            lblPathHint.Location = new Point(padX + innerW - S(210), S(18));
            cardPanel.Controls.Add(lblPathHint);

            // 路径输入框容器
            int pathBoxH = S(38);
            pathContainer = new RoundedPanel();
            pathContainer.BackColor = UiStyle.CardBg;
            pathContainer.FillColor = UiStyle.InputBg;
            pathContainer.BorderColor = UiStyle.BorderLight;
            pathContainer.CornerRadius = S(8);
            pathContainer.Location = new Point(padX, S(44));
            pathContainer.Size = new Size(innerW, pathBoxH);

            int browseW = S(72);
            int browseH = S(28);
            int browseRightPad = S(5);

            txtPath = new TextBox();
            txtPath.Text = defaultInstallDir;
            txtPath.Font = new Font("Consolas", 9.2f, FontStyle.Regular);
            txtPath.BackColor = UiStyle.InputBg;
            txtPath.ForeColor = UiStyle.TextMain;
            txtPath.BorderStyle = BorderStyle.None;
            txtPath.TabStop = false;
            int txtH = txtPath.PreferredHeight;
            txtPath.Location = new Point(S(12), Math.Max(S(4), (pathBoxH - txtH) / 2));
            txtPath.Size = new Size(innerW - browseW - S(26), txtH);
            txtPath.GotFocus += (s, e) =>
            {
                pathContainer.BorderColor = UiStyle.Primary;
                pathContainer.Invalidate();
            };
            txtPath.LostFocus += (s, e) =>
            {
                pathContainer.BorderColor = UiStyle.BorderLight;
                pathContainer.Invalidate();
                CheckExistingInstallation(txtPath.Text.Trim());
            };
            pathContainer.Controls.Add(txtPath);

            btnBrowse = new ModernButton(dpiScale);
            btnBrowse.BackColor = UiStyle.InputBg;
            btnBrowse.Text = "浏览...";
            btnBrowse.Font = new Font("Microsoft YaHei UI", 8.5f, FontStyle.Regular);
            btnBrowse.Size = new Size(browseW, browseH);
            btnBrowse.Location = new Point(innerW - browseW - browseRightPad, (pathBoxH - browseH) / 2);
            btnBrowse.NormalColor = Color.FromArgb(36, 36, 42);
            btnBrowse.HoverColor = Color.FromArgb(48, 48, 56);
            btnBrowse.PressedColor = Color.FromArgb(30, 30, 36);
            btnBrowse.BorderColor = Color.FromArgb(58, 58, 68);
            btnBrowse.TextColor = UiStyle.TextMain;
            btnBrowse.CornerRadius = S(6);
            btnBrowse.Click += (s, e) =>
            {
                using (FolderBrowserDialog fbd = new FolderBrowserDialog())
                {
                    fbd.Description = "选择 Easy Tunnel 安装目录";
                    fbd.SelectedPath = txtPath.Text;
                    if (fbd.ShowDialog() == DialogResult.OK)
                    {
                        string chosen = fbd.SelectedPath;
                        if (!chosen.EndsWith("EasyTunnel", StringComparison.OrdinalIgnoreCase))
                        {
                            chosen = Path.Combine(chosen, "EasyTunnel");
                        }
                        txtPath.Text = chosen;
                        txtPath.SelectionLength = 0;
                        CheckExistingInstallation(chosen);
                    }
                }
            };
            pathContainer.Controls.Add(btnBrowse);
            cardPanel.Controls.Add(pathContainer);

            // 2. 安装选项复选框
            chkDesktop = new ModernCheckBox(dpiScale);
            chkDesktop.Text = "在桌面创建 Easy Tunnel 快捷方式";
            chkDesktop.Checked = true;
            chkDesktop.BackColor = UiStyle.CardBg;
            chkDesktop.Location = new Point(padX, S(98));
            chkDesktop.Size = new Size(innerW, S(26));
            cardPanel.Controls.Add(chkDesktop);

            chkLaunch = new ModernCheckBox(dpiScale);
            chkLaunch.Text = "安装完成后自动启动 Easy Tunnel";
            chkLaunch.Checked = true;
            chkLaunch.BackColor = UiStyle.CardBg;
            chkLaunch.Location = new Point(padX, S(130));
            chkLaunch.Size = new Size(innerW, S(26));
            cardPanel.Controls.Add(chkLaunch);

            // 3. 柔和状态提示与进度融合 Banner
            statusBanner = new StatusBannerPanel(dpiScale);
            statusBanner.BackColor = UiStyle.CardBg;
            statusBanner.Location = new Point(padX, S(170));
            statusBanner.Size = new Size(innerW, S(58));
            statusBanner.SetInfo(
                BannerKind.Info,
                "准备就绪，点击下方按钮开始安装",
                "安装与升级均自动保留现有隧道配置及 Token 凭据。");
            cardPanel.Controls.Add(statusBanner);

            this.Controls.Add(cardPanel);

            // 底部按钮区
            int btnH = S(36);
            int btnY = this.Height - footerH + (footerH - btnH) / 2;

            btnAction = new ModernButton(dpiScale);
            btnAction.BackColor = UiStyle.FooterBg;
            btnAction.Text = "立即安装";
            btnAction.Size = new Size(S(116), btnH);
            btnAction.Location = new Point(this.Width - marginX - S(116), btnY);
            btnAction.NormalColor = UiStyle.Primary;
            btnAction.HoverColor = UiStyle.PrimaryHover;
            btnAction.PressedColor = UiStyle.PrimaryPressed;
            btnAction.BorderColor = Color.Transparent;
            btnAction.TextColor = Color.White;
            btnAction.CornerRadius = S(7);
            btnAction.Font = new Font("Microsoft YaHei UI", 9f, FontStyle.Bold);
            btnAction.Click += BtnAction_Click;
            this.Controls.Add(btnAction);

            btnCancel = new ModernButton(dpiScale);
            btnCancel.BackColor = UiStyle.FooterBg;
            btnCancel.Text = "取消";
            btnCancel.Size = new Size(S(82), btnH);
            btnCancel.Location = new Point(btnAction.Left - S(10) - S(82), btnY);
            btnCancel.NormalColor = Color.FromArgb(34, 34, 40);
            btnCancel.HoverColor = Color.FromArgb(46, 46, 54);
            btnCancel.PressedColor = Color.FromArgb(28, 28, 34);
            btnCancel.BorderColor = UiStyle.BorderLight;
            btnCancel.TextColor = Color.FromArgb(212, 212, 216);
            btnCancel.CornerRadius = S(7);
            btnCancel.Font = new Font("Microsoft YaHei UI", 9f, FontStyle.Regular);
            btnCancel.Click += (s, e) => Application.Exit();
            this.Controls.Add(btnCancel);
        }

        private void CheckExistingInstallation(string targetDir)
        {
            if (isInstalling || isCompleted)
            {
                return;
            }

            try
            {
                if (!string.IsNullOrEmpty(targetDir) && File.Exists(Path.Combine(targetDir, "easy_tunnel.exe")))
                {
                    isUpdating = true;
                    btnAction.Text = "更新安装";
                    statusBanner.SetInfo(
                        BannerKind.Update,
                        "检测到已安装 Easy Tunnel，将执行无损覆盖更新",
                        "所有已有隧道配置与 Token 凭据均会完整保留。");
                }
                else
                {
                    isUpdating = false;
                    btnAction.Text = "立即安装";
                    statusBanner.SetInfo(
                        BannerKind.Info,
                        "准备就绪，将安装至当前用户目录",
                        "后续版本支持直接无损覆盖升级，安全保留配置与凭据。");
                }
            }
            catch { }
        }

        private void BtnAction_Click(object sender, EventArgs e)
        {
            if (isCompleted)
            {
                if (chkLaunch.Checked)
                {
                    LaunchApp(txtPath.Text.Trim());
                }
                Application.Exit();
                return;
            }

            string targetDir = txtPath.Text.Trim();
            if (string.IsNullOrEmpty(targetDir))
            {
                statusBanner.SetInfo(BannerKind.Error, "请输入有效的安装路径", "安装目录不能为空，请点击“浏览...”重新选择。");
                return;
            }

            isInstalling = true;
            btnAction.Enabled = false;
            btnCancel.Enabled = false;
            btnBrowse.Enabled = false;
            txtPath.ReadOnly = true;
            txtPath.ForeColor = UiStyle.TextMuted;
            chkDesktop.Enabled = false;
            chkLaunch.Enabled = false;

            bool createDesktop = chkDesktop.Checked;
            statusBanner.SetProgress("正在准备安装环境...", 5);

            Thread worker = new Thread(() =>
            {
                try
                {
                    UpdateProgress("正在准备安装目录...", 18);
                    if (!Directory.Exists(targetDir))
                    {
                        Directory.CreateDirectory(targetDir);
                    }

                    UpdateProgress("正在解压核心应用组件...", 22);
                    ExtractEmbeddedPackage(targetDir, createDesktop);

                    this.Invoke(new Action(() =>
                    {
                        isInstalling = false;
                        isCompleted = true;
                        statusBanner.SetInfo(
                            BannerKind.Success,
                            isUpdating ? "更新安装成功！" : "安装完成！",
                            chkLaunch.Checked
                                ? "点击下方“完成”按钮即可自动启动 Easy Tunnel。"
                                : "已准备就绪，可随时从开始菜单或桌面启动。");
                        btnCancel.Visible = false;
                        btnAction.Text = "完成";
                        btnAction.NormalColor = UiStyle.Emerald;
                        btnAction.HoverColor = Color.FromArgb(5, 150, 105);
                        btnAction.PressedColor = Color.FromArgb(4, 120, 87);
                        btnAction.Enabled = true;
                    }));
                }
                catch (Exception ex)
                {
                    this.Invoke(new Action(() =>
                    {
                        isInstalling = false;
                        statusBanner.SetInfo(BannerKind.Error, "安装过程中发生错误", ex.Message);
                        btnAction.Enabled = true;
                        btnCancel.Enabled = true;
                        btnBrowse.Enabled = true;
                        txtPath.ReadOnly = false;
                        txtPath.ForeColor = UiStyle.TextMain;
                        chkDesktop.Enabled = true;
                        chkLaunch.Enabled = true;
                    }));
                }
            });
            worker.IsBackground = true;
            worker.Start();
        }

        private void UpdateProgress(string text, int percent)
        {
            if (this.InvokeRequired)
            {
                this.Invoke(new Action<string, int>(UpdateProgress), text, percent);
                return;
            }
            statusBanner.SetProgress(text, percent);
        }

        private static string ReadMaintenanceScript()
        {
            using (Stream stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("Uninstall.ps1"))
            {
                if (stream == null)
                {
                    throw new InvalidOperationException("安装程序内未检测到安全维护脚本。");
                }
                using (StreamReader reader = new StreamReader(stream))
                {
                    return reader.ReadToEnd();
                }
            }
        }

        private static string ReadPackageVersion()
        {
            using (Stream stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("package_version.txt"))
            {
                if (stream == null) return Assembly.GetExecutingAssembly().GetName().Version.ToString(3);
                using (StreamReader reader = new StreamReader(stream)) return reader.ReadToEnd().Trim();
            }
        }

        private static string ReadPackageBuildNumber()
        {
            object[] attributes = Assembly.GetExecutingAssembly().GetCustomAttributes(typeof(AssemblyFileVersionAttribute), false);
            Version version;
            if (attributes.Length != 1 ||
                !Version.TryParse(((AssemblyFileVersionAttribute)attributes[0]).Version, out version) ||
                version.Revision < 0)
                throw new InvalidDataException("安装包缺少有效的构建号。");
            return version.Revision.ToString(System.Globalization.CultureInfo.InvariantCulture);
        }

        private static void KillRunningProcess(string targetDir)
        {
            string fullTarget = Path.GetFullPath(targetDir).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            if (!File.Exists(Path.Combine(fullTarget, "easy_tunnel.exe"))) return;
            string temporaryRoot = Path.GetFullPath(Path.GetTempPath());
            string scriptPath = Path.GetFullPath(Path.Combine(temporaryRoot, "EasyTunnel-maintenance-" + Guid.NewGuid().ToString("N") + ".ps1"));
            if (!scriptPath.StartsWith(temporaryRoot, StringComparison.OrdinalIgnoreCase))
            {
                throw new InvalidOperationException("无法确认安装维护脚本的临时路径。");
            }
            try
            {
                File.WriteAllText(scriptPath, ReadMaintenanceScript(), new System.Text.UTF8Encoding(true));
                string systemDirectory = Environment.Is64BitOperatingSystem && !Environment.Is64BitProcess ? "Sysnative" : "System32";
                string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), systemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe");
                ProcessStartInfo start = new ProcessStartInfo(powershell);
                start.Arguments = "-NoProfile -ExecutionPolicy Bypass -File \"" + scriptPath + "\" -InstallDirectory \"" + fullTarget + "\" -StopOnly";
                start.UseShellExecute = false;
                start.CreateNoWindow = true;
                using (Process process = Process.Start(start))
                {
                    if (process == null) throw new InvalidOperationException("无法启动安装维护脚本。");
                    if (!process.WaitForExit(30000))
                    {
                        process.Kill();
                        throw new InvalidOperationException("安装维护脚本停止旧进程超时，请重试。");
                    }
                    if (process.ExitCode != 0) throw new InvalidOperationException("无法停止该安装目录的旧进程，请检查权限后重试。");
                }
            }
            finally
            {
                if (File.Exists(scriptPath)) File.Delete(scriptPath);
            }
        }

        private void ExtractEmbeddedPackage(string targetDir, bool createDesktop)
        {
            InstallEmbeddedPackageStatic(targetDir, createDesktop, UpdateProgress);
        }

        private static void InstallEmbeddedPackageStatic(string targetDir, bool createDesktop, Action<string, int> progress)
        {
            Assembly assembly = Assembly.GetExecutingAssembly();
            using (Stream stream = assembly.GetManifestResourceStream("app_package.zip"))
            using (Stream manifest = assembly.GetManifestResourceStream("package_manifest.txt"))
            {
                if (stream == null || manifest == null)
                {
                    throw new Exception("安装程序内未检测到嵌入的核心资源包。");
                }

                InstallerTransaction.Install(targetDir, stream, manifest, AppVersion,
                    ReadMaintenanceScript(), createDesktop, true,
                    KillRunningProcess, progress, null, ValidateStartup, null, 90000, ReadMaintenanceUninstaller());
            }
        }

        private static byte[] ReadMaintenanceUninstaller()
        {
            using (Stream stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("Uninstall.exe"))
            {
                if (stream == null) return null;
                using (MemoryStream buffer = new MemoryStream())
                {
                    stream.CopyTo(buffer);
                    return buffer.ToArray();
                }
            }
        }

        internal static int RunSilentUpdate(string targetDir, bool restart)
        {
            string effectiveTarget = string.IsNullOrWhiteSpace(targetDir) ? null : targetDir.Trim('"');
            if (string.IsNullOrEmpty(effectiveTarget))
            {
                using (Microsoft.Win32.RegistryKey key = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(InstallerEnvironment.CurrentUser().RegistryPath))
                {
                    if (key != null) effectiveTarget = Convert.ToString(key.GetValue("InstallLocation", null), System.Globalization.CultureInfo.InvariantCulture);
                }
            }
            if (string.IsNullOrWhiteSpace(effectiveTarget))
            {
                effectiveTarget = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", "EasyTunnel");
            }

            bool desktopShortcutExists = File.Exists(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory), "Easy Tunnel.lnk"));
            return SilentInstallerRunner.Execute(
                effectiveTarget,
                delegate(string installRoot) { InstallEmbeddedPackageStatic(installRoot, desktopShortcutExists, null); },
                restart ? new Action<string>(LaunchApp) : null);
        }

        private static void ValidateStartup(string targetDir)
        {
            InstallerTransaction.ValidateApplicationStartup(targetDir, AppVersion, ReadPackageBuildNumber(),
                File.ReadAllLines(Path.Combine(targetDir, "install_manifest.txt")));
        }

        private static void CreateUninstallerScript(string targetDir)
        {
            InstallerTransaction.WriteMaintenanceFiles(targetDir, ReadMaintenanceScript());
        }

        private static void LaunchApp(string targetDir)
        {
            try
            {
                string exePath = Path.Combine(targetDir, "easy_tunnel.exe");
                ProcessStartInfo psi = new ProcessStartInfo(exePath);
                psi.WorkingDirectory = targetDir;
                Process.Start(psi);
            }
            catch { }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                if (appLogo != null)
                {
                    appLogo.Dispose();
                    appLogo = null;
                }
            }
            base.Dispose(disposing);
        }
    }

    internal enum WindowButtonKind
    {
        Minimize,
        Close
    }

    internal class ModernWindowButton : Control
    {
        private readonly WindowButtonKind kind;
        private readonly float scale;
        private bool isHovered = false;
        private bool isPressed = false;

        public ModernWindowButton(WindowButtonKind kind, float scale)
        {
            this.kind = kind;
            this.scale = scale;
            SetStyle(ControlStyles.Selectable, false);
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer, true);
            this.BackColor = UiStyle.HeaderBg;
            this.Cursor = Cursors.Hand;
        }

        protected override void OnMouseEnter(EventArgs e) { base.OnMouseEnter(e); isHovered = true; Invalidate(); }
        protected override void OnMouseLeave(EventArgs e) { base.OnMouseLeave(e); isHovered = false; isPressed = false; Invalidate(); }
        protected override void OnMouseDown(MouseEventArgs e) { base.OnMouseDown(e); isPressed = true; Invalidate(); }
        protected override void OnMouseUp(MouseEventArgs e) { base.OnMouseUp(e); isPressed = false; Invalidate(); }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;

            using (SolidBrush parentBg = new SolidBrush(UiStyle.HeaderBg))
            {
                g.FillRectangle(parentBg, this.ClientRectangle);
            }

            if (isHovered || isPressed)
            {
                Color hoverBg = kind == WindowButtonKind.Close
                    ? (isPressed ? Color.FromArgb(185, 28, 28) : Color.FromArgb(220, 38, 38))
                    : (isPressed ? Color.FromArgb(52, 52, 60) : Color.FromArgb(40, 40, 48));

                Rectangle bgRect = new Rectangle(0, 0, this.Width - 1, this.Height - 1);
                using (GraphicsPath path = UiStyle.CreateRoundedRect(bgRect, (int)Math.Round(6 * scale)))
                using (SolidBrush b = new SolidBrush(hoverBg))
                {
                    g.FillPath(b, path);
                }
            }

            Color fg = isHovered ? Color.White : Color.FromArgb(156, 163, 175);
            float cx = this.Width / 2.0f;
            float cy = this.Height / 2.0f;
            float penW = Math.Max(1.25f, 1.35f * scale);

            using (Pen pen = new Pen(fg, penW))
            {
                pen.StartCap = LineCap.Round;
                pen.EndCap = LineCap.Round;

                if (kind == WindowButtonKind.Minimize)
                {
                    float half = 4.5f * scale;
                    g.DrawLine(pen, cx - half, cy, cx + half, cy);
                }
                else
                {
                    float half = 4.2f * scale;
                    g.DrawLine(pen, cx - half, cy - half, cx + half, cy + half);
                    g.DrawLine(pen, cx + half, cy - half, cx - half, cy + half);
                }
            }
        }
    }

    internal class RoundedPanel : Panel
    {
        public Color FillColor { get; set; }
        public Color BorderColor { get; set; }
        public int CornerRadius { get; set; }

        public RoundedPanel()
        {
            FillColor = UiStyle.CardBg;
            BorderColor = UiStyle.Border;
            CornerRadius = 8;
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;

            using (SolidBrush clear = new SolidBrush(this.BackColor))
            {
                g.FillRectangle(clear, this.ClientRectangle);
            }

            Rectangle rect = new Rectangle(0, 0, this.Width - 1, this.Height - 1);
            using (GraphicsPath path = UiStyle.CreateRoundedRect(rect, CornerRadius))
            using (SolidBrush fill = new SolidBrush(FillColor))
            {
                g.FillPath(fill, path);
                if (BorderColor != Color.Transparent && BorderColor.A > 0)
                {
                    using (Pen pen = new Pen(BorderColor, 1))
                    {
                        g.DrawPath(pen, path);
                    }
                }
            }
        }
    }

    internal enum BannerKind
    {
        Info,
        Update,
        Progress,
        Success,
        Error
    }

    internal class StatusBannerPanel : Control
    {
        private readonly float scale;
        private BannerKind kind = BannerKind.Info;
        private string title = "";
        private string subtitle = "";
        private int progress = 0;

        public StatusBannerPanel(float scale)
        {
            this.scale = scale;
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        }

        private int S(int px) { return (int)Math.Round(px * scale); }

        public void SetInfo(BannerKind kind, string title, string subtitle)
        {
            this.kind = kind;
            this.title = title ?? "";
            this.subtitle = subtitle ?? "";
            Invalidate();
        }

        public void SetProgress(string statusText, int percent)
        {
            this.kind = BannerKind.Progress;
            this.title = statusText ?? "";
            this.progress = Math.Min(100, Math.Max(0, percent));
            Invalidate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = TextRenderingHint.ClearTypeGridFit;

            using (SolidBrush clear = new SolidBrush(this.BackColor))
            {
                g.FillRectangle(clear, this.ClientRectangle);
            }

            Color bg;
            Color border;
            Color accent;
            Color titleColor;
            Color subColor;

            switch (kind)
            {
                case BannerKind.Update:
                case BannerKind.Success:
                    bg = Color.FromArgb(18, 36, 30);
                    border = Color.FromArgb(30, 68, 56);
                    accent = UiStyle.EmeraldBright;
                    titleColor = Color.FromArgb(209, 250, 229);
                    subColor = Color.FromArgb(134, 219, 184);
                    break;
                case BannerKind.Error:
                    bg = Color.FromArgb(40, 22, 24);
                    border = Color.FromArgb(84, 38, 42);
                    accent = Color.FromArgb(248, 113, 113);
                    titleColor = Color.FromArgb(254, 202, 202);
                    subColor = Color.FromArgb(228, 148, 148);
                    break;
                case BannerKind.Progress:
                    bg = Color.FromArgb(22, 26, 34);
                    border = Color.FromArgb(40, 52, 72);
                    accent = UiStyle.Primary;
                    titleColor = UiStyle.TextMain;
                    subColor = UiStyle.TextSub;
                    break;
                default:
                    bg = Color.FromArgb(22, 26, 34);
                    border = Color.FromArgb(38, 48, 66);
                    accent = Color.FromArgb(96, 165, 250);
                    titleColor = Color.FromArgb(224, 236, 255);
                    subColor = Color.FromArgb(148, 168, 198);
                    break;
            }

            Rectangle rect = new Rectangle(0, 0, this.Width - 1, this.Height - 1);
            using (GraphicsPath path = UiStyle.CreateRoundedRect(rect, S(8)))
            using (SolidBrush fill = new SolidBrush(bg))
            using (Pen pen = new Pen(border, 1))
            {
                g.FillPath(fill, path);
                g.DrawPath(pen, path);
            }

            int padX = S(14);
            if (kind == BannerKind.Progress)
            {
                using (Font statusFont = new Font("Microsoft YaHei UI", 8.5f, FontStyle.Regular))
                using (Font pctFont = new Font("Segoe UI", 8.5f, FontStyle.Bold))
                {
                    Rectangle textRect = new Rectangle(padX, S(10), this.Width - padX * 2 - S(48), S(20));
                    TextRenderer.DrawText(
                        g,
                        title,
                        statusFont,
                        textRect,
                        titleColor,
                        TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPadding);

                    Rectangle pctRect = new Rectangle(this.Width - padX - S(44), S(10), S(44), S(20));
                    TextRenderer.DrawText(
                        g,
                        progress + "%",
                        pctFont,
                        pctRect,
                        UiStyle.EmeraldBright,
                        TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPadding);
                }

                int barH = S(6);
                Rectangle trackRect = new Rectangle(padX, this.Height - S(16), this.Width - padX * 2, barH);
                using (GraphicsPath trackPath = UiStyle.CreateRoundedRect(trackRect, barH / 2))
                using (SolidBrush trackBrush = new SolidBrush(Color.FromArgb(36, 44, 58)))
                {
                    g.FillPath(trackBrush, trackPath);
                }

                if (progress > 0)
                {
                    int fillW = Math.Max(barH, (int)Math.Round(trackRect.Width * (progress / 100.0)));
                    Rectangle fillRect = new Rectangle(trackRect.X, trackRect.Y, Math.Min(trackRect.Width, fillW), barH);
                    using (GraphicsPath fillPath = UiStyle.CreateRoundedRect(fillRect, barH / 2))
                    using (LinearGradientBrush barBrush = new LinearGradientBrush(
                        trackRect,
                        UiStyle.Primary,
                        UiStyle.EmeraldBright,
                        LinearGradientMode.Horizontal))
                    {
                        g.FillPath(barBrush, fillPath);
                    }
                }
                return;
            }

            // 左侧状态点
            int dotSize = S(8);
            Rectangle dotRect = new Rectangle(padX, S(15), dotSize, dotSize);
            using (SolidBrush halo = new SolidBrush(Color.FromArgb(45, accent)))
            {
                g.FillEllipse(halo, dotRect.X - S(3), dotRect.Y - S(3), dotSize + S(6), dotSize + S(6));
            }
            using (SolidBrush dotBrush = new SolidBrush(accent))
            {
                g.FillEllipse(dotBrush, dotRect);
            }

            int contentX = padX + dotSize + S(12);
            int contentW = this.Width - contentX - padX;
            using (Font titleFont = new Font("Microsoft YaHei UI", 8.6f, FontStyle.Bold))
            using (Font subFont = new Font("Microsoft YaHei UI", 8.1f, FontStyle.Regular))
            {
                Rectangle tRect = new Rectangle(contentX, S(10), contentW, S(19));
                TextRenderer.DrawText(
                    g,
                    title,
                    titleFont,
                    tRect,
                    titleColor,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPadding);

                Rectangle sRect = new Rectangle(contentX, S(31), contentW, S(18));
                TextRenderer.DrawText(
                    g,
                    subtitle,
                    subFont,
                    sRect,
                    subColor,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPadding);
            }
        }
    }

    public class ModernButton : Control
    {
        private readonly float scale;
        private Color _normalColor = UiStyle.Primary;
        private Color _hoverColor = UiStyle.PrimaryHover;
        private Color _pressedColor = UiStyle.PrimaryPressed;
        private Color _borderColor = Color.Transparent;
        private Color _textColor = Color.White;
        private int _cornerRadius = 6;
        private bool isHovered = false;
        private bool isPressed = false;

        public Color NormalColor { get { return _normalColor; } set { _normalColor = value; Invalidate(); } }
        public Color HoverColor { get { return _hoverColor; } set { _hoverColor = value; Invalidate(); } }
        public Color PressedColor { get { return _pressedColor; } set { _pressedColor = value; Invalidate(); } }
        public Color BorderColor { get { return _borderColor; } set { _borderColor = value; Invalidate(); } }
        public Color TextColor { get { return _textColor; } set { _textColor = value; Invalidate(); } }
        public int CornerRadius { get { return _cornerRadius; } set { _cornerRadius = value; Invalidate(); } }

        public ModernButton(float scale)
        {
            this.scale = scale;
            SetStyle(ControlStyles.Selectable, false);
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer, true);
            this.Cursor = Cursors.Hand;
        }

        protected override void OnMouseEnter(EventArgs e) { base.OnMouseEnter(e); isHovered = true; Invalidate(); }
        protected override void OnMouseLeave(EventArgs e) { base.OnMouseLeave(e); isHovered = false; isPressed = false; Invalidate(); }
        protected override void OnMouseDown(MouseEventArgs e) { base.OnMouseDown(e); if (e.Button == MouseButtons.Left) { isPressed = true; Invalidate(); } }
        protected override void OnMouseUp(MouseEventArgs e) { base.OnMouseUp(e); isPressed = false; Invalidate(); }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;

            using (SolidBrush clear = new SolidBrush(this.BackColor))
            {
                g.FillRectangle(clear, this.ClientRectangle);
            }

            Color bg;
            if (!this.Enabled)
            {
                bg = Color.FromArgb(40, 40, 46);
            }
            else if (isPressed)
            {
                bg = _pressedColor;
            }
            else if (isHovered)
            {
                bg = _hoverColor;
            }
            else
            {
                bg = _normalColor;
            }

            Rectangle rect = new Rectangle(0, 0, this.Width - 1, this.Height - 1);
            using (GraphicsPath path = UiStyle.CreateRoundedRect(rect, _cornerRadius))
            using (SolidBrush fill = new SolidBrush(bg))
            {
                g.FillPath(fill, path);
                if (_borderColor != Color.Transparent && _borderColor.A > 0)
                {
                    using (Pen pen = new Pen(this.Enabled ? _borderColor : Color.FromArgb(52, 52, 58), 1))
                    {
                        g.DrawPath(pen, path);
                    }
                }
            }

            TextRenderer.DrawText(
                g,
                this.Text,
                this.Font,
                this.ClientRectangle,
                this.Enabled ? _textColor : Color.FromArgb(115, 115, 125),
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPadding);
        }
    }

    public class ModernCheckBox : Control
    {
        private readonly float scale;
        private bool _checked = false;
        private bool isHovered = false;

        public bool Checked
        {
            get { return _checked; }
            set { _checked = value; Invalidate(); }
        }

        public ModernCheckBox(float scale)
        {
            this.scale = scale;
            SetStyle(ControlStyles.Selectable, false);
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer, true);
            this.Cursor = Cursors.Hand;
        }

        private int S(int px) { return (int)Math.Round(px * scale); }

        protected override void OnMouseEnter(EventArgs e) { base.OnMouseEnter(e); isHovered = true; Invalidate(); }
        protected override void OnMouseLeave(EventArgs e) { base.OnMouseLeave(e); isHovered = false; Invalidate(); }

        protected override void OnClick(EventArgs e)
        {
            if (this.Enabled)
            {
                Checked = !Checked;
                base.OnClick(e);
            }
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;

            using (SolidBrush clear = new SolidBrush(this.BackColor))
            {
                g.FillRectangle(clear, this.ClientRectangle);
            }

            int boxSize = S(16);
            int boxY = (this.Height - boxSize) / 2;
            Rectangle boxRect = new Rectangle(0, boxY, boxSize, boxSize);
            int radius = S(4);

            using (GraphicsPath boxPath = UiStyle.CreateRoundedRect(boxRect, radius))
            {
                if (_checked)
                {
                    Color fillCol = !this.Enabled
                        ? Color.FromArgb(52, 74, 112)
                        : (isHovered ? UiStyle.PrimaryHover : UiStyle.Primary);

                    using (SolidBrush bg = new SolidBrush(fillCol))
                    {
                        g.FillPath(bg, boxPath);
                    }

                    using (Pen checkPen = new Pen(Color.White, Math.Max(1.6f, 1.8f * scale)))
                    {
                        checkPen.StartCap = LineCap.Round;
                        checkPen.EndCap = LineCap.Round;
                        checkPen.LineJoin = LineJoin.Round;

                        PointF[] pts = new PointF[]
                        {
                            new PointF(boxRect.X + boxSize * 0.23f, boxRect.Y + boxSize * 0.52f),
                            new PointF(boxRect.X + boxSize * 0.43f, boxRect.Y + boxSize * 0.72f),
                            new PointF(boxRect.X + boxSize * 0.78f, boxRect.Y + boxSize * 0.30f)
                        };
                        g.DrawLines(checkPen, pts);
                    }
                }
                else
                {
                    Color borderCol = isHovered ? UiStyle.TextSub : UiStyle.BorderLight;
                    using (SolidBrush bg = new SolidBrush(UiStyle.InputBg))
                    using (Pen border = new Pen(borderCol, 1))
                    {
                        g.FillPath(bg, boxPath);
                        g.DrawPath(border, boxPath);
                    }
                }
            }

            using (Font f = new Font("Microsoft YaHei UI", 8.8f, FontStyle.Regular))
            {
                Rectangle textRect = new Rectangle(boxSize + S(10), 0, this.Width - boxSize - S(10), this.Height);
                Color textCol = this.Enabled
                    ? (isHovered ? Color.White : Color.FromArgb(228, 228, 231))
                    : UiStyle.TextMuted;

                TextRenderer.DrawText(
                    g,
                    this.Text,
                    f,
                    textRect,
                    textCol,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPadding);
            }
        }
    }
}
