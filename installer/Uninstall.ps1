param(
    [string]$InstallDirectory = $PSScriptRoot,
    [switch]$StopOnly,
    [switch]$Worker,
    [int]$WaitForProcessId = 0,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

function Get-EasyTunnelInstallRoot {
    param([string]$Directory)
    if ([string]::IsNullOrWhiteSpace($Directory) -or -not [IO.Path]::IsPathRooted($Directory)) {
        throw '安装路径必须是绝对路径。'
    }
    $inputRoot = [IO.Path]::GetPathRoot($Directory)
    if ($inputRoot.Length -eq 1 -or $inputRoot -match '^[A-Za-z]:$') {
        throw '安装路径必须包含明确的磁盘或共享目录。'
    }
    $resolved = [IO.Path]::GetFullPath($Directory).TrimEnd([char[]]'\/')
    if ($resolved -eq [IO.Path]::GetPathRoot($resolved).TrimEnd([char[]]'\/')) {
        throw '不能将磁盘或共享根目录作为卸载目标。'
    }
    $current = $resolved
    while ($current) {
        if ((Test-Path -LiteralPath $current) -and ((Get-Item -LiteralPath $current -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw '安装目录经过重解析点，无法确认安全卸载范围。'
        }
        $parent = [IO.Path]::GetDirectoryName($current)
        if ($parent -eq $current) { break }
        $current = $parent
    }
    return $resolved
}

function Get-EasyTunnelOwnedProcesses {
    param([object[]]$Processes, [string]$Directory)
    $root = Get-EasyTunnelInstallRoot $Directory
    $application = Join-Path $root 'easy_tunnel.exe'
    $byId = @{}
    $owners = New-Object 'System.Collections.Generic.HashSet[int]'
    foreach ($entry in $Processes) {
        $byId[[int]$entry.ProcessId] = $entry
        if ([string]::Equals($entry.ExecutablePath, $application, [StringComparison]::OrdinalIgnoreCase)) {
            $null = $owners.Add([int]$entry.ProcessId)
        }
    }
    foreach ($entry in $Processes) {
        if ($owners.Contains([int]$entry.ProcessId)) {
            $entry
            continue
        }
        if ($entry.Name -notin @('cloudflared.exe', 'ngrok.exe') -or [string]::IsNullOrEmpty($entry.ExecutablePath)) {
            continue
        }
        if (-not [string]::Equals([IO.Path]::GetFileName($entry.ExecutablePath), $entry.Name, [StringComparison]::OrdinalIgnoreCase)) {
            continue
        }
        $current = $entry
        $visited = New-Object 'System.Collections.Generic.HashSet[int]'
        $owned = $false
        while ($current -and $visited.Add([int]$current.ProcessId)) {
            $parentId = [int]$current.ParentProcessId
            if (-not $byId.ContainsKey($parentId)) { break }
            $parent = $byId[$parentId]
            if (-not $current.CreationDate -or -not $parent.CreationDate -or $parent.CreationDate -gt $current.CreationDate) { break }
            if ($owners.Contains($parentId)) {
                $owned = $true
                break
            }
            $current = $parent
        }
        $managedBinary = Join-Path (Join-Path $root 'bin') $entry.Name
        if ($owned -or (-not $byId.ContainsKey([int]$entry.ParentProcessId) -and [string]::Equals($entry.ExecutablePath, $managedBinary, [StringComparison]::OrdinalIgnoreCase))) {
            $entry
        }
    }
}

function Stop-EasyTunnelProcesses {
    param([string]$Directory)
    $snapshot = @(Get-CimInstance Win32_Process)
    $owned = @(Get-EasyTunnelOwnedProcesses $snapshot $Directory)
    foreach ($entry in ($owned | Sort-Object { $_.Name -eq 'easy_tunnel.exe' })) {
        $process = $null
        try {
            $process = [Diagnostics.Process]::GetProcessById([int]$entry.ProcessId)
            $null = $process.Handle
            if ($process.HasExited) { continue }
            $created = $process.StartTime.ToUniversalTime()
            if (-not $entry.CreationDate -or [Math]::Abs(($created - $entry.CreationDate.ToUniversalTime()).TotalMilliseconds) -gt 1) {
                throw '进程已被复用，无法确认原实例。'
            }
            if (-not [string]::Equals($process.MainModule.FileName, $entry.ExecutablePath, [StringComparison]::OrdinalIgnoreCase)) {
                throw '进程路径已变化，无法确认原实例。'
            }
            $process.Kill()
            if (-not $process.WaitForExit(5000)) { throw '进程停止超时。' }
        }
        catch [ArgumentException] { }
        catch [InvalidOperationException] { }
        catch {
            throw "无法停止安装目录所属进程 $($entry.ProcessId)：$($_.Exception.Message)"
        }
        finally {
            if ($process) { $process.Dispose() }
        }
    }
}

function Get-EasyTunnelRemovalPaths {
    param([string]$Directory, [string[]]$Entries)
    $root = Get-EasyTunnelInstallRoot $Directory
    $prefix = $root + [IO.Path]::DirectorySeparatorChar
    foreach ($entry in $Entries) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        if ([IO.Path]::IsPathRooted($entry)) { throw '安装清单包含绝对路径。' }
        foreach ($part in $entry.Replace('/', '\').Split('\')) {
            if ($part.Length -eq 0 -or $part -in @('.','..') -or $part.TrimEnd([char[]]' .') -ne $part -or $part.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0) { throw '安装清单包含不安全路径。' }
        }
        $candidate = [IO.Path]::GetFullPath((Join-Path $root $entry))
        if (-not $candidate.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { throw '安装清单超出安装目录。' }
        $name = [IO.Path]::GetFileName($candidate)
        if ($name -in @('config.json', 'device.json', 'usage_history.json', 'config.json.present', 'usage_history.json.present', 'state.xml') -or $name -like '*.token' -or $name -like '*.local.json' -or $name -like '*.conf' -or $name -like '*.bak' -or $name -like '*.log' -or $entry -like '.easy_tunnel_upgrade\*' -or $entry -like 'data\data-migration\*') { continue }
        $relative = $candidate.Substring($prefix.Length).Replace('/', '\')
        $managed = $relative -eq 'easy_tunnel.exe' -or
            ($relative.IndexOf('\') -lt 0 -and $relative.EndsWith('.dll', [StringComparison]::OrdinalIgnoreCase)) -or
            $relative -in @('data\app.so','data\icudtl.dat','bin\cloudflared.exe','bin\ngrok.exe','Uninstall.cmd','Uninstall.ps1','Uninstall.exe','install_manifest.txt','install_integrity.txt') -or
            $relative.StartsWith('data\flutter_assets\', [StringComparison]::OrdinalIgnoreCase)
        if (-not $managed) { throw '安装清单包含无法确认归属的文件。' }
        $current = $candidate
        while ($current -ne $root) {
            if (Test-Path -LiteralPath $current) {
                if ((Get-Item -LiteralPath $current -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                    throw '安装清单路径经过重解析点。'
                }
            }
            $current = [IO.Path]::GetDirectoryName($current)
        }
        $candidate
    }
}

# 和 InstallTransaction.RecoverLocked 一致，已提交及已回滚的事务都可能仍在收尾。
function Assert-EasyTunnelUpgradeComplete {
    param([string]$Root)
    $control = Join-Path $Root '.easy_tunnel_upgrade'
    if (-not (Test-Path -LiteralPath $control)) { return }
    $message = '升级尚未完成，请先重新运行匹配的安装器恢复程序。'
    if (([IO.File]::GetAttributes($control) -band [IO.FileAttributes]::ReparsePoint) -or
        (Test-Path -LiteralPath (Join-Path $control 'state.xml'))) { throw $message }
    foreach ($snapshot in [IO.Directory]::GetDirectories($control)) {
        if ([IO.Path]::GetFileName($snapshot) -notmatch '^[0-9a-f]{32}$') { continue }
        if (([IO.File]::GetAttributes($snapshot) -band [IO.FileAttributes]::ReparsePoint) -or
            (Test-Path -LiteralPath (Join-Path $snapshot 'finished.xml'))) { throw $message }
    }
}

function Remove-EasyTunnelFiles {
    param([string]$Directory)
    $root = Get-EasyTunnelInstallRoot $Directory
    Assert-EasyTunnelUpgradeComplete $root
    $manifest = Join-Path $root 'install_manifest.txt'
    if (-not [IO.File]::Exists($manifest)) { throw '未找到安装清单，已保留文件，请重新安装后再卸载。' }
    $entries = @(Get-Content -LiteralPath $manifest -Encoding UTF8) + @('bin\cloudflared.exe', 'bin\ngrok.exe')
    $files = @(Get-EasyTunnelRemovalPaths $root $entries | Select-Object -Unique)
    foreach ($file in $files) {
        if ([IO.File]::Exists($file)) { Remove-Item -LiteralPath $file -Force }
    }
    $reserved = @(Get-EasyTunnelRemovalPaths $root @('Uninstall.cmd', 'Uninstall.ps1', 'Uninstall.exe', 'install_manifest.txt', 'install_integrity.txt'))
    foreach ($file in $reserved) {
        for ($attempt = 0; [IO.File]::Exists($file); $attempt++) {
            try { Remove-Item -LiteralPath $file -Force }
            catch {
                if ($attempt -ge 19) { throw }
                Start-Sleep -Milliseconds 250
            }
        }
    }
    $directories = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($file in ($files + $reserved)) {
        $current = [IO.Path]::GetDirectoryName($file)
        while ($current.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
            $null = $directories.Add($current)
            if ($current -eq $root) { break }
            $current = [IO.Path]::GetDirectoryName($current)
        }
    }
    foreach ($directory in ($directories | Sort-Object Length -Descending)) {
        if ([IO.Directory]::Exists($directory) -and [IO.Directory]::GetFileSystemEntries($directory).Length -eq 0) {
            try { Remove-Item -LiteralPath $directory -Force } catch [IO.IOException] { }
        }
    }
}

function Remove-EasyTunnelRegistration {
    param([string]$Directory)
    $root = Get-EasyTunnelInstallRoot $Directory
    $application = Join-Path $root 'easy_tunnel.exe'
    $uninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\EasyTunnel'
    if (Test-Path -LiteralPath $uninstallKey) {
        $location = (Get-ItemProperty -LiteralPath $uninstallKey).InstallLocation
        if ($location -and [string]::Equals([IO.Path]::GetFullPath($location).TrimEnd([char[]]'\/'), $root, [StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -LiteralPath $uninstallKey -Force
        }
    }
    $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    if (Test-Path -LiteralPath $runKey) {
        $startup = (Get-ItemProperty -LiteralPath $runKey -Name EasyTunnel -ErrorAction SilentlyContinue).EasyTunnel
        if ($startup -and ($startup -eq $application -or $startup.StartsWith('"' + $application + '"', [StringComparison]::OrdinalIgnoreCase))) {
            Remove-ItemProperty -LiteralPath $runKey -Name EasyTunnel
        }
    }
    $shell = New-Object -ComObject WScript.Shell
    try {
        foreach ($folder in @([Environment]::GetFolderPath('DesktopDirectory'), [Environment]::GetFolderPath('Programs'))) {
            $shortcutPath = Join-Path $folder 'Easy Tunnel.lnk'
            if (-not [IO.File]::Exists($shortcutPath)) { continue }
            $shortcut = $shell.CreateShortcut($shortcutPath)
            try {
                if ([string]::Equals($shortcut.TargetPath, $application, [StringComparison]::OrdinalIgnoreCase)) {
                    Remove-Item -LiteralPath $shortcutPath -Force
                }
            }
            finally { $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($shortcut) }
        }
    }
    finally { $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell) }
}

function Invoke-EasyTunnelUninstall {
    param([string]$Directory)
    $root = Get-EasyTunnelInstallRoot $Directory
    if ($StopOnly) {
        Stop-EasyTunnelProcesses $root
        return
    }
    if (-not $Worker) {
        Assert-EasyTunnelUpgradeComplete $root
        if (-not [IO.File]::Exists((Join-Path $root 'install_manifest.txt'))) { throw '未找到安装清单。' }
        $temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([char[]]'\/')
        if ($temporaryRoot -eq $root -or $temporaryRoot.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
            throw '卸载临时目录不能位于安装目录内。'
        }
        $workerDirectory = Join-Path $temporaryRoot ('EasyTunnel-Uninstall-' + [Guid]::NewGuid().ToString('N'))
        if (-not [IO.Path]::GetFullPath($workerDirectory).StartsWith($temporaryRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { throw '无法确认卸载临时目录。' }
        $null = New-Item -ItemType Directory -Path $workerDirectory
        $workerFile = Join-Path $workerDirectory 'Uninstall.ps1'
        Copy-Item -LiteralPath $PSCommandPath -Destination $workerFile
        $systemDirectory = if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) { 'Sysnative' } else { 'System32' }
        $powershell = Join-Path ([Environment]::GetFolderPath('Windows')) ($systemDirectory + '\WindowsPowerShell\v1.0\powershell.exe')
        $launchArguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $workerFile + '" -InstallDirectory "' + $root + '" -Worker -WaitForProcessId ' + $PID
        Start-Process -FilePath $powershell -ArgumentList $launchArguments -WorkingDirectory $temporaryRoot -WindowStyle Hidden
        return
    }
    if ($WaitForProcessId -gt 0 -and $WaitForProcessId -ne $PID) {
        try {
            $previous = [Diagnostics.Process]::GetProcessById($WaitForProcessId)
            try { $null = $previous.WaitForExit(5000) } finally { $previous.Dispose() }
        }
        catch [ArgumentException] { }
    }
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { $digest = ([BitConverter]::ToString($algorithm.ComputeHash([Text.Encoding]::UTF8.GetBytes($root.ToLowerInvariant())))).Replace('-', '').ToLowerInvariant() }
    finally { $algorithm.Dispose() }
    $mutex = New-Object Threading.Mutex($false, ('Local\EasyTunnelInstall_' + $digest))
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { $registrationDigest = ([BitConverter]::ToString($algorithm.ComputeHash([Text.Encoding]::UTF8.GetBytes('software\microsoft\windows\currentversion\uninstall\easytunnel')))).Replace('-', '').ToLowerInvariant() }
    finally { $algorithm.Dispose() }
    $registrationMutex = New-Object Threading.Mutex($false, ('Local\EasyTunnelInstallRegistration_' + $registrationDigest))
    $held = $false
    $registrationHeld = $false
    try {
        try { $held = $mutex.WaitOne([TimeSpan]::FromMinutes(2)) } catch [Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) { throw '另一个安装维护进程正在处理该目录，请稍后重试。' }
        try { $registrationHeld = $registrationMutex.WaitOne([TimeSpan]::FromMinutes(2)) } catch [Threading.AbandonedMutexException] { $registrationHeld = $true }
        if (-not $registrationHeld) { throw '另一个安装维护进程正在更新维护项，请稍后重试。' }
        Assert-EasyTunnelUpgradeComplete $root
        Stop-EasyTunnelProcesses $root
        Remove-EasyTunnelFiles $root
        Remove-EasyTunnelRegistration $root
    } finally {
        if ($registrationHeld) { $registrationMutex.ReleaseMutex() }
        if ($held) { $mutex.ReleaseMutex() }
        $registrationMutex.Dispose()
        $mutex.Dispose()
    }
    if (-not $Quiet) {
        Add-Type -AssemblyName System.Windows.Forms
        $null = [Windows.Forms.MessageBox]::Show('Easy Tunnel 已卸载，您的隧道配置和凭据已保留。', 'Easy Tunnel')
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    try { Invoke-EasyTunnelUninstall $InstallDirectory }
    catch {
        if ($StopOnly) {
            Write-Error $_
            exit 1
        }
        if ($Quiet) {
            [Console]::Error.WriteLine($_.Exception.Message)
        } else {
            Add-Type -AssemblyName System.Windows.Forms
            $null = [Windows.Forms.MessageBox]::Show('卸载未完成：' + $_.Exception.Message, 'Easy Tunnel')
        }
        exit 1
    }
    finally {
        if ($Worker) {
            $temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([char[]]'\/')
            if ($PSScriptRoot.StartsWith($temporaryRoot + [IO.Path]::DirectorySeparatorChar + 'EasyTunnel-Uninstall-', [StringComparison]::OrdinalIgnoreCase)) {
                Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath $PSScriptRoot -Force -ErrorAction SilentlyContinue
            }
        }
    }
}
