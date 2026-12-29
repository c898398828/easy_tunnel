$ErrorActionPreference = 'Stop'
$installerDirectory = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$maintenanceScript = Join-Path $installerDirectory 'Uninstall.ps1'
. $maintenanceScript

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-Fails {
    param([scriptblock]$Action)
    $failed = $false
    try { & $Action | Out-Null } catch { $failed = $true }
    Assert-True $failed 'Expected the unsafe operation to be rejected'
}

function New-TestProcess {
    param([int]$ProcessId, [int]$ParentProcessId, [string]$ExecutablePath, [datetime]$Created)
    return [pscustomobject]@{
        ProcessId = $ProcessId
        ParentProcessId = $ParentProcessId
        ExecutablePath = $ExecutablePath
        Name = [IO.Path]::GetFileName($ExecutablePath)
        CreationDate = $Created
    }
}

function Write-TestFile {
    param([string]$Path, [string]$Content = 'test fixture')
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    [IO.File]::WriteAllText($Path, $Content)
}

$temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([char[]]'\/')
$testRoot = [IO.Path]::GetFullPath((Join-Path $temporaryRoot ('EasyTunnel-InstallerTests-' + [Guid]::NewGuid().ToString('N'))))
Assert-True ($testRoot.StartsWith($temporaryRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) 'Invalid test fixture root'
$null = [IO.Directory]::CreateDirectory($testRoot)

try {
    $applicationRoot = Join-Path $testRoot "Easy Tunnel [safe] & 'quoted'"
    $otherRoot = Join-Path $testRoot 'OtherProject'
    $created = [datetime]::SpecifyKind([datetime]'2020-01-01', [DateTimeKind]::Utc)
    $snapshot = @(
        (New-TestProcess 100 50 (Join-Path $applicationRoot 'easy_tunnel.exe') $created),
        (New-TestProcess 110 100 (Join-Path $applicationRoot 'bin\cloudflared.exe') $created.AddSeconds(1)),
        (New-TestProcess 120 100 (Join-Path $otherRoot 'bin\ngrok.exe') $created.AddSeconds(1)),
        (New-TestProcess 200 50 (Join-Path $otherRoot 'easy_tunnel.exe') $created),
        (New-TestProcess 210 200 (Join-Path $otherRoot 'bin\cloudflared.exe') $created.AddSeconds(1)),
        (New-TestProcess 300 50 (Join-Path $otherRoot 'python.exe') $created),
        (New-TestProcess 310 300 (Join-Path $applicationRoot 'bin\ngrok.exe') $created.AddSeconds(1)),
        (New-TestProcess 410 999 (Join-Path $applicationRoot 'bin\cloudflared.exe') $created.AddSeconds(1)),
        (New-TestProcess 510 999 (Join-Path ($applicationRoot + '-other') 'bin\ngrok.exe') $created.AddSeconds(1))
    )
    $selected = @(Get-EasyTunnelOwnedProcesses $snapshot $applicationRoot | ForEach-Object { $_.ProcessId } | Sort-Object)
    Assert-True (($selected -join ',') -eq '100,110,120,410') 'Process selection crossed installation or parent ownership'
    Write-Output 'PASS scoped process ownership and orphan selection'

    $reusedParent = @(
        (New-TestProcess 100 50 (Join-Path $applicationRoot 'easy_tunnel.exe') $created.AddSeconds(10)),
        (New-TestProcess 110 100 (Join-Path $applicationRoot 'bin\cloudflared.exe') $created.AddSeconds(1))
    )
    $selected = @(Get-EasyTunnelOwnedProcesses $reusedParent $applicationRoot | ForEach-Object { $_.ProcessId })
    Assert-True (($selected -join ',') -eq '100') 'Reused parent PID must not establish tunnel ownership'
    Write-Output 'PASS parent PID reuse is rejected'

    Assert-Fails { Get-EasyTunnelInstallRoot ([IO.Path]::GetPathRoot($testRoot)) }
    Assert-Fails { Get-EasyTunnelInstallRoot ([IO.Path]::GetPathRoot($testRoot).TrimEnd([char[]]'\/') + 'relative') }
    Assert-Fails { Get-EasyTunnelRemovalPaths $applicationRoot @('..\OtherProject\shared.dll') }
    Assert-Fails { Get-EasyTunnelRemovalPaths $applicationRoot @((Join-Path $otherRoot 'shared.dll')) }
    Write-Output 'PASS absolute and traversal path guards'

    $files = @('easy_tunnel.exe', 'flutter_windows.dll', 'data\app.so', 'data\flutter_assets\asset.txt')
    foreach ($file in $files) { Write-TestFile (Join-Path $applicationRoot $file) }
    foreach ($file in @('data\config.json', 'data\device.json', 'data\usage_history.json', 'data\config.json.present', 'data\flutter_assets\usage_history.json.present', 'notes.txt', 'Uninstall.cmd', 'Uninstall.ps1', 'Uninstall.exe', 'bin\cloudflared.exe')) {
        Write-TestFile (Join-Path $applicationRoot $file)
    }
    $otherFile = Join-Path $otherRoot 'shared.dll'
    Write-TestFile $otherFile
    [IO.File]::WriteAllLines((Join-Path $applicationRoot 'install_manifest.txt'), $files + @('data\config.json', 'data\config.json.present', 'data\flutter_assets\usage_history.json.present'), (New-Object Text.UTF8Encoding($true)))
    Remove-EasyTunnelFiles $applicationRoot
    foreach ($file in $files) { Assert-True (-not [IO.File]::Exists((Join-Path $applicationRoot $file))) "Application file remained: $file" }
    foreach ($file in @('data\config.json', 'data\device.json', 'data\usage_history.json', 'data\config.json.present', 'data\flutter_assets\usage_history.json.present', 'notes.txt')) {
        Assert-True ([IO.File]::Exists((Join-Path $applicationRoot $file))) "User file was removed: $file"
    }
    Assert-True ([IO.File]::Exists($otherFile)) 'Another project was modified'
    Assert-True (-not [IO.File]::Exists((Join-Path $applicationRoot 'bin\cloudflared.exe'))) 'Managed binary remained'
    Assert-True (-not [IO.File]::Exists((Join-Path $applicationRoot 'Uninstall.exe'))) 'GUI uninstaller remained'
    Write-Output 'PASS manifest cleanup preserves user data and other projects'

    $emptyRoot = Join-Path $testRoot 'Empty installation'
    foreach ($file in $files + @('Uninstall.cmd', 'Uninstall.ps1', 'Uninstall.exe')) { Write-TestFile (Join-Path $emptyRoot $file) }
    [IO.File]::WriteAllLines((Join-Path $emptyRoot 'install_manifest.txt'), $files, (New-Object Text.UTF8Encoding($true)))
    Remove-EasyTunnelFiles $emptyRoot
    Assert-True (-not [IO.Directory]::Exists($emptyRoot)) 'Empty installation directory remained'
    Write-Output 'PASS empty installation cleanup'

    $unsafeRoot = Join-Path $testRoot 'Unsafe manifest'
    Write-TestFile (Join-Path $unsafeRoot 'easy_tunnel.exe')
    [IO.File]::WriteAllLines((Join-Path $unsafeRoot 'install_manifest.txt'), @('easy_tunnel.exe', '..\OtherProject\shared.dll'), (New-Object Text.UTF8Encoding($true)))
    Assert-Fails { Remove-EasyTunnelFiles $unsafeRoot }
    Assert-True ([IO.File]::Exists((Join-Path $unsafeRoot 'easy_tunnel.exe'))) 'Manifest validation must finish before deletion'
    Assert-True ([IO.File]::Exists($otherFile)) 'Unsafe manifest modified another project'
    Write-Output 'PASS invalid manifest causes no partial deletion'

    $pendingRoot = Join-Path $testRoot 'Pending upgrade'
    Write-TestFile (Join-Path $pendingRoot 'easy_tunnel.exe')
    Write-TestFile (Join-Path $pendingRoot '.easy_tunnel_upgrade\state.xml') '<upgrade />'
    [IO.File]::WriteAllLines((Join-Path $pendingRoot 'install_manifest.txt'), @('easy_tunnel.exe'), (New-Object Text.UTF8Encoding($true)))
    Assert-Fails { Remove-EasyTunnelFiles $pendingRoot }
    Assert-True ([IO.File]::Exists((Join-Path $pendingRoot 'easy_tunnel.exe'))) 'Pending upgrade removed application files'
    Assert-True ([IO.File]::Exists((Join-Path $pendingRoot '.easy_tunnel_upgrade\state.xml'))) 'Pending upgrade removed recovery evidence'
    Write-Output 'PASS pending upgrade protects all managed files and recovery evidence'

    foreach ($phase in @('committed','rolledback')) {
        $finishedRoot = Join-Path $testRoot "Finish $phase"
        $finished = Join-Path $finishedRoot ('.easy_tunnel_upgrade\' + [Guid]::NewGuid().ToString('N') + '\finished.xml')
        Write-TestFile (Join-Path $finishedRoot 'easy_tunnel.exe')
        Write-TestFile $finished "<upgrade status='$phase' />"
        Write-TestFile (Join-Path $finishedRoot 'install_manifest.txt') 'easy_tunnel.exe'
        Assert-Fails { Remove-EasyTunnelFiles $finishedRoot }
        Assert-True ([IO.File]::Exists((Join-Path $finishedRoot 'easy_tunnel.exe'))) 'Interrupted finalization removed application files'
        Assert-True ([IO.File]::Exists($finished)) 'Finalization evidence was lost'
        Write-Output "PASS unfinished $phase cleanup prevents uninstall"
    }

    $backupRoot = Join-Path $testRoot 'Recovery materials'
    Write-TestFile (Join-Path $backupRoot 'easy_tunnel.exe')
    Write-TestFile (Join-Path $backupRoot 'data\config.json.bak') 'user-backup'
    Write-TestFile (Join-Path $backupRoot 'install_integrity.txt') 'integrity'
    [IO.File]::WriteAllLines((Join-Path $backupRoot 'install_manifest.txt'), @('easy_tunnel.exe','data\config.json.bak'), (New-Object Text.UTF8Encoding($true)))
    Remove-EasyTunnelFiles $backupRoot
    Assert-True ([IO.File]::ReadAllText((Join-Path $backupRoot 'data\config.json.bak')) -eq 'user-backup') 'Recovery material was removed'
    Assert-True (-not [IO.File]::Exists((Join-Path $backupRoot 'install_integrity.txt'))) 'Managed integrity metadata remained'
    Write-Output 'PASS recovery backups survive manifest cleanup'

    $compiler = Join-Path ([Environment]::GetFolderPath('Windows')) 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    $testExecutable = Join-Path $testRoot 'InstallerSafetyTest.exe'
    $compilerArguments = @(
        '/nologo', '/target:exe', '/optimize+', '/codepage:65001',
        '/main:EasyTunnelInstaller.InstallerSafetyTest',
        '/r:System.dll', '/r:System.Windows.Forms.dll', '/r:System.Drawing.dll',
        '/r:System.IO.Compression.dll', '/r:System.IO.Compression.FileSystem.dll', '/r:System.Xml.dll', '/r:System.Web.Extensions.dll',
        "/resource:$maintenanceScript,Uninstall.ps1", "/out:$testExecutable",
        (Join-Path $installerDirectory 'Setup.cs'), (Join-Path $installerDirectory 'InstallTransaction.cs'),
        (Join-Path $installerDirectory 'UninstallGui.cs'), (Join-Path $PSScriptRoot 'InstallerSafetyTest.cs')
    )
    & $compiler $compilerArguments
    Assert-True ($LASTEXITCODE -eq 0) 'C# installer regression compilation failed'
    & $testExecutable
    Assert-True ($LASTEXITCODE -eq 0) 'C# uninstaller generation regression failed'
    Write-Output 'PASS installer safety suite (12 cases)'

    $guiExe = Join-Path $testRoot 'UninstallGui.exe'
    $guiCompilerArgs = @(
        '/nologo', '/target:winexe', '/optimize+', '/codepage:65001',
        "/resource:$maintenanceScript,Uninstall.ps1", "/out:$guiExe",
        '/r:System.dll', '/r:System.Windows.Forms.dll', '/r:System.Drawing.dll',
        (Join-Path $installerDirectory 'UninstallGui.cs')
    )
    & $compiler $guiCompilerArgs
    Assert-True ($LASTEXITCODE -eq 0) 'UninstallGui compilation failed'
    $peBytes = [IO.File]::ReadAllBytes($guiExe)
    $lfanew = [BitConverter]::ToInt32($peBytes, 60)
    $subsystem = [BitConverter]::ToUInt16($peBytes, $lfanew + 24 + 68)
    Assert-True ($subsystem -eq 2) "GUI uninstaller PE subsystem must be WINDOWS_GUI (2), got $subsystem"
    Write-Output 'PASS GUI uninstaller is a native GUI-subsystem binary (no console)'

    $e2eRoot = Join-Path $testRoot 'GuiUninstallE2E'
    $e2eApp = Join-Path $e2eRoot 'app'
    $null = [IO.Directory]::CreateDirectory((Join-Path $e2eApp 'data'))
    [IO.File]::WriteAllText((Join-Path $e2eApp 'easy_tunnel.exe'), 'fixture-program')
    [IO.File]::WriteAllText((Join-Path $e2eApp 'Uninstall.cmd'), 'fixture-cmd')
    [IO.File]::WriteAllText((Join-Path $e2eApp 'data\config.json'), 'user-config-must-survive')
    [IO.File]::WriteAllLines((Join-Path $e2eApp 'install_manifest.txt'), @('easy_tunnel.exe'), (New-Object Text.UTF8Encoding($true)))
    Copy-Item -LiteralPath $guiExe -Destination (Join-Path $e2eApp 'Uninstall.exe')

    $workersBefore = @(Get-ChildItem $temporaryRoot -Directory -Filter 'EasyTunnel-Uninstall-*' -ErrorAction SilentlyContinue).Count
    $guiProcess = Start-Process -FilePath (Join-Path $e2eApp 'Uninstall.exe') -ArgumentList '/S' -WorkingDirectory $e2eRoot -PassThru
    Assert-True ($guiProcess.WaitForExit(20000)) 'UninstallGui entry process did not exit in 20s'
    Assert-True ($guiProcess.ExitCode -eq 0) "UninstallGui entry returned $($guiProcess.ExitCode)"

    $e2eDeadline = [DateTime]::UtcNow.AddSeconds(60)
    while ([DateTime]::UtcNow -lt $e2eDeadline) {
        $mainGone = -not [IO.File]::Exists((Join-Path $e2eApp 'easy_tunnel.exe'))
        $guiGone = -not [IO.File]::Exists((Join-Path $e2eApp 'Uninstall.exe'))
        if ($mainGone -and $guiGone) { break }
        Start-Sleep -Milliseconds 300
    }
    Assert-True (-not [IO.File]::Exists((Join-Path $e2eApp 'easy_tunnel.exe'))) 'UninstallGui worker failed to remove program executable'
    Assert-True (-not [IO.File]::Exists((Join-Path $e2eApp 'Uninstall.exe'))) 'UninstallGui worker failed to remove installed Uninstall.exe'
    Assert-True ([IO.File]::Exists((Join-Path $e2eApp 'data\config.json'))) 'UninstallGui worker removed user configuration'

    $cleanDeadline = [DateTime]::UtcNow.AddSeconds(20)
    $workersAfter = $workersBefore
    while ([DateTime]::UtcNow -lt $cleanDeadline) {
        $workersAfter = @(Get-ChildItem $temporaryRoot -Directory -Filter 'EasyTunnel-Uninstall-*' -ErrorAction SilentlyContinue).Count
        if ($workersAfter -le $workersBefore) { break }
        Start-Sleep -Milliseconds 500
    }
    Assert-True ($workersAfter -le $workersBefore) "UninstallGui leaked temp worker folders (before=$workersBefore after=$workersAfter)"

    $realUninstall = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\EasyTunnel' -ErrorAction SilentlyContinue
    if ($realUninstall -and $realUninstall.InstallLocation) {
        Assert-True (-not [string]::Equals([IO.Path]::GetFullPath($realUninstall.InstallLocation).TrimEnd([char[]]'\/'), [IO.Path]::GetFullPath($e2eApp), [StringComparison]::OrdinalIgnoreCase)) 'Real uninstall registration was altered'
    }
    Write-Output 'PASS real UninstallGui.exe /S end-to-end silent uninstall without popup or leftover temp'

}
finally {
    if ($testRoot.StartsWith($temporaryRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($testRoot).StartsWith('EasyTunnel-InstallerTests-')) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force
    }
}
