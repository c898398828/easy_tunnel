param(
    [string]$Version,
    [string]$ReleaseDirectory,
    [string]$OutputDirectory
)
$ErrorActionPreference = 'Stop'
$scriptDir = [IO.Path]::GetFullPath($PSScriptRoot)
$projectDir = [IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
$pubspecPath = Join-Path $projectDir 'app\pubspec.yaml'
$pubspecVersion = $null
if ([IO.File]::Exists($pubspecPath)) {
    $match = [regex]::Match([IO.File]::ReadAllText($pubspecPath), '(?m)^version:\s*([^\s]+)\s*$')
    if ($match.Success) { $pubspecVersion = $match.Groups[1].Value }
}
if ([string]::IsNullOrWhiteSpace($Version)) {
    if (-not $pubspecVersion) { throw 'Application version could not be read from pubspec.yaml. Pass -Version explicitly.' }
    $Version = $pubspecVersion.Split('+')[0]
}
if ($Version -notmatch '^[0-9]+\.[0-9]+\.[0-9]+(?:-(?:rc|beta)\.(?:0|[1-9][0-9]*))?$') { throw "Unsupported installer version: $Version" }
if ($pubspecVersion -and $pubspecVersion.Split('+')[0] -ne $Version) { throw 'Installer version differs from the application version.' }
$numericVersion = ($Version -split '-')[0]
$buildNumber = if ($pubspecVersion -and $pubspecVersion -match '\+([0-9]+)$') { [int]$Matches[1] } else { 0 }
$fileVersion = "$numericVersion.$buildNumber"
$flutterFileVersion = "$numericVersion+$buildNumber"
if ([string]::IsNullOrWhiteSpace($ReleaseDirectory)) { $ReleaseDirectory = Join-Path $projectDir 'app\build\windows\x64\runner\Release' }
if ([string]::IsNullOrWhiteSpace($OutputDirectory)) { $OutputDirectory = Join-Path $projectDir 'dist' }
$releaseDir = [IO.Path]::GetFullPath($ReleaseDirectory)
$distDir = [IO.Path]::GetFullPath($OutputDirectory)
$null = [IO.Directory]::CreateDirectory($distDir)
$stageRoot = [IO.Path]::GetFullPath((Join-Path $distDir ('.easy_tunnel_build_' + [Guid]::NewGuid().ToString('N'))))
$distPrefix = $distDir.TrimEnd([char[]]'\/') + [IO.Path]::DirectorySeparatorChar
if (-not $stageRoot.StartsWith($distPrefix, [StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetFileName($stageRoot) -notmatch '^\.easy_tunnel_build_[0-9a-f]{32}$') { throw 'Build staging directory is outside the output directory.' }
$stageDir = Join-Path $stageRoot 'payload'
$zipPath = Join-Path $stageRoot 'app_package.zip'
$iconPath = Join-Path $projectDir 'app\assets\tray_icon.ico'
$logoPath = Join-Path $projectDir 'app\assets\logo.png'
$csc = Join-Path ([Environment]::GetFolderPath('Windows')) 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$appVersion = $Version
$outExe = Join-Path $distDir "EasyTunnel-Setup-v$Version.exe"
$temporaryExe = Join-Path $stageRoot 'Setup.exe'
$manifestPath = Join-Path $stageRoot 'package_manifest.txt'
$versionPath = Join-Path $stageRoot 'package_version.txt'
$versionSource = Join-Path $stageRoot 'BuildVersion.cs'
$selfCheckSource = Join-Path $stageRoot 'StartupSelfCheck.cs'
$selfCheckExecutable = Join-Path $stageRoot 'StartupSelfCheck.exe'
$uninstallerPath = Join-Path $stageRoot 'Uninstall.exe'
$selfCheckManifest = Join-Path $stageRoot 'startup_files.txt'
$snapshotPath = Join-Path $releaseDir 'data\app.so'
$assetsPath = Join-Path $releaseDir 'data\flutter_assets'
$preserveRecovery = $false

try {
$requiredFiles = @('easy_tunnel.exe', 'flutter_windows.dll', 'data\app.so', 'data\icudtl.dat')
foreach ($relative in $requiredFiles) {
    $source = Join-Path $releaseDir $relative
    if (-not [IO.File]::Exists($source) -or (Get-Item -LiteralPath $source).Length -eq 0) { throw "Required release artifact is missing or empty: $source" }
}
if (-not [IO.Directory]::Exists($assetsPath)) { throw 'The release bundle has no Flutter assets.' }
$exeVersionInfo = [Diagnostics.FileVersionInfo]::GetVersionInfo((Join-Path $releaseDir 'easy_tunnel.exe'))
$actualFileVersion = "$($exeVersionInfo.FileMajorPart).$($exeVersionInfo.FileMinorPart).$($exeVersionInfo.FileBuildPart).$($exeVersionInfo.FilePrivatePart)"
if ($actualFileVersion -ne $fileVersion -or $exeVersionInfo.FileVersion -notin @($pubspecVersion, $fileVersion, $flutterFileVersion)) { throw "Release executable version differs from expected $fileVersion (got $actualFileVersion)." }
$assetDirectories = New-Object 'System.Collections.Generic.Stack[string]'
$assetDirectories.Push($assetsPath)
$nonemptyAssets = 0
while ($assetDirectories.Count -gt 0) {
    $directory = $assetDirectories.Pop()
    if ((Get-Item -LiteralPath $directory -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Flutter asset directory is a reparse point.' }
    foreach ($entry in Get-ChildItem -LiteralPath $directory -Force) {
        if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Flutter asset path is a reparse point.' }
        if ($entry.PSIsContainer) { $assetDirectories.Push($entry.FullName) }
        elseif ($entry.Length -gt 0) { $nonemptyAssets++ }
    }
}
if ($nonemptyAssets -eq 0) { throw 'Flutter release assets are empty.' }

Write-Host "Packing Windows Release v$Version..." -ForegroundColor Yellow
$null = [IO.Directory]::CreateDirectory((Join-Path $stageDir 'data'))
Copy-Item -LiteralPath (Join-Path $releaseDir 'easy_tunnel.exe') -Destination $stageDir
foreach ($file in Get-ChildItem -LiteralPath $releaseDir -File -Filter '*.dll' -Force) {
    if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Release DLL is a reparse point.' }
    Copy-Item -LiteralPath $file.FullName -Destination $stageDir
}
Copy-Item -LiteralPath $snapshotPath -Destination (Join-Path $stageDir 'data\app.so')
Copy-Item -LiteralPath (Join-Path $releaseDir 'data\icudtl.dat') -Destination (Join-Path $stageDir 'data\icudtl.dat')
Copy-Item -LiteralPath $assetsPath -Destination (Join-Path $stageDir 'data') -Recurse -Force
$forbiddenPatterns = @('config.json','usage_history.json','config.json.present','usage_history.json.present','device.json','state.xml','*.token','*.local.json','tunnel.conf','*.pid','*.tmp','*.bak','extracted_icon.png')
foreach ($pattern in $forbiddenPatterns) {
    if (Get-ChildItem -LiteralPath $stageDir -Recurse -File -Force -Filter $pattern) { throw "Forbidden runtime artifact in release assets: $pattern" }
}

$files = @(Get-ChildItem -LiteralPath $stageDir -Recurse -File -Force | Sort-Object FullName)
[IO.File]::WriteAllLines($selfCheckManifest, @($files | ForEach-Object {
    $_.FullName.Substring($stageDir.Length + 1).Replace('\', '/')
}), (New-Object Text.UTF8Encoding($false)))
$selfCheckProgram = @'
using System;
using System.IO;
using EasyTunnelInstaller;

internal static class StartupSelfCheck
{
    private static int Main(string[] arguments)
    {
        if (arguments.Length != 4) return 2;
        try
        {
            InstallerTransaction.ValidateApplicationStartup(arguments[0], arguments[1], arguments[2],
                File.ReadAllLines(arguments[3]));
            return 0;
        }
        catch (Exception error)
        {
            Console.Error.WriteLine(error.Message);
            return 1;
        }
    }
}
'@
[IO.File]::WriteAllText($selfCheckSource, $selfCheckProgram, (New-Object Text.UTF8Encoding($false)))
$selfCheckCompilerArguments = @(
    '/nologo', '/target:exe', '/optimize+', '/codepage:65001', '/main:StartupSelfCheck',
    '/r:System.dll', '/r:System.IO.Compression.dll', '/r:System.IO.Compression.FileSystem.dll',
    '/r:System.Xml.dll', '/r:System.Web.Extensions.dll', "/out:$selfCheckExecutable",
    (Join-Path $scriptDir 'InstallTransaction.cs'), $selfCheckSource
)
& $csc $selfCheckCompilerArguments
if ($LASTEXITCODE -ne 0 -or -not [IO.File]::Exists($selfCheckExecutable)) { throw 'Application self-check verifier compilation failed.' }
& $selfCheckExecutable $stageDir $Version ($buildNumber.ToString([Globalization.CultureInfo]::InvariantCulture)) $selfCheckManifest
if ($LASTEXITCODE -ne 0) { throw 'Release application self-check failed.' }

$manifest = @($files | ForEach-Object {
    $_.FullName.Substring($stageDir.Length + 1).Replace('\', '/') + [char]9 +
    $_.Length.ToString([Globalization.CultureInfo]::InvariantCulture) + [char]9 +
    (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
})
[IO.File]::WriteAllLines($manifestPath, $manifest, (New-Object Text.UTF8Encoding($false)))
[IO.File]::WriteAllText($versionPath, $Version, (New-Object Text.UTF8Encoding($false)))
$versionLines = @(
    'using System.Reflection;',
    ('[assembly: AssemblyVersion("' + $numericVersion + '.0")]'),
    ('[assembly: AssemblyFileVersion("' + $fileVersion + '")]'),
    ('[assembly: AssemblyInformationalVersion("' + $Version + '")]')
)
[IO.File]::WriteAllLines($versionSource, $versionLines, (New-Object Text.UTF8Encoding($false)))

$uninstallerCompilerArguments = @(
    '/nologo', '/target:winexe', '/optimize+', '/codepage:65001',
    "/win32icon:$iconPath", "/resource:$scriptDir\Uninstall.ps1,Uninstall.ps1",
    '/r:System.dll', '/r:System.Windows.Forms.dll', '/r:System.Drawing.dll',
    "/out:$uninstallerPath",
    (Join-Path $scriptDir 'UninstallGui.cs'), $versionSource
)
& $csc $uninstallerCompilerArguments
if ($LASTEXITCODE -ne 0 -or -not [IO.File]::Exists($uninstallerPath)) { throw 'GUI uninstaller compilation failed.' }

Add-Type -AssemblyName System.IO.Compression
$zipStream = [IO.File]::Open($zipPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
try {
    $archive = New-Object IO.Compression.ZipArchive($zipStream, [IO.Compression.ZipArchiveMode]::Create, $true)
    try {
        foreach ($file in $files) {
            $relative = $file.FullName.Substring($stageDir.Length + 1).Replace('\','/')
            $entry = $archive.CreateEntry($relative, [IO.Compression.CompressionLevel]::Optimal)
            $input = $file.OpenRead()
            $output = $entry.Open()
            try { $input.CopyTo($output) }
            finally { $input.Dispose(); $output.Dispose() }
        }
    } finally { $archive.Dispose() }
    $zipStream.Flush($true)
} finally { $zipStream.Dispose() }
$compilerArguments = @(
    '/nologo', '/target:winexe', '/optimize+', '/codepage:65001',
    "/win32icon:$iconPath",
    "/resource:$zipPath,app_package.zip", "/resource:$manifestPath,package_manifest.txt",
    "/resource:$versionPath,package_version.txt", "/resource:$logoPath,app_logo.png",
    "/resource:$scriptDir\Uninstall.ps1,Uninstall.ps1",
    "/resource:$uninstallerPath,Uninstall.exe",
    '/r:System.dll', '/r:System.Windows.Forms.dll', '/r:System.Drawing.dll',
    '/r:System.IO.Compression.dll', '/r:System.IO.Compression.FileSystem.dll', '/r:System.Xml.dll', '/r:System.Web.Extensions.dll',
    "/out:$temporaryExe",
    (Join-Path $scriptDir 'Setup.cs'), (Join-Path $scriptDir 'InstallTransaction.cs'), $versionSource
)
& $csc $compilerArguments
if ($LASTEXITCODE -ne 0) { throw "C# compilation failed with exit code $LASTEXITCODE." }

if (-not [IO.File]::Exists($temporaryExe)) { throw 'C# compiler did not produce an installer.' }
$assembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($temporaryExe))
$resource = $assembly.GetManifestResourceStream('app_package.zip')
if ($null -eq $resource) { throw 'Compiled installer payload is missing.' }
Add-Type -AssemblyName System.IO.Compression
$archive = New-Object IO.Compression.ZipArchive($resource, [IO.Compression.ZipArchiveMode]::Read)
try {
    if ($archive.Entries.Count -ne $files.Count) { throw 'Compiled installer payload file set differs from its Release input.' }
    foreach ($entry in $archive.Entries) {
        $source = Join-Path $stageDir $entry.FullName.Replace('/', '\')
        if (-not [IO.File]::Exists($source) -or $entry.Length -ne (Get-Item -LiteralPath $source).Length) { throw 'Compiled installer payload length differs from its Release input.' }
        $algorithm = [Security.Cryptography.SHA256]::Create()
        $stream = $entry.Open()
        try { $actual = ([BitConverter]::ToString($algorithm.ComputeHash($stream))).Replace('-', '').ToLowerInvariant() }
        finally { $stream.Dispose(); $algorithm.Dispose() }
        if ($actual -ne (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLowerInvariant()) { throw 'Compiled installer payload hash differs from its Release input.' }
    }
} finally { $archive.Dispose(); $resource.Dispose() }
$versionReader = New-Object IO.StreamReader($assembly.GetManifestResourceStream('package_version.txt'))
try { if ($versionReader.ReadToEnd() -ne $Version) { throw 'Compiled installer version differs from its inputs.' } }
finally { $versionReader.Dispose() }
$hash = (Get-FileHash -LiteralPath $temporaryExe -Algorithm SHA256).Hash.ToLowerInvariant()
$sums = Join-Path $distDir 'SHA256SUMS.txt'
$stagedSums = Join-Path $stageRoot 'SHA256SUMS.txt'
[IO.File]::WriteAllText($stagedSums, "$hash *$([IO.Path]::GetFileName($outExe))" + [Environment]::NewLine, (New-Object Text.UTF8Encoding($false)))
$pathHash = [Security.Cryptography.SHA256]::Create()
try { $mutexDigest = ([BitConverter]::ToString($pathHash.ComputeHash([Text.Encoding]::UTF8.GetBytes($outExe.ToLowerInvariant())))).Replace('-', '') }
finally { $pathHash.Dispose() }
$outputMutex = [Threading.Mutex]::new($false, ('Local\EasyTunnelBuild_' + $mutexDigest))
$heldOutputMutex = $false
$installerReplaced = $false
$previousInstaller = Join-Path $stageRoot 'previous-installer.exe'
try {
    try { $heldOutputMutex = $outputMutex.WaitOne(30000) }
    catch [Threading.AbandonedMutexException] { $heldOutputMutex = $true }
    if (-not $heldOutputMutex) { throw 'Another build is updating the installer outputs.' }
    foreach ($target in @($outExe, $sums)) {
        if ([IO.Directory]::Exists($target)) { throw 'A directory occupies an installer output file.' }
        if ([IO.File]::Exists($target)) {
            $preflight = [IO.File]::Open($target, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            $preflight.Dispose()
        }
    }
    if ([IO.File]::Exists($outExe)) { [IO.File]::Replace($temporaryExe, $outExe, $previousInstaller) }
    else { [IO.File]::Move($temporaryExe, $outExe) }
    $installerReplaced = $true
    if ([IO.File]::Exists($sums)) { [IO.File]::Replace($stagedSums, $sums, (Join-Path $stageRoot 'previous-sums.txt')) }
    else { [IO.File]::Move($stagedSums, $sums) }
} catch {
    if ($installerReplaced) {
        try {
            if ([IO.File]::Exists($previousInstaller)) { [IO.File]::Replace($previousInstaller, $outExe, [NullString]::Value) }
            else { [IO.File]::Delete($outExe) }
        } catch {
            $preserveRecovery = $true
            throw "Installer output rollback failed. Recovery files are in $stageRoot."
        }
    }
    throw
} finally {
    if ($heldOutputMutex) { $outputMutex.ReleaseMutex() }
    $outputMutex.Dispose()
}
Write-Output ([pscustomobject]@{ Installer = $outExe; Version = $Version; Size = (Get-Item -LiteralPath $outExe).Length; SHA256 = $hash })

} finally {
    if (-not $preserveRecovery -and $stageRoot.StartsWith($distPrefix, [StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($stageRoot) -match '^\.easy_tunnel_build_[0-9a-f]{32}$') {
        for ($attempt = 0; $attempt -lt 20 -and [IO.Directory]::Exists($stageRoot); $attempt++) {
            try { Remove-Item -LiteralPath $stageRoot -Recurse -Force -ErrorAction Stop }
            catch { Start-Sleep -Milliseconds 250 }
        }
    }
}
exit 0
