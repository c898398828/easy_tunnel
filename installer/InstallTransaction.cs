using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Xml;
using Microsoft.Win32;

namespace EasyTunnelInstaller
{
    internal sealed class InstallerEnvironment
    {
        internal readonly string RegistryPath;
        internal readonly string DesktopDirectory;
        internal readonly string StartMenuDirectory;

        internal InstallerEnvironment(string registryPath, string desktopDirectory, string startMenuDirectory)
        {
            if (string.IsNullOrWhiteSpace(registryPath)) throw new ArgumentException("Missing registry scope");
            RegistryPath = registryPath;
            DesktopDirectory = Path.GetFullPath(desktopDirectory);
            StartMenuDirectory = Path.GetFullPath(startMenuDirectory);
        }

        internal static InstallerEnvironment CurrentUser()
        {
            return new InstallerEnvironment(@"Software\Microsoft\Windows\CurrentVersion\Uninstall\EasyTunnel",
                Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory),
                Environment.GetFolderPath(Environment.SpecialFolder.Programs));
        }
    }

    internal sealed class UpgradeFile
    {
        internal string Name;
        internal string Scope;
        internal bool OldExists;
        internal long OldSize;
        internal long OldTicks;
        internal string OldHash;
        internal bool NewExists;
        internal long NewSize;
        internal string NewHash;
        // 新建快捷方式的卷号和文件 ID。空串表示尚未开始写入，null 兼容旧日志。
        internal string ShortcutIdentity;
    }

    internal sealed class UpgradeRegistryValue
    {
        internal string Name;
        internal bool OldExists;
        internal RegistryValueKind OldKind;
        internal string OldValue;
        internal RegistryValueKind NewKind;
        internal string NewValue;
    }

    internal sealed class UpgradeState
    {
        internal string Root;
        internal string Id;
        internal string Version;
        internal string Status;
        internal bool RegistryKeyExisted;
        internal string JournalHash;
        internal InstallerEnvironment Environment;
        internal readonly List<UpgradeFile> Files = new List<UpgradeFile>();
        internal readonly List<UpgradeRegistryValue> Registry = new List<UpgradeRegistryValue>();
    }

    internal static class InstallerTransaction
    {
        private const string ControlDirectory = ".easy_tunnel_upgrade";
        private const int SelfCheckOutputLimit = 8192;
        private static readonly string[] RegistrationNames = {
            "DisplayName", "DisplayVersion", "Publisher", "DisplayIcon",
            "InstallLocation", "UninstallString", "NoModify", "NoRepair", "EstimatedSize"
        };

        private sealed class HeldMutex : IDisposable
        {
            private readonly Mutex mutex;
            internal HeldMutex(string name)
            {
                mutex = new Mutex(false, name);
                bool held;
                try { held = mutex.WaitOne(TimeSpan.FromMinutes(2)); }
                catch (AbandonedMutexException) { held = true; }
                if (!held)
                {
                    mutex.Dispose();
                    throw new IOException("另一个安装维护进程正在处理该目录，请稍后重试。");
                }
            }
            public void Dispose()
            {
                mutex.ReleaseMutex();
                mutex.Dispose();
            }
        }

        internal static string NormalizeRoot(string directory)
        {
            if (string.IsNullOrWhiteSpace(directory) || !Path.IsPathRooted(directory))
                throw new InvalidDataException("安装目录必须是绝对路径。");
            string root = Path.GetFullPath(directory).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            if (string.Equals(root, Path.GetPathRoot(root).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar), StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("安装目录不能是磁盘或共享根目录。");
            VerifyParents(root);
            return root;
        }

        internal static string MutexName(string root)
        {
            return @"Local\EasyTunnelInstall_" + HashBytes(Encoding.UTF8.GetBytes(NormalizeRoot(root).ToLowerInvariant()));
        }

        private static void VerifyParents(string path)
        {
            string current = path;
            while (!string.IsNullOrEmpty(current))
            {
                if ((File.Exists(current) || Directory.Exists(current)) &&
                    (File.GetAttributes(current) & FileAttributes.ReparsePoint) != 0)
                    throw new InvalidDataException("安装路径经过重解析点，无法确认文件归属。");
                string parent = Path.GetDirectoryName(current);
                if (parent == current) break;
                current = parent;
            }
        }

        private static string NormalizeRelative(string name)
        {
            if (string.IsNullOrWhiteSpace(name) || Path.IsPathRooted(name))
                throw new InvalidDataException("安装清单包含无效的相对路径。");
            string normalized = name.Replace('/', '\\');
            foreach (string part in normalized.Split('\\'))
            {
                if (part.Length == 0 || part == "." || part == ".." ||
                    part.TrimEnd(' ', '.') != part || part.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0)
                    throw new InvalidDataException("安装清单包含不安全的文件路径。");
            }
            return normalized;
        }

        private static bool ProtectedFile(string name)
        {
            string file = Path.GetFileName(name);
            return file.Equals("config.json", StringComparison.OrdinalIgnoreCase) ||
                file.Equals("usage_history.json", StringComparison.OrdinalIgnoreCase) ||
                file.Equals("config.json.present", StringComparison.OrdinalIgnoreCase) ||
                file.Equals("usage_history.json.present", StringComparison.OrdinalIgnoreCase) ||
                file.Equals("device.json", StringComparison.OrdinalIgnoreCase) ||
                file.Equals("state.xml", StringComparison.OrdinalIgnoreCase) ||
                file.EndsWith(".bak", StringComparison.OrdinalIgnoreCase) ||
                file.EndsWith(".token", StringComparison.OrdinalIgnoreCase) ||
                file.EndsWith(".local.json", StringComparison.OrdinalIgnoreCase) ||
                file.EndsWith(".conf", StringComparison.OrdinalIgnoreCase) ||
                name.StartsWith(ControlDirectory + "\\", StringComparison.OrdinalIgnoreCase) ||
                name.StartsWith("data\\data-migration\\", StringComparison.OrdinalIgnoreCase);
        }

        private static bool ProgramFile(string name)
        {
            return name.Equals("easy_tunnel.exe", StringComparison.OrdinalIgnoreCase) ||
                (name.IndexOf('\\') < 0 && name.EndsWith(".dll", StringComparison.OrdinalIgnoreCase)) ||
                name.Equals("data\\app.so", StringComparison.OrdinalIgnoreCase) ||
                name.Equals("data\\icudtl.dat", StringComparison.OrdinalIgnoreCase) ||
                name.StartsWith("data\\flutter_assets\\", StringComparison.OrdinalIgnoreCase);
        }

        private static bool ManagedFile(string name)
        {
            return !ProtectedFile(name) && (ProgramFile(name) ||
                name.Equals("Uninstall.ps1", StringComparison.OrdinalIgnoreCase) ||
                name.Equals("Uninstall.cmd", StringComparison.OrdinalIgnoreCase) ||
                name.Equals("Uninstall.exe", StringComparison.OrdinalIgnoreCase) ||
                name.Equals("install_manifest.txt", StringComparison.OrdinalIgnoreCase) ||
                name.Equals("install_integrity.txt", StringComparison.OrdinalIgnoreCase));
        }

        private static async Task<string> ReadSelfCheckOutput(StreamReader reader)
        {
            char[] buffer = new char[1024];
            StringBuilder output = new StringBuilder();
            bool exceededLimit = false;
            int count;
            while ((count = await reader.ReadAsync(buffer, 0, buffer.Length).ConfigureAwait(false)) > 0)
            {
                int retained = Math.Min(count, SelfCheckOutputLimit - output.Length);
                output.Append(buffer, 0, retained);
                exceededLimit |= count > retained;
            }
            if (exceededLimit) throw new InvalidDataException("程序自检输出超过允许长度。");
            return output.ToString();
        }

        private static int RemainingSelfCheckTime(Stopwatch timer, int timeoutMilliseconds)
        {
            return (int)Math.Max(0, timeoutMilliseconds - timer.ElapsedMilliseconds);
        }

        internal static void ValidateApplicationStartup(
            string directory, string expectedVersion, string expectedBuildNumber,
            IEnumerable<string> programFiles, int timeoutMilliseconds = 30000)
        {
            if (string.IsNullOrWhiteSpace(expectedVersion) ||
                !Regex.IsMatch(expectedBuildNumber ?? "", @"^(?:0|[1-9][0-9]*)$") ||
                programFiles == null || timeoutMilliseconds <= 0 || timeoutMilliseconds > 30000)
                throw new ArgumentException("程序自检参数无效。");
            string root = NormalizeRoot(directory);
            string temporaryRoot = Path.GetFullPath(Path.GetTempPath()).TrimEnd(
                Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            string runtimeRoot = Path.GetFullPath(Path.Combine(temporaryRoot,
                "EasyTunnel-self-check-" + Guid.NewGuid().ToString("N")));
            if (!runtimeRoot.StartsWith(temporaryRoot + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase) ||
                !Regex.IsMatch(Path.GetFileName(runtimeRoot), @"^EasyTunnel-self-check-[0-9a-f]{32}$"))
                throw new InvalidDataException("无法确认程序自检的临时目录。");
            try
            {
                VerifyParents(runtimeRoot);
                Directory.CreateDirectory(runtimeRoot);
                HashSet<string> names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                foreach (string entry in programFiles)
                {
                    string name = NormalizeRelative(entry);
                    if (!ProgramFile(name) || ProtectedFile(name) || !names.Add(name))
                        throw new InvalidDataException("程序自检清单包含未知或重复文件。");
                    string source = Path.Combine(root, name);
                    string target = Path.Combine(runtimeRoot, name);
                    VerifyParents(source);
                    Directory.CreateDirectory(Path.GetDirectoryName(target));
                    File.Copy(source, target, false);
                }
                foreach (string required in new string[] {
                    "easy_tunnel.exe", "flutter_windows.dll", "data\\app.so", "data\\icudtl.dat"
                })
                    if (!names.Contains(required)) throw new InvalidDataException("程序自检清单缺少运行文件。");
                string roaming = Path.Combine(runtimeRoot, "profile", "roaming");
                string local = Path.Combine(runtimeRoot, "profile", "local");
                Directory.CreateDirectory(roaming);
                Directory.CreateDirectory(local);
                ProcessStartInfo start = new ProcessStartInfo(Path.Combine(runtimeRoot, "easy_tunnel.exe"));
                start.Arguments = "--installer-self-check";
                start.WorkingDirectory = runtimeRoot;
                start.UseShellExecute = false;
                start.CreateNoWindow = true;
                start.WindowStyle = ProcessWindowStyle.Hidden;
                start.RedirectStandardOutput = true;
                start.RedirectStandardError = true;
                start.StandardOutputEncoding = new UTF8Encoding(false, true);
                start.StandardErrorEncoding = new UTF8Encoding(false, true);
                start.EnvironmentVariables["APPDATA"] = roaming;
                start.EnvironmentVariables["LOCALAPPDATA"] = local;
                Stopwatch timer = Stopwatch.StartNew();
                using (Process process = Process.Start(start))
                {
                    if (process == null) throw new InvalidOperationException("无法启动程序自检。");
                    Task<string> output = ReadSelfCheckOutput(process.StandardOutput);
                    Task<string> error = ReadSelfCheckOutput(process.StandardError);
                    try
                    {
                        while (!process.HasExited && !output.IsFaulted && !error.IsFaulted &&
                            RemainingSelfCheckTime(timer, timeoutMilliseconds) > 0)
                            process.WaitForExit(Math.Min(100, RemainingSelfCheckTime(timer, timeoutMilliseconds)));
                        if (output.IsFaulted || error.IsFaulted)
                            throw new InvalidDataException("无法读取程序自检输出。", output.Exception ?? error.Exception);
                        if (!process.HasExited || RemainingSelfCheckTime(timer, timeoutMilliseconds) == 0)
                            throw new InvalidOperationException("程序启动自检超时。");
                        if (!Task.WaitAll(new Task[] { output, error }, RemainingSelfCheckTime(timer, timeoutMilliseconds)))
                            throw new InvalidOperationException("程序启动自检输出读取超时。");
                        if (process.ExitCode != 0) throw new InvalidOperationException("程序启动自检失败。");
                        Dictionary<string, object> identity;
                        try
                        {
                            JavaScriptSerializer serializer = new JavaScriptSerializer {
                                MaxJsonLength = SelfCheckOutputLimit, RecursionLimit = 4
                            };
                            identity = serializer.DeserializeObject(output.Result) as Dictionary<string, object>;
                        }
                        catch (ArgumentException)
                        {
                            throw new InvalidDataException("程序自检未返回有效的版本信息。");
                        }
                        object version;
                        object buildNumber;
                        if (identity == null || identity.Count != 2 ||
                            !identity.TryGetValue("version", out version) || !(version is string) ||
                            !identity.TryGetValue("buildNumber", out buildNumber) || !(buildNumber is string))
                            throw new InvalidDataException("程序自检未返回完整的版本信息。");
                        if (!string.Equals((string)version, expectedVersion, StringComparison.Ordinal))
                            throw new InvalidDataException("程序自检版本与安装包版本不一致。");
                        if (!string.Equals((string)buildNumber, expectedBuildNumber, StringComparison.Ordinal))
                            throw new InvalidDataException("程序自检构建号与安装包构建号不一致。");
                    }
                    catch (AggregateException)
                    {
                        throw new InvalidDataException("无法读取程序自检输出。");
                    }
                    finally
                    {
                        if (!process.HasExited)
                        {
                            process.Kill();
                            process.WaitForExit(RemainingSelfCheckTime(timer, timeoutMilliseconds));
                        }
                        process.StandardOutput.Dispose();
                        process.StandardError.Dispose();
                    }
                }
            }
            finally
            {
                try
                {
                    VerifyParents(runtimeRoot);
                    if (Directory.Exists(runtimeRoot)) Directory.Delete(runtimeRoot, true);
                }
                catch (IOException) { }
                catch (UnauthorizedAccessException) { }
            }
        }

        private static string ResolveFile(string root, UpgradeFile file, InstallerEnvironment environment)
        {
            string target;
            if (file.Scope == "install")
            {
                string name = NormalizeRelative(file.Name);
                if (!ManagedFile(name)) throw new InvalidDataException("升级记录包含未知的受管文件。");
                target = Path.GetFullPath(Path.Combine(root, name));
                if (!target.StartsWith(root + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("升级记录超出安装目录。");
            }
            else if (file.Scope == "desktop")
            {
                if (file.Name != "Easy Tunnel.lnk") throw new InvalidDataException("升级记录包含未知快捷方式。");
                target = Path.Combine(environment.DesktopDirectory, file.Name);
            }
            else if (file.Scope == "startmenu")
            {
                if (file.Name != "Easy Tunnel.lnk") throw new InvalidDataException("升级记录包含未知快捷方式。");
                target = Path.Combine(environment.StartMenuDirectory, file.Name);
            }
            else throw new InvalidDataException("升级记录包含未知文件范围。");
            VerifyParents(target);
            if (Directory.Exists(target)) throw new IOException("受管文件路径被目录占用，无法继续安装。");
            return target;
        }

        private static string HashBytes(byte[] bytes)
        {
            using (SHA256 algorithm = SHA256.Create())
                return BitConverter.ToString(algorithm.ComputeHash(bytes)).Replace("-", "").ToLowerInvariant();
        }

        private static string EnvironmentId(InstallerEnvironment environment)
        {
            return HashBytes(Encoding.UTF8.GetBytes(environment.RegistryPath.ToLowerInvariant() + "\n" +
                environment.DesktopDirectory.ToLowerInvariant() + "\n" + environment.StartMenuDirectory.ToLowerInvariant()));
        }

        private static string RegistrationMutex(InstallerEnvironment environment)
        {
            return @"Local\EasyTunnelInstallRegistration_" + HashBytes(Encoding.UTF8.GetBytes(environment.RegistryPath.ToLowerInvariant()));
        }

        private static string HashFile(string path)
        {
            using (FileStream stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read))
            using (SHA256 algorithm = SHA256.Create())
                return BitConverter.ToString(algorithm.ComputeHash(stream)).Replace("-", "").ToLowerInvariant();
        }

        private static void WriteBytes(string path, byte[] bytes)
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path));
            using (FileStream stream = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.None))
            {
                stream.Write(bytes, 0, bytes.Length);
                stream.Flush(true);
            }
        }

        private static string SnapshotDirectory(UpgradeState state)
        {
            string directory = Path.Combine(state.Root, ControlDirectory, state.Id);
            VerifyParents(directory);
            return directory;
        }

        private static string SnapshotPath(UpgradeState state, int index, bool original)
        {
            return Path.Combine(SnapshotDirectory(state), index.ToString(CultureInfo.InvariantCulture) + (original ? ".old" : ".new"));
        }

        [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
        private struct FileInformation
        {
            internal uint Attributes;
            internal System.Runtime.InteropServices.ComTypes.FILETIME Created, Accessed, Written;
            internal uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        }

        [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetFileInformationByHandle(
            Microsoft.Win32.SafeHandles.SafeFileHandle handle, out FileInformation information);

        private static string ShortcutIdentity(string path)
        {
            FileInformation info;
            using (FileStream input = File.OpenRead(path))
                if (!GetFileInformationByHandle(input.SafeFileHandle, out info) ||
                    (info.IndexHigh == 0 && info.IndexLow == 0))
                    throw new IOException("无法确认快捷方式的文件身份，已停止升级。");
            return string.Format(CultureInfo.InvariantCulture, "{0:X8}{1:X8}{2:X8}",
                info.Volume, info.IndexHigh, info.IndexLow);
        }

        private static void ReplaceFile(string target, string source, string id, Action<string> beforeCreate = null)
        {
            Directory.CreateDirectory(Path.GetDirectoryName(target));
            string temporary = target + "." + id + ".tmp";
            try
            {
                using (FileStream input = File.OpenRead(source))
                using (FileStream output = new FileStream(temporary, FileMode.Create, FileAccess.Write, FileShare.None))
                {
                    input.CopyTo(output);
                    output.Flush(true);
                }
                if (beforeCreate != null)
                {
                    // 在同一目录中原子改名，禁止覆盖准备后并发出现的快捷方式。
                    beforeCreate(temporary);
                    File.Move(temporary, target);
                }
                else if (File.Exists(target)) File.Replace(temporary, target, null, true);
                else File.Move(temporary, target);
            }
            finally { if (File.Exists(temporary)) File.Delete(temporary); }
        }

        private static void SaveState(UpgradeState state, string target)
        {
            if (File.Exists(target) && (state.JournalHash == null || HashFile(target) != state.JournalHash))
                throw new InvalidDataException("升级记录在执行期间被修改，已保留恢复材料。");
            Directory.CreateDirectory(Path.GetDirectoryName(target));
            string temporary = target + "." + state.Id + ".tmp";
            XmlWriterSettings settings = new XmlWriterSettings { Encoding = new UTF8Encoding(false), Indent = true };
            using (FileStream stream = new FileStream(temporary, FileMode.Create, FileAccess.Write, FileShare.None))
            {
                using (XmlWriter writer = XmlWriter.Create(stream, settings))
                {
                    writer.WriteStartElement("upgrade");
                    writer.WriteAttributeString("schema", "1");
                    writer.WriteAttributeString("id", state.Id);
                    writer.WriteAttributeString("root", state.Root);
                    writer.WriteAttributeString("version", state.Version);
                    writer.WriteAttributeString("status", state.Status);
                    writer.WriteAttributeString("registryKeyExisted", XmlConvert.ToString(state.RegistryKeyExisted));
                    writer.WriteAttributeString("environment", EnvironmentId(state.Environment));
                    foreach (UpgradeFile file in state.Files)
                    {
                        writer.WriteStartElement("file");
                        writer.WriteAttributeString("name", file.Name);
                        writer.WriteAttributeString("scope", file.Scope);
                        writer.WriteAttributeString("oldExists", XmlConvert.ToString(file.OldExists));
                        writer.WriteAttributeString("oldSize", XmlConvert.ToString(file.OldSize));
                        writer.WriteAttributeString("oldTicks", XmlConvert.ToString(file.OldTicks));
                        writer.WriteAttributeString("oldHash", file.OldHash ?? "");
                        writer.WriteAttributeString("newExists", XmlConvert.ToString(file.NewExists));
                        writer.WriteAttributeString("newSize", XmlConvert.ToString(file.NewSize));
                        writer.WriteAttributeString("newHash", file.NewHash ?? "");
                        if (file.ShortcutIdentity != null)
                            writer.WriteAttributeString("shortcutIdentity", file.ShortcutIdentity);
                        writer.WriteEndElement();
                    }
                    foreach (UpgradeRegistryValue value in state.Registry)
                    {
                        writer.WriteStartElement("registry");
                        writer.WriteAttributeString("name", value.Name);
                        writer.WriteAttributeString("oldExists", XmlConvert.ToString(value.OldExists));
                        writer.WriteAttributeString("oldKind", ((int)value.OldKind).ToString(CultureInfo.InvariantCulture));
                        writer.WriteAttributeString("newKind", ((int)value.NewKind).ToString(CultureInfo.InvariantCulture));
                        writer.WriteElementString("oldValue", value.OldValue ?? "");
                        writer.WriteElementString("newValue", value.NewValue ?? "");
                        writer.WriteEndElement();
                    }
                    writer.WriteEndElement();
                }
                stream.Flush(true);
            }
            string digest = HashFile(temporary);
            if (File.Exists(target)) File.Replace(temporary, target, null, true);
            else File.Move(temporary, target);
            state.JournalHash = digest;
        }

        private static UpgradeState ReadState(string path, string root, InstallerEnvironment environment)
        {
            try
            {
                XmlReaderSettings settings = new XmlReaderSettings { DtdProcessing = DtdProcessing.Prohibit, XmlResolver = null };
                XmlDocument document = new XmlDocument { XmlResolver = null };
                byte[] bytes = File.ReadAllBytes(path);
                using (MemoryStream input = new MemoryStream(bytes))
                using (XmlReader reader = XmlReader.Create(input, settings)) document.Load(reader);
                XmlElement element = document.DocumentElement;
                if (element == null || element.Name != "upgrade" || element.GetAttribute("schema") != "1")
                    throw new InvalidDataException("升级恢复记录版本不受支持。");
                Guid parsed;
                string id = element.GetAttribute("id");
                if (!Guid.TryParseExact(id, "N", out parsed) ||
                    !string.Equals(element.GetAttribute("root"), root, StringComparison.OrdinalIgnoreCase) ||
                    element.GetAttribute("environment") != EnvironmentId(environment))
                    throw new InvalidDataException("升级恢复记录的安装归属不一致。");
                UpgradeState state = new UpgradeState {
                    Root = root, Id = id, Version = element.GetAttribute("version"), Status = element.GetAttribute("status"),
                    RegistryKeyExisted = XmlConvert.ToBoolean(element.GetAttribute("registryKeyExisted")),
                    JournalHash = HashBytes(bytes), Environment = environment
                };
                if (state.Status != "prepared" && state.Status != "committed" && state.Status != "rolledback")
                    throw new InvalidDataException("升级恢复记录阶段无效。");
                if (!Regex.IsMatch(state.Version ?? "", @"^[0-9]+\.[0-9]+\.[0-9]+(?:-(?:rc|beta)\.(?:0|[1-9][0-9]*))?$"))
                    throw new InvalidDataException("升级恢复记录版本无效。");
                HashSet<string> files = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                HashSet<string> values = new HashSet<string>(StringComparer.Ordinal);
                foreach (XmlNode child in element.ChildNodes)
                {
                    XmlElement item = child as XmlElement;
                    if (item == null) continue;
                    if (item.Name == "file")
                    {
                        UpgradeFile file = new UpgradeFile {
                            Name = item.GetAttribute("name"), Scope = item.GetAttribute("scope"),
                            OldExists = XmlConvert.ToBoolean(item.GetAttribute("oldExists")),
                            OldSize = XmlConvert.ToInt64(item.GetAttribute("oldSize")),
                            OldTicks = XmlConvert.ToInt64(item.GetAttribute("oldTicks")),
                            OldHash = item.GetAttribute("oldHash"),
                            NewExists = XmlConvert.ToBoolean(item.GetAttribute("newExists")),
                            NewSize = XmlConvert.ToInt64(item.GetAttribute("newSize")),
                            NewHash = item.GetAttribute("newHash"),
                            ShortcutIdentity = item.HasAttribute("shortcutIdentity") ? item.GetAttribute("shortcutIdentity") : null
                        };
                        if (file.ShortcutIdentity != null &&
                            (!IsShortcutFile(file) || file.OldExists || !file.NewExists ||
                             (file.ShortcutIdentity.Length == 0 ? state.Status == "committed" :
                              !Regex.IsMatch(file.ShortcutIdentity, @"\A[0-9A-F]{24}\z"))))
                            throw new InvalidDataException("快捷方式恢复记录无效。");
                        string target = ResolveFile(root, file, environment);
                        if (!files.Add(target) || file.OldSize < 0 || file.NewSize < 0 ||
                            (file.OldExists && (!Digest(file.OldHash) || file.OldTicks < 0 || file.OldTicks > DateTime.MaxValue.Ticks)) ||
                            (file.NewExists && !Digest(file.NewHash)) ||
                            (!file.OldExists && (file.OldSize != 0 || file.OldTicks != 0 || file.OldHash.Length != 0)) ||
                            (!file.NewExists && (file.NewSize != 0 || file.NewHash.Length != 0)) ||
                            (!file.OldExists && !file.NewExists))
                            throw new InvalidDataException("升级恢复记录的文件元数据无效。");
                        state.Files.Add(file);
                    }
                    else if (item.Name == "registry")
                    {
                        string name = item.GetAttribute("name");
                        if (Array.IndexOf(RegistrationNames, name) < 0 || !values.Add(name))
                            throw new InvalidDataException("升级恢复记录包含未知维护项。");
                        UpgradeRegistryValue value = new UpgradeRegistryValue {
                            Name = name,
                            OldExists = XmlConvert.ToBoolean(item.GetAttribute("oldExists")),
                            OldKind = (RegistryValueKind)int.Parse(item.GetAttribute("oldKind"), CultureInfo.InvariantCulture),
                            NewKind = (RegistryValueKind)int.Parse(item.GetAttribute("newKind"), CultureInfo.InvariantCulture),
                            OldValue = item["oldValue"].InnerText,
                            NewValue = item["newValue"].InnerText
                        };
                        DecodeRegistry(value.NewValue, value.NewKind);
                        if (value.OldExists) DecodeRegistry(value.OldValue, value.OldKind);
                        state.Registry.Add(value);
                    }
                    else throw new InvalidDataException("升级恢复记录包含未知内容。");
                }
                if (state.Files.Count == 0) throw new InvalidDataException("升级恢复记录缺少受管文件。");
                if (state.Registry.Count != 0 && state.Registry.Count != RegistrationNames.Length)
                    throw new InvalidDataException("升级恢复记录缺少维护项。");
                foreach (string required in new string[] { "easy_tunnel.exe", "flutter_windows.dll", "data\\app.so", "data\\icudtl.dat", "install_manifest.txt", "install_integrity.txt", "Uninstall.ps1", "Uninstall.cmd" })
                {
                    bool present = false;
                    foreach (UpgradeFile file in state.Files)
                        if (file.Scope == "install" && file.Name.Equals(required, StringComparison.OrdinalIgnoreCase) && file.NewExists) present = true;
                    if (!present) throw new InvalidDataException("升级恢复记录缺少必需文件。");
                }
                return state;
            }
            catch (Exception error)
            {
                if (error is IOException || error is UnauthorizedAccessException) throw;
                throw new InvalidDataException("无法核实升级恢复记录，请保留恢复材料并重新运行匹配的安装器。");
            }
        }

        private static bool Digest(string value) { return Regex.IsMatch(value ?? "", "^[0-9a-f]{64}$"); }

        private static void CheckSnapshot(UpgradeState state, UpgradeFile file, int index, bool original)
        {
            string snapshot = SnapshotPath(state, index, original);
            VerifyParents(snapshot);
            bool exists = original ? file.OldExists : file.NewExists;
            long size = original ? file.OldSize : file.NewSize;
            string digest = original ? file.OldHash : file.NewHash;
            if (!exists)
            {
                if (File.Exists(snapshot)) throw new InvalidDataException("升级恢复记录与原件存在标记冲突。");
                return;
            }
            if (!File.Exists(snapshot) || new FileInfo(snapshot).Length != size || HashFile(snapshot) != digest)
                throw new InvalidDataException("升级恢复原件或暂存文件校验失败，已保留全部恢复材料。");
        }

        private static string CurrentHash(UpgradeState state, UpgradeFile file)
        {
            string target = ResolveFile(state.Root, file, state.Environment);
            return File.Exists(target) ? HashFile(target) : null;
        }

        private static void CheckRecoveryMaterials(UpgradeState state, bool allowMissing, bool allowFinished)
        {
            string directory = SnapshotDirectory(state);
            HashSet<string> expected = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            for (int index = 0; index < state.Files.Count; index++)
            {
                foreach (bool original in new bool[] { true, false })
                {
                    string path = SnapshotPath(state, index, original);
                    expected.Add(path);
                    if (!allowMissing || File.Exists(path)) CheckSnapshot(state, state.Files[index], index, original);
                }
            }
            if (allowFinished)
            {
                string finished = Path.Combine(directory, "finished.xml");
                expected.Add(finished);
                if (!File.Exists(finished) || HashFile(finished) != state.JournalHash)
                    throw new InvalidDataException("升级收尾记录在执行期间被修改，已保留恢复材料。");
            }
            if (!Directory.Exists(directory)) return;
            foreach (string entry in Directory.GetFileSystemEntries(directory))
            {
                VerifyParents(entry);
                if (!expected.Contains(entry) || Directory.Exists(entry) || !File.Exists(entry))
                    throw new InvalidDataException("升级恢复目录包含无法确认归属的材料。");
            }
        }

        private static void CheckManifestMembership(UpgradeState state)
        {
            HashSet<string> expected = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            int manifestIndex = -1;
            foreach (UpgradeFile file in state.Files)
            {
                if (file.Scope == "install" && file.NewExists && ProgramFile(file.Name)) expected.Add(file.Name);
                if (file.Scope == "install" && file.Name.Equals("install_manifest.txt", StringComparison.OrdinalIgnoreCase)) manifestIndex = state.Files.IndexOf(file);
            }
            HashSet<string> declared = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (string line in File.ReadAllLines(SnapshotPath(state, manifestIndex, false)))
            {
                if (line.Length == 0) continue;
                string name = NormalizeRelative(line);
                if (!ProgramFile(name) || ProtectedFile(name) || !declared.Add(name)) throw new InvalidDataException("升级恢复清单无效。");
            }
            if (!declared.SetEquals(expected)) throw new InvalidDataException("升级恢复记录与受管文件清单不一致。");
            HashSet<string> old = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            if (state.Files[manifestIndex].OldExists)
                foreach (string line in File.ReadAllLines(SnapshotPath(state, manifestIndex, true)))
                {
                    if (line.Length == 0) continue;
                    string name = NormalizeRelative(line);
                    if (ProtectedFile(name)) continue;
                    if (!ProgramFile(name) || !old.Add(name)) throw new InvalidDataException("旧升级恢复清单无效。");
                }
            foreach (UpgradeFile file in state.Files)
                if (!file.NewExists && (file.Scope != "install" || !old.Contains(file.Name))) throw new InvalidDataException("升级记录删除范围不属于旧安装清单。");
        }

        private static bool IsShortcutFile(UpgradeFile file)
        {
            return string.Equals(file.Scope, "desktop", StringComparison.OrdinalIgnoreCase) ||
                   string.Equals(file.Scope, "startmenu", StringComparison.OrdinalIgnoreCase);
        }

        private static bool ShortcutMatchesApp(string path, string root)
        {
            try
            {
                ShellLinkFiles.Info info = ShellLinkFiles.Read(path);
                if (info == null) return false;
                string application = Path.Combine(root, "easy_tunnel.exe");
                // 兼容旧版通过 WScript.Shell 写入、在 ANSI 非中文系统上被转成问号的描述。
                bool descriptionOk = string.Equals(info.Description, "Easy Tunnel - 内网穿透管家", StringComparison.Ordinal) ||
                                     string.Equals(info.Description, "Easy Tunnel - ??????", StringComparison.Ordinal);
                return descriptionOk &&
                       string.Equals(info.Target.Trim(), application, StringComparison.OrdinalIgnoreCase) &&
                       string.Equals(info.WorkingDirectory.Trim(), root, StringComparison.OrdinalIgnoreCase) &&
                       info.Arguments.Length == 0 &&
                       info.ShowCmd == 1 &&
                       info.Hotkey == 0 &&
                       info.IconIndex == 0 &&
                       string.Equals(info.IconPath, application, StringComparison.OrdinalIgnoreCase);
            }
            catch
            {
                return false;
            }
        }

        private static void CheckCurrent(UpgradeState state, UpgradeFile file, bool recovering = false)
        {
            string target = ResolveFile(state.Root, file, state.Environment);
            if (recovering && file.ShortcutIdentity == "") return;
            if (file.ShortcutIdentity != null && File.Exists(target) &&
                (!recovering || ShortcutIdentity(target) != file.ShortcutIdentity))
                throw new InvalidDataException("快捷方式已被其他文件替换，已保留恢复材料。");
            string digest = File.Exists(target) ? HashFile(target) : null;
            if ((digest == null && (!file.OldExists || !file.NewExists)) ||
                (file.OldExists && digest == file.OldHash) ||
                (file.NewExists && digest == file.NewHash)) return;
            // Windows Shell 可能在升级窗口内重写 .lnk 的时间戳/追踪块，
            // 快捷方式按语义字段校验，避免仅因二进制头变化误判为外部修改。
            // 首次创建的快捷方式也可能被 Shell 重写。仅在回滚时允许这种情况，
            // 提交前仍拒绝覆盖准备之后意外出现的文件。
            if (IsShortcutFile(file) && file.NewExists &&
                (file.OldExists || (recovering && !string.IsNullOrEmpty(file.ShortcutIdentity))) &&
                ShortcutMatchesApp(target, state.Root)) return;
            throw new InvalidDataException("受管文件在升级期间被其他操作修改，已保留恢复材料。");
        }

        private static string EncodeRegistry(object value, RegistryValueKind kind)
        {
            if (kind == RegistryValueKind.Binary) return Convert.ToBase64String((byte[])value);
            if (kind == RegistryValueKind.MultiString)
                return Convert.ToBase64String(Encoding.UTF8.GetBytes(string.Join("\0", (string[])value)));
            return Convert.ToBase64String(Encoding.UTF8.GetBytes(Convert.ToString(value, CultureInfo.InvariantCulture)));
        }

        private static object DecodeRegistry(string value, RegistryValueKind kind)
        {
            if (kind == RegistryValueKind.Binary) return Convert.FromBase64String(value);
            string text = Encoding.UTF8.GetString(Convert.FromBase64String(value));
            if (kind == RegistryValueKind.MultiString) return text.Split('\0');
            if (kind == RegistryValueKind.DWord) return int.Parse(text, CultureInfo.InvariantCulture);
            if (kind == RegistryValueKind.QWord) return long.Parse(text, CultureInfo.InvariantCulture);
            if (kind == RegistryValueKind.String || kind == RegistryValueKind.ExpandString) return text;
            throw new InvalidDataException("升级维护项类型无效。");
        }

        private static void CheckRegistry(UpgradeState state)
        {
            using (RegistryKey key = Registry.CurrentUser.OpenSubKey(state.Environment.RegistryPath))
            {
                foreach (UpgradeRegistryValue value in state.Registry)
                {
                    object current = key == null ? null : key.GetValue(value.Name, null, RegistryValueOptions.DoNotExpandEnvironmentNames);
                    if (current == null && !value.OldExists) continue;
                    if (current == null) throw new InvalidDataException("安装维护项在升级期间被删除，已保留恢复材料。");
                    RegistryValueKind kind = key.GetValueKind(value.Name);
                    string encoded = EncodeRegistry(current, kind);
                    if ((value.OldExists && kind == value.OldKind && encoded == value.OldValue) ||
                        (kind == value.NewKind && encoded == value.NewValue)) continue;
                    throw new InvalidDataException("安装维护项在升级期间被其他操作修改，已保留恢复材料。");
                }
            }
        }

        private static void CheckFinishedState(UpgradeState state, bool original)
        {
            foreach (UpgradeFile file in state.Files)
            {
                if (original && file.ShortcutIdentity == "") continue;
                string current = CurrentHash(state, file);
                bool exists = original ? file.OldExists : file.NewExists;
                string digest = original ? file.OldHash : file.NewHash;
                if ((exists && current != digest) || (!exists && current != null))
                {
                    if (IsShortcutFile(file) && exists &&
                        ShortcutMatchesApp(ResolveFile(state.Root, file, state.Environment), state.Root)) continue;
                    throw new InvalidDataException("升级完成记录与当前程序不一致，已保留恢复材料。");
                }
            }
            using (RegistryKey key = Registry.CurrentUser.OpenSubKey(state.Environment.RegistryPath))
                foreach (UpgradeRegistryValue value in state.Registry)
                {
                    object current = key == null ? null : key.GetValue(value.Name, null, RegistryValueOptions.DoNotExpandEnvironmentNames);
                    if (original && !value.OldExists && current == null) continue;
                    RegistryValueKind kind = original ? value.OldKind : value.NewKind;
                    string expected = original ? value.OldValue : value.NewValue;
                    if (current == null || key.GetValueKind(value.Name) != kind || EncodeRegistry(current, kind) != expected)
                        throw new InvalidDataException("升级完成记录与当前维护项不一致，已保留恢复材料。");
                }
        }

        private static void CheckJournal(UpgradeState state)
        {
            string path = Path.Combine(state.Root, ControlDirectory, "state.xml");
            if (!File.Exists(path) || HashFile(path) != state.JournalHash)
                throw new InvalidDataException("升级记录在执行期间被修改，已保留恢复材料。");
        }

        private static void ApplyRegistry(UpgradeState state, bool original)
        {
            if (state.Registry.Count == 0) return;
            using (RegistryKey key = Registry.CurrentUser.CreateSubKey(state.Environment.RegistryPath))
            {
                foreach (UpgradeRegistryValue value in state.Registry)
                {
                    if (original && !value.OldExists) key.DeleteValue(value.Name, false);
                    else key.SetValue(value.Name,
                        DecodeRegistry(original ? value.OldValue : value.NewValue, original ? value.OldKind : value.NewKind),
                        original ? value.OldKind : value.NewKind);
                }
            }
            if (original && !state.RegistryKeyExisted)
            {
                using (RegistryKey key = Registry.CurrentUser.OpenSubKey(state.Environment.RegistryPath))
                {
                    if (key != null && (key.ValueCount != 0 || key.SubKeyCount != 0)) return;
                }
                Registry.CurrentUser.DeleteSubKey(state.Environment.RegistryPath, false);
            }
        }

        private static void Cleanup(UpgradeState state)
        {
            string directory = SnapshotDirectory(state);
            string finished = Path.Combine(directory, "finished.xml");
            if (File.Exists(finished))
            {
                CheckFinishedState(state, state.Status == "rolledback");
                CheckRecoveryMaterials(state, true, true);
            }
            for (int index = 0; index < state.Files.Count; index++)
            {
                foreach (bool original in new bool[] { true, false })
                {
                    string path = SnapshotPath(state, index, original);
                        VerifyParents(path);
                    if (File.Exists(path)) File.Delete(path);
                }
                string temporary = ResolveFile(state.Root, state.Files[index], state.Environment) + "." + state.Id + ".tmp";
                if (File.Exists(temporary)) File.Delete(temporary);
            }
            if (File.Exists(finished))
            {
                CheckFinishedState(state, state.Status == "rolledback");
                CheckRecoveryMaterials(state, true, true);
                File.Delete(finished);
            }
            if (Directory.Exists(directory) && Directory.GetFileSystemEntries(directory).Length == 0) Directory.Delete(directory);
            string control = Path.Combine(state.Root, ControlDirectory);
            if (Directory.Exists(control) && Directory.GetFileSystemEntries(control).Length == 0) Directory.Delete(control);
        }

        private static void NotifyShellIconsForFiles(UpgradeState state)
        {
            if (state == null || state.Files == null) return;
            try
            {
                List<string> paths = new List<string>();
                foreach (UpgradeFile file in state.Files)
                {
                    string target = ResolveFile(state.Root, file, state.Environment);
                    if (target.EndsWith(".exe", StringComparison.OrdinalIgnoreCase) ||
                        target.EndsWith(".lnk", StringComparison.OrdinalIgnoreCase) ||
                        target.EndsWith(".ico", StringComparison.OrdinalIgnoreCase))
                        paths.Add(target);
                }
                ShellIconNotifier.NotifyPaths(paths);
            }
            catch { }
        }

        private static void RecoverLocked(string root, InstallerEnvironment environment)
        {
            string control = Path.Combine(root, ControlDirectory);
            string journal = Path.Combine(control, "state.xml");
            if (File.Exists(journal))
            {
                UpgradeState state = ReadState(journal, root, environment);
                bool rolledBackNow = false;
                if (state.Status == "prepared")
                {
                    CheckRecoveryMaterials(state, false, false);
                    for (int index = 0; index < state.Files.Count; index++)
                    {
                        UpgradeFile file = state.Files[index];
                        CheckCurrent(state, file, true);
                    }
                    CheckManifestMembership(state);
                    CheckRegistry(state);
                    for (int index = state.Files.Count - 1; index >= 0; index--)
                    {
                        UpgradeFile file = state.Files[index];
                        if (file.ShortcutIdentity == "") continue;
                        if (file.ShortcutIdentity != null) CheckCurrent(state, file, true);
                        string target = ResolveFile(root, file, environment);
                        string current = CurrentHash(state, file);
                        if (file.OldExists)
                        {
                            if (current != file.OldHash) ApplyTargetWithLockRetry(target, 90000, delegate {
                                ReplaceFile(target, SnapshotPath(state, index, true), state.Id);
                            });
                            DateTime modified = new DateTime(file.OldTicks, DateTimeKind.Utc);
                            if (File.GetLastWriteTimeUtc(target) != modified) File.SetLastWriteTimeUtc(target, modified);
                        }
                        else if (File.Exists(target))
                        {
                            ApplyTargetWithLockRetry(target, 90000, delegate {
                                if (File.Exists(target)) File.Delete(target);
                            });
                        }
                    }
                    ApplyRegistry(state, true);
                    state.Status = "rolledback";
                    SaveState(state, journal);
                    rolledBackNow = true;
                }
                CheckFinishedState(state, state.Status == "rolledback");
                CheckRecoveryMaterials(state, true, false);
                CheckJournal(state);
                Directory.CreateDirectory(SnapshotDirectory(state));
                string finished = Path.Combine(SnapshotDirectory(state), "finished.xml");
                if (File.Exists(finished)) throw new InvalidDataException("升级恢复收尾记录冲突。");
                File.Move(journal, finished);
                Cleanup(state);
                if (rolledBackNow) NotifyShellIconsForFiles(state);
            }
            if (!Directory.Exists(control)) return;
            foreach (string directory in Directory.GetDirectories(control))
            {
                Guid id;
                if (!Guid.TryParseExact(Path.GetFileName(directory), "N", out id)) continue;
                string finished = Path.Combine(directory, "finished.xml");
                if (!File.Exists(finished)) continue;
                UpgradeState state = ReadState(finished, root, environment);
                if (state.Id != Path.GetFileName(directory) || state.Status == "prepared")
                    throw new InvalidDataException("升级恢复收尾记录无效。");
                CheckFinishedState(state, state.Status == "rolledback");
                CheckRecoveryMaterials(state, true, true);
                Cleanup(state);
            }
        }

        internal static void Recover(string directory, InstallerEnvironment environment = null)
        {
            string root = NormalizeRoot(directory);
            environment = environment ?? InstallerEnvironment.CurrentUser();
            using (new HeldMutex(MutexName(root)))
            using (new HeldMutex(RegistrationMutex(environment)))
                RecoverLocked(root, environment);
        }

        private static Dictionary<string, UpgradeFile> ReadManifest(Stream stream)
        {
            if (stream == null) throw new InvalidDataException("安装包缺少完整性清单。");
            Dictionary<string, UpgradeFile> files = new Dictionary<string, UpgradeFile>(StringComparer.OrdinalIgnoreCase);
            using (StreamReader reader = new StreamReader(stream, Encoding.UTF8))
            {
                string line;
                while ((line = reader.ReadLine()) != null)
                {
                    if (line.Length == 0) continue;
                    string[] values = line.Split('\t');
                    long size;
                    if (values.Length != 3 || !long.TryParse(values[1], NumberStyles.None, CultureInfo.InvariantCulture, out size) ||
                        size < 0 || !Digest(values[2]))
                        throw new InvalidDataException("安装包完整性清单格式无效。");
                    string name = NormalizeRelative(values[0]);
                    if (!ProgramFile(name) || ProtectedFile(name) || files.ContainsKey(name))
                        throw new InvalidDataException("安装包包含重复、未知或用户数据文件。");
                    files.Add(name, new UpgradeFile { Name = name, Scope = "install", NewExists = true, NewSize = size, NewHash = values[2] });
                }
            }
            foreach (string required in new string[] { "easy_tunnel.exe", "flutter_windows.dll", "data\\app.so", "data\\icudtl.dat" })
                if (!files.ContainsKey(required) || files[required].NewSize <= 0) throw new InvalidDataException("安装包缺少必需程序文件。");
            bool assets = false;
            foreach (string name in files.Keys) if (name.StartsWith("data\\flutter_assets\\", StringComparison.OrdinalIgnoreCase)) assets = true;
            if (!assets) throw new InvalidDataException("安装包缺少 Flutter 资源。");
            return files;
        }

        private static void AddBytes(UpgradeState state, string name, string scope, byte[] bytes)
        {
            UpgradeFile file = new UpgradeFile {
                Name = name, Scope = scope, NewExists = true,
                NewSize = bytes.Length, NewHash = HashBytes(bytes)
            };
            state.Files.Add(file);
            WriteBytes(SnapshotPath(state, state.Files.Count - 1, false), bytes);
        }

        internal static string UninstallWrapper()
        {
            return "@echo off\r\nsetlocal DisableDelayedExpansion\r\n" +
                "\"%SystemRoot%\\System32\\WindowsPowerShell\\v1.0\\powershell.exe\" -NoProfile -ExecutionPolicy Bypass -File \"%~dp0Uninstall.ps1\"\r\n" +
                "exit /b %errorlevel%\r\n";
        }

        internal static void WriteMaintenanceFiles(string root, string script)
        {
            File.WriteAllText(Path.Combine(root, "Uninstall.ps1"), script, new UTF8Encoding(true));
            File.WriteAllText(Path.Combine(root, "Uninstall.cmd"), UninstallWrapper(), Encoding.ASCII);
        }

        private static byte[] Utf8WithPreamble(string text)
        {
            byte[] bytes = Encoding.UTF8.GetBytes(text);
            byte[] preamble = Encoding.UTF8.GetPreamble();
            byte[] result = new byte[preamble.Length + bytes.Length];
            Buffer.BlockCopy(preamble, 0, result, 0, preamble.Length);
            Buffer.BlockCopy(bytes, 0, result, preamble.Length, bytes.Length);
            return result;
        }

        private static void AddShortcut(UpgradeState state, string scope)
        {
            string staged = Path.Combine(SnapshotDirectory(state), scope + ".lnk");
            string application = Path.Combine(state.Root, "easy_tunnel.exe");
            try
            {
                ShellLinkFiles.Write(staged, application, state.Root, "Easy Tunnel - 内网穿透管家", application, 0);
                AddBytes(state, "Easy Tunnel.lnk", scope, File.ReadAllBytes(staged));
            }
            finally
            {
                if (File.Exists(staged)) File.Delete(staged);
            }
        }

        private static bool HasNewManagedFile(UpgradeState state, string name)
        {
            foreach (UpgradeFile file in state.Files)
                if (file.NewExists && file.Name.Equals(name, StringComparison.OrdinalIgnoreCase)) return true;
            return false;
        }

        private static void PrepareRegistry(UpgradeState state)
        {
            string application = Path.Combine(state.Root, "easy_tunnel.exe");
            string uninstallFile = HasNewManagedFile(state, "Uninstall.exe") ? "Uninstall.exe" : "Uninstall.cmd";
            Dictionary<string, object> values = new Dictionary<string, object> {
                { "DisplayName", "Easy Tunnel" }, { "DisplayVersion", state.Version }, { "Publisher", "Easy Tunnel" },
                { "DisplayIcon", application + ",0" }, { "InstallLocation", state.Root },
                { "UninstallString", "\"" + Path.Combine(state.Root, uninstallFile) + "\"" },
                { "NoModify", 1 }, { "NoRepair", 1 }, { "EstimatedSize", 85000 }
            };
            using (RegistryKey key = Registry.CurrentUser.OpenSubKey(state.Environment.RegistryPath))
            {
                state.RegistryKeyExisted = key != null;
                foreach (string name in RegistrationNames)
                {
                    object previous = key == null ? null : key.GetValue(name, null, RegistryValueOptions.DoNotExpandEnvironmentNames);
                    RegistryValueKind oldKind = previous == null ? RegistryValueKind.String : key.GetValueKind(name);
                    RegistryValueKind newKind = values[name] is int ? RegistryValueKind.DWord : RegistryValueKind.String;
                    state.Registry.Add(new UpgradeRegistryValue {
                        Name = name, OldExists = previous != null, OldKind = oldKind,
                        OldValue = previous == null ? "" : EncodeRegistry(previous, oldKind),
                        NewKind = newKind, NewValue = EncodeRegistry(values[name], newKind)
                    });
                }
            }
        }

        private static bool IsTargetLocked(string path)
        {
            try
            {
                using (FileStream probe = new FileStream(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None)) { }
                return false;
            }
            catch (IOException error)
            {
                int code = error.HResult & 0xFFFF;
                return code == 32 || code == 33;
            }
            catch { return false; }
        }

        // Loaded DLLs and crashed processes held open by WER can briefly lock binaries. Retry only real
        // sharing locks and never mask permission or external-modification errors.
        private static void ApplyTargetWithLockRetry(string target, int budgetMilliseconds, Action action)
        {
            if (budgetMilliseconds < 0) budgetMilliseconds = 0;
            Stopwatch timer = Stopwatch.StartNew();
            while (true)
            {
                try { action(); return; }
                catch (Exception error)
                {
                    if (!(error is IOException || error is UnauthorizedAccessException)) throw;
                    if (!IsTargetLocked(target)) throw;
                    long elapsed = timer.ElapsedMilliseconds;
                    int remaining = budgetMilliseconds - (int)Math.Min(budgetMilliseconds, elapsed);
                    if (remaining <= 0) throw;
                    Thread.Sleep(Math.Min(300, remaining));
                }
            }
        }

        internal static void Install(
            string directory, Stream packageStream, Stream manifestStream, string version,
            string maintenanceScript, bool createDesktop, bool registration,
            Action<string> stopOwnedProcesses, Action<string, int> progress, Action<string> checkpoint,
            Action<string> validateStartup = null, InstallerEnvironment environment = null,
            int fileLockRetryBudgetMilliseconds = 90000, byte[] maintenanceUninstaller = null)
        {
            string root = NormalizeRoot(directory);
            environment = environment ?? InstallerEnvironment.CurrentUser();
            if (!Regex.IsMatch(version ?? "", @"^[0-9]+\.[0-9]+\.[0-9]+(?:-(?:rc|beta)\.(?:0|[1-9][0-9]*))?$"))
                throw new InvalidDataException("安装包版本无效。");
            using (new HeldMutex(MutexName(root)))
            using (new HeldMutex(RegistrationMutex(environment)))
            {
                Dictionary<string, UpgradeFile> packageFiles = ReadManifest(manifestStream);
                UpgradeState state = new UpgradeState { Root = root, Id = Guid.NewGuid().ToString("N"), Version = version, Status = "prepared", Environment = environment };
                string journal = Path.Combine(root, ControlDirectory, "state.xml");
                bool prepared = false;
                try
                {
                    Directory.CreateDirectory(SnapshotDirectory(state));
                    HashSet<string> extracted = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                    using (ZipArchive archive = new ZipArchive(packageStream, ZipArchiveMode.Read, true))
                    {
                        foreach (ZipArchiveEntry entry in archive.Entries)
                        {
                            if (string.IsNullOrEmpty(entry.Name))
                            {
                                NormalizeRelative(entry.FullName.TrimEnd('/', '\\'));
                                continue;
                            }
                            string name = NormalizeRelative(entry.FullName);
                            UpgradeFile file;
                            if (!extracted.Add(name) || !packageFiles.TryGetValue(name, out file) || entry.Length != file.NewSize)
                                throw new InvalidDataException("安装资源与完整性清单不一致。");
                            state.Files.Add(file);
                            string staged = SnapshotPath(state, state.Files.Count - 1, false);
                            using (Stream input = entry.Open())
                            using (FileStream output = new FileStream(staged, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                            {
                                input.CopyTo(output);
                                output.Flush(true);
                            }
                            if (HashFile(staged) != file.NewHash) throw new InvalidDataException("安装资源摘要校验失败。");
                        }
                    }
                    if (extracted.Count != packageFiles.Count) throw new InvalidDataException("安装资源清单不完整。");
                    if (File.Exists(journal) && stopOwnedProcesses != null) stopOwnedProcesses(root);
                    RecoverLocked(root, environment);
                    List<string> names = new List<string>(packageFiles.Keys);
                    names.Sort(StringComparer.OrdinalIgnoreCase);
                    AddBytes(state, "install_manifest.txt", "install", Utf8WithPreamble(string.Join("\r\n", names.ToArray()) + "\r\n"));
                    AddBytes(state, "Uninstall.ps1", "install", Utf8WithPreamble(maintenanceScript));
                    AddBytes(state, "Uninstall.cmd", "install", Encoding.ASCII.GetBytes(UninstallWrapper()));
                    if (maintenanceUninstaller != null && maintenanceUninstaller.Length > 0)
                        AddBytes(state, "Uninstall.exe", "install", maintenanceUninstaller);
                    StringBuilder integrity = new StringBuilder("version=" + version + "\r\n");
                    foreach (UpgradeFile file in state.Files)
                        integrity.Append(file.Name.Replace('\\', '/')).Append('\t').Append(file.NewSize.ToString(CultureInfo.InvariantCulture)).Append('\t').Append(file.NewHash).Append("\r\n");
                    AddBytes(state, "install_integrity.txt", "install", Encoding.UTF8.GetBytes(integrity.ToString()));
                    string previousManifest = Path.Combine(root, "install_manifest.txt");
                    if (File.Exists(previousManifest))
                    {
                        HashSet<string> oldNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                        foreach (string line in File.ReadAllLines(previousManifest))
                        {
                            if (line.Length == 0) continue;
                            string name = NormalizeRelative(line);
                            if (ProtectedFile(name)) continue;
                            if (!ProgramFile(name) || !oldNames.Add(name)) throw new InvalidDataException("旧安装清单包含未知或重复文件，已保留原安装。");
                            UpgradeFile old = new UpgradeFile { Name = name, Scope = "install" };
                            string oldPath = ResolveFile(root, old, environment);
                            if (!packageFiles.ContainsKey(name) && File.Exists(oldPath)) state.Files.Add(old);
                        }
                    }
                    if (registration)
                    {
                        AddShortcut(state, "startmenu");
                        if (createDesktop) AddShortcut(state, "desktop");
                        PrepareRegistry(state);
                    }
                    if (stopOwnedProcesses != null) stopOwnedProcesses(root);
                    long required = 0;
                    for (int index = 0; index < state.Files.Count; index++)
                    {
                        UpgradeFile file = state.Files[index];
                        CheckSnapshot(state, file, index, false);
                        string target = ResolveFile(root, file, environment);
                        file.OldExists = File.Exists(target);
                        if (!file.OldExists && !file.NewExists)
                            throw new InvalidDataException("旧受管文件在准备期间发生变化，请重试安装。");
                        if (file.OldExists)
                        {
                            int lockBudget = fileLockRetryBudgetMilliseconds;
                            if (lockBudget < 0) lockBudget = 0;
                            ApplyTargetWithLockRetry(target, lockBudget, delegate {
                                using (FileStream preflight = new FileStream(target, FileMode.Open, FileAccess.ReadWrite, FileShare.None)) { }
                            });
                            file.OldSize = new FileInfo(target).Length;
                            file.OldTicks = File.GetLastWriteTimeUtc(target).Ticks;
                            file.OldHash = HashFile(target);
                            ApplyTargetWithLockRetry(target, lockBudget, delegate {
                                if (File.Exists(SnapshotPath(state, index, true))) File.Delete(SnapshotPath(state, index, true));
                                using (FileStream input = File.Open(target, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                                using (FileStream output = new FileStream(SnapshotPath(state, index, true), FileMode.CreateNew, FileAccess.Write, FileShare.None))
                                {
                                    input.CopyTo(output);
                                    output.Flush(true);
                                }
                            });
                            CheckSnapshot(state, file, index, true);
                        }
                        if (IsShortcutFile(file) && !file.OldExists && file.NewExists)
                            file.ShortcutIdentity = "";
                        required = Math.Max(required, file.NewSize);
                    }
                    string volume = Path.GetPathRoot(root);
                    if (volume.Length >= 3 && volume[1] == ':' && new DriveInfo(volume).AvailableFreeSpace < required)
                        throw new IOException("可用磁盘空间不足，无法保留升级恢复副本。");
                    CheckManifestMembership(state);
                    SaveState(state, journal);
                    prepared = true;
                    if (checkpoint != null) checkpoint("prepared");
                    for (int index = 0; index < state.Files.Count; index++)
                    {
                        UpgradeFile file = state.Files[index];
                        CheckSnapshot(state, file, index, false);
                        CheckJournal(state);
                        CheckCurrent(state, file);
                        string target = ResolveFile(root, file, environment);
                        if (file.ShortcutIdentity != null)
                        {
                            ReplaceFile(target, SnapshotPath(state, index, false), state.Id, delegate(string temporary) {
                                file.ShortcutIdentity = ShortcutIdentity(temporary);
                                SaveState(state, journal);
                            });
                        }
                        else if (file.NewExists)
                        {
                            ApplyTargetWithLockRetry(target, fileLockRetryBudgetMilliseconds, delegate {
                                CheckCurrent(state, file);
                                ReplaceFile(target, SnapshotPath(state, index, false), state.Id);
                            });
                        }
                        else
                        {
                            ApplyTargetWithLockRetry(target, fileLockRetryBudgetMilliseconds, delegate {
                                CheckCurrent(state, file);
                                if (File.Exists(target)) File.Delete(target);
                            });
                        }
                        if (progress != null) progress("正在提交已校验的程序文件", 25 + (index + 1) * 65 / state.Files.Count);
                        if (checkpoint != null) checkpoint("file:" + index.ToString(CultureInfo.InvariantCulture));
                    }
                    CheckJournal(state);
                    CheckRegistry(state);
                    ApplyRegistry(state, false);
                    if (checkpoint != null) checkpoint("maintenance");
                    foreach (UpgradeFile file in state.Files)
                    {
                        string current = CurrentHash(state, file);
                        if ((file.NewExists && current != file.NewHash) || (!file.NewExists && current != null))
                        {
                            if (IsShortcutFile(file) && file.NewExists &&
                                ShortcutMatchesApp(ResolveFile(state.Root, file, state.Environment), state.Root)) continue;
                            throw new InvalidDataException("已安装程序未通过最终完整性校验。");
                        }
                    }
                    if (validateStartup != null) validateStartup(root);
                    if (checkpoint != null) checkpoint("startup");
                    CheckFinishedState(state, false);
                    state.Status = "committed";
                    SaveState(state, journal);
                    if (checkpoint != null) checkpoint("committed");
                    RecoverLocked(root, environment);
                    NotifyShellIconsForFiles(state);
                }
                catch
                {
                    if (prepared) RecoverLocked(root, environment);
                    else Cleanup(state);
                    throw;
                }
            }
        }
    internal static class ShellLinkFiles
    {
        [ComImport, Guid("00021401-0000-0000-C000-000000000046")]
        private sealed class ShellLinkComObject { }

        [ComImport, Guid("000214F9-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IShellLinkW
        {
            void GetPath([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszFile, int cch, IntPtr pfd, uint fFlags);
            void GetIDList(out IntPtr ppidl);
            void SetIDList(IntPtr pidl);
            void GetDescription([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszName, int cch);
            void SetDescription([MarshalAs(UnmanagedType.LPWStr)] string pszName);
            void GetWorkingDirectory([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszDir, int cch);
            void SetWorkingDirectory([MarshalAs(UnmanagedType.LPWStr)] string pszDir);
            void GetArguments([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszArgs, int cch);
            void SetArguments([MarshalAs(UnmanagedType.LPWStr)] string pszArgs);
            void GetHotkey(out ushort pwHotkey);
            void SetHotkey(ushort wHotkey);
            void GetShowCmd(out int piShowCmd);
            void SetShowCmd(int iShowCmd);
            void GetIconLocation([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszIconPath, int cch, out int piIcon);
            void SetIconLocation([MarshalAs(UnmanagedType.LPWStr)] string pszIconPath, int iIcon);
            void SetRelativePath([MarshalAs(UnmanagedType.LPWStr)] string pszPathRel, uint dwReserved);
            void Resolve(IntPtr hwnd, uint fFlags);
            void SetPath([MarshalAs(UnmanagedType.LPWStr)] string pszFile);
        }

        [ComImport, Guid("0000010b-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IPersistFileW
        {
            void GetClassID(out Guid pClassID);
            void IsDirty();
            void Load([MarshalAs(UnmanagedType.LPWStr)] string pszFileName, uint dwMode);
            void Save([MarshalAs(UnmanagedType.LPWStr)] string pszFileName, [MarshalAs(UnmanagedType.Bool)] bool fRemember);
            void SaveCompleted([MarshalAs(UnmanagedType.LPWStr)] string pszFileName);
            void GetCurFile([MarshalAs(UnmanagedType.LPWStr)] out string ppszFileName);
        }

        internal sealed class Info
        {
            internal string Target = "";
            internal string WorkingDirectory = "";
            internal string Description = "";
            internal string Arguments = "";
            internal string IconPath = "";
            internal int IconIndex;
            internal ushort Hotkey;
            internal int ShowCmd = 1;
        }

        internal static void Write(string path, string target, string workingDirectory, string description, string iconPath, int iconIndex)
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path));
            object com = null;
            try {
                com = new ShellLinkComObject();
                IShellLinkW link = (IShellLinkW)com;
                link.SetPath(target);
                link.SetWorkingDirectory(workingDirectory);
                link.SetDescription(description);
                link.SetIconLocation(iconPath, iconIndex);
                link.SetShowCmd(1);
                ((IPersistFileW)com).Save(path, true);
            } finally {
                Release(com);
            }
        }

        internal static Info Read(string path)
        {
            if (!File.Exists(path)) return null;
            object com = null;
            try {
                com = new ShellLinkComObject();
                IShellLinkW link = (IShellLinkW)com;
                ((IPersistFileW)com).Load(path, 0);
                StringBuilder buffer = new StringBuilder(1024);
                Info info = new Info();
                link.GetPath(buffer, buffer.Capacity, IntPtr.Zero, 0);
                info.Target = buffer.ToString();
                buffer.Length = 0;
                link.GetWorkingDirectory(buffer, buffer.Capacity);
                info.WorkingDirectory = buffer.ToString();
                buffer.Length = 0;
                link.GetDescription(buffer, buffer.Capacity);
                info.Description = buffer.ToString();
                buffer.Length = 0;
                link.GetArguments(buffer, buffer.Capacity);
                info.Arguments = buffer.ToString();
                buffer.Length = 0;
                int iconIndex;
                link.GetIconLocation(buffer, buffer.Capacity, out iconIndex);
                info.IconPath = buffer.ToString();
                info.IconIndex = iconIndex;
                ushort hotkey;
                link.GetHotkey(out hotkey);
                info.Hotkey = hotkey;
                int showCmd;
                link.GetShowCmd(out showCmd);
                info.ShowCmd = showCmd;
                return info;
            } finally {
                Release(com);
            }
        }

        private static void Release(object com)
        {
            try {
                if (com != null && Marshal.IsComObject(com)) Marshal.FinalReleaseComObject(com);
            } catch { }
        }
    }
    }
    internal static class SilentInstallerRunner
    {
        internal static int Execute(string targetDirectory, Action<string> installAction, Action<string> launchAction)
        {
            if (string.IsNullOrWhiteSpace(targetDirectory) || installAction == null) return 2;
            string fullTarget;
            try { fullTarget = Path.GetFullPath(targetDirectory); }
            catch { return 2; }

            string appExe = Path.Combine(fullTarget, "easy_tunnel.exe");
            if (!File.Exists(appExe))
            {
                WriteLog("拒绝在非 Easy Tunnel 安装目录执行静默升级: " + fullTarget);
                return 2;
            }

            try
            {
                installAction(fullTarget);
            }
            catch (Exception error)
            {
                WriteLog("静默升级失败，安装事务已回滚旧版本: " + error.Message);
                if (launchAction != null && File.Exists(appExe)) TryLaunch(launchAction, fullTarget);
                return 1;
            }

            if (launchAction != null && File.Exists(appExe) && !TryLaunch(launchAction, fullTarget))
            {
                return 3;
            }
            WriteLog("静默升级完成: " + fullTarget);
            return 0;
        }

        private static bool TryLaunch(Action<string> launchAction, string target)
        {
            try { launchAction(target); return true; }
            catch (Exception error) { WriteLog("重新启动应用失败: " + error.Message); return false; }
        }

        private static void WriteLog(string message)
        {
            try
            {
                string logPath = Path.Combine(Path.GetTempPath(), "EasyTunnel-SilentUpdate.log");
                File.AppendAllText(logPath, DateTime.UtcNow.ToString("o", CultureInfo.InvariantCulture) + " " + message + Environment.NewLine, Encoding.UTF8);
            }
            catch { }
        }
    }

    internal static class ShellIconNotifier
    {
        private const int ShCneUpdateItem = 0x2000;
        private const int ShCneAssocChanged = 0x08000000;
        private const uint ShCnfIdList = 0x0000;
        private const uint ShCnfPathW = 0x0005;
        private const uint ShCnfFlush = 0x1000;

        [DllImport("shell32.dll", EntryPoint = "SHChangeNotify", CharSet = CharSet.Unicode)]
        private static extern void NativeChangeNotify(int wEventId, uint uFlags, IntPtr dwItem1, IntPtr dwItem2);

        // Test hook; when null the real Shell API is invoked. Notification is always best-effort.
        internal static Action<int, uint, IntPtr, IntPtr> Hook = null;

        internal static void NotifyPaths(IEnumerable<string> paths)
        {
            Action<int, uint, IntPtr, IntPtr> notify = Hook ?? NativeChangeNotify;
            HashSet<string> seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            if (paths != null)
            {
                foreach (string path in paths)
                {
                    if (string.IsNullOrWhiteSpace(path) || !seen.Add(path)) continue;
                    IntPtr buffer = IntPtr.Zero;
                    try
                    {
                        buffer = Marshal.StringToHGlobalUni(path);
                        notify(ShCneUpdateItem, ShCnfPathW | ShCnfFlush, buffer, IntPtr.Zero);
                    }
                    catch { }
                    finally { if (buffer != IntPtr.Zero) Marshal.FreeHGlobal(buffer); }
                }
            }
            try { notify(ShCneAssocChanged, ShCnfIdList | ShCnfFlush, IntPtr.Zero, IntPtr.Zero); } catch { }
            try { notify(ShCneAssocChanged, ShCnfIdList, IntPtr.Zero, IntPtr.Zero); } catch { }
        }
    }
}
