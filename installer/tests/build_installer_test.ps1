$ErrorActionPreference = 'Stop'
$installerDirectory = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$projectDirectory = [IO.Path]::GetFullPath((Join-Path $installerDirectory '..'))
$builderScript = Join-Path $installerDirectory 'build_installer.ps1'
$temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([char[]]'\/')
$testRoot = [IO.Path]::GetFullPath((Join-Path $temporaryRoot ('EasyTunnel-BuildTests-' + [Guid]::NewGuid().ToString('N'))))
$script:passed = 0
$script:failed = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Write-TestFile {
    param([string]$Path, [AllowEmptyString()][string]$Content = 'fixture')
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    [IO.File]::WriteAllText($Path, $Content)
}

function New-RunnerFixture {
    param([string]$Name, [string]$Body, [string]$FileVersion = '1.2.1.5', [string]$FileVersionString = '')
    $source = @'
using System;
using System.IO;
using System.Reflection;
using System.Threading;

[assembly: AssemblyFileVersion("FILE_VERSION")]
public static class Runner
{
    private static int Main(string[] arguments)
    {
        if (Array.IndexOf(arguments, "--installer-self-check") < 0) return 2;
        FIXTURE_BODY
    }
}
'@
    $path = Join-Path $testRoot ("Runner-" + $Name + '.cs')
    Write-TestFile $path ($source.Replace('FILE_VERSION', $FileVersion).Replace('FIXTURE_BODY', $Body))
    & $compiler /nologo /target:winexe ("/out:" + (Join-Path $testRoot ("runner-" + $Name + '.exe'))) $path
    Assert-True ($LASTEXITCODE -eq 0) "Fixture runner compilation failed: $Name"
    if ($FileVersionString) {
        $exePath = Join-Path $testRoot ("runner-" + $Name + '.exe')
        $bytes = [IO.File]::ReadAllBytes($exePath)
        $from = [Text.Encoding]::Unicode.GetBytes($FileVersion)
        $to = [Text.Encoding]::Unicode.GetBytes($FileVersionString)
        Assert-True ($from.Length -eq $to.Length) 'FileVersionString patch must preserve byte length'
        $replaced = 0
        for ($i = 0; $i -le $bytes.Length - $from.Length; $i++) {
            $match = $true
            for ($j = 0; $j -lt $from.Length; $j++) { if ($bytes[$i + $j] -ne $from[$j]) { $match = $false; break } }
            if ($match) {
                for ($j = 0; $j -lt $to.Length; $j++) { $bytes[$i + $j] = $to[$j] }
                $replaced++
                $i += $from.Length - 1
            }
        }
        Assert-True ($replaced -gt 0) 'FileVersion string pattern not found in fixture exe'
        [IO.File]::WriteAllBytes($exePath, $bytes)
    }
}

function New-BuildFixture {
    param(
        [string]$Name,
        [int]$FlutterExitCode = 0,
        [string]$Runner = 'rc1',
        [switch]$MissingSnapshot,
        [switch]$MissingAssets,
        [AllowEmptyString()][string]$Snapshot = 'release-snapshot'
    )
    $root = Join-Path $testRoot $Name
    $installer = Join-Path $root 'installer'
    $release = Join-Path $root 'app\build\windows\x64\runner\Release'
    $toolsDirectory = Join-Path $root 'mock-tools'
    $setup = Join-Path $root 'dist\EasyTunnel-Setup-v1.2.1-rc.1.exe'
    $null = [IO.Directory]::CreateDirectory($installer)
    Copy-Item -LiteralPath $builderScript -Destination (Join-Path $installer 'build_installer.ps1')
    Copy-Item -LiteralPath (Join-Path $installerDirectory 'InstallTransaction.cs') -Destination (Join-Path $installer 'InstallTransaction.cs')
    Copy-Item -LiteralPath (Join-Path $installerDirectory 'UninstallGui.cs') -Destination (Join-Path $installer 'UninstallGui.cs')
    Write-TestFile (Join-Path $installer 'Setup.cs') 'public static class Program { public static void Main() {} }'
    Write-TestFile (Join-Path $installer 'Uninstall.ps1') 'Write-Output "fixture"'
    Write-TestFile (Join-Path $root 'app\pubspec.yaml') ('version: 1.2.1-rc.1+5' + [Environment]::NewLine)
    Write-TestFile (Join-Path $release 'flutter_windows.dll')
    Copy-Item -LiteralPath (Join-Path $testRoot ("runner-" + $Runner + '.exe')) -Destination (Join-Path $release 'easy_tunnel.exe')
    Write-TestFile (Join-Path $release 'data\icudtl.dat')
    if (-not $MissingSnapshot) { Write-TestFile (Join-Path $release 'data\app.so') $Snapshot }
    if (-not $MissingAssets) { Write-TestFile (Join-Path $release 'data\flutter_assets\asset.txt') 'release-asset' }
    Write-TestFile (Join-Path $release 'data\config.json') 'private-token'
    Write-TestFile (Join-Path $release 'data\config.json.present') 'presence'
    Write-TestFile (Join-Path $release 'data\device.json') 'private-device'
    Write-TestFile $setup 'old-installer'
    $checksums = Join-Path $root 'dist\SHA256SUMS.txt'
    Write-TestFile $checksums 'old-checksum'
    if (-not $MissingSnapshot) {
        Write-TestFile (Join-Path $root 'app\build\windows\app.so') $Snapshot
    }
    if (-not $MissingAssets) {
        Write-TestFile (Join-Path $root 'app\build\flutter_assets\asset.txt') 'assembled-asset'
    }
    Write-TestFile (Join-Path $toolsDirectory 'flutter.bat') "@echo off`r`necho mock Flutter assemble`r`nexit /b $FlutterExitCode`r`n"
    $assets = Join-Path $root 'app\assets'
    $null = [IO.Directory]::CreateDirectory($assets)
    foreach ($asset in @('tray_icon.ico', 'logo.png')) {
        Copy-Item -LiteralPath (Join-Path $projectDirectory ('app\assets\' + $asset)) -Destination (Join-Path $assets $asset)
    }
    return [pscustomobject]@{
        Root = $root
        Builder = Join-Path $installer 'build_installer.ps1'
        Release = $release
        Tools = $toolsDirectory
        Setup = $setup
        Checksums = $checksums
    }
}

function Invoke-BuildFixture {
    param($Fixture, [string[]]$ExtraArguments = @())
    $originalPath = $env:PATH
    $originalErrorAction = $ErrorActionPreference
    $timer = [Diagnostics.Stopwatch]::StartNew()
    try {
        $env:PATH = $Fixture.Tools + [IO.Path]::PathSeparator + $originalPath
        $ErrorActionPreference = 'Continue'
        $output = @(& (Join-Path $PSHOME 'powershell.exe') -NoProfile -ExecutionPolicy Bypass -File $Fixture.Builder $ExtraArguments 2>&1)
        $exitCode = $LASTEXITCODE
    }
    finally {
        $timer.Stop()
        $env:PATH = $originalPath
        $ErrorActionPreference = $originalErrorAction
    }
    return [pscustomobject]@{
        ExitCode = $exitCode
        Output = ($output | Out-String)
        ElapsedSeconds = $timer.Elapsed.TotalSeconds
    }
}

function Invoke-TestCase {
    param([string]$Name, [scriptblock]$Action)
    try {
        & $Action
        $script:passed++
        Write-Output "PASS $Name"
    }
    catch {
        $script:failed++
        Write-Output "FAIL ${Name}: $_"
    }
}

Assert-True ($testRoot.StartsWith($temporaryRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) 'Invalid test fixture root'
$null = [IO.Directory]::CreateDirectory($testRoot)

try {
    $compiler = Join-Path ([Environment]::GetFolderPath('Windows')) 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    $validIdentity = 'Console.WriteLine("{\"version\":\"1.2.1-rc.1\",\"buildNumber\":\"5\"}");'
    $runnerBodies = [ordered]@{
        rc1 = $validIdentity + ' return 0;'
        rc0 = 'Console.WriteLine("{\"version\":\"1.2.1-rc.0\",\"buildNumber\":\"5\"}"); return 0;'
        wrongBuild = 'Console.WriteLine("{\"version\":\"1.2.1-rc.1\",\"buildNumber\":\"4\"}"); return 0;'
        malformed = 'Console.WriteLine("{broken"); return 0;'
        missing = 'return 0;'
        missingField = 'Console.WriteLine("{\"version\":\"1.2.1-rc.1\"}"); return 0;'
        wrongType = 'Console.WriteLine("{\"version\":\"1.2.1-rc.1\",\"buildNumber\":5}"); return 0;'
        extraOutput = $validIdentity + ' Console.WriteLine("complete"); return 0;'
        largeOutput = 'Console.WriteLine(new string(''x'', 131072)); return 0;'
        largeError = 'Console.Error.WriteLine(new string(''x'', 131072)); ' + $validIdentity + ' return 0;'
        exitFailure = $validIdentity + ' return 1;'
        timeout = $validIdentity + ' Thread.Sleep(35000); return 0;'
        stderr = 'Console.Error.WriteLine(new string(''x'', 4096)); ' + $validIdentity + ' return 0;'
        isolation = @'
string root = AppDomain.CurrentDomain.BaseDirectory;
if (File.Exists(Path.Combine(root, "data", "config.json")) ||
    File.Exists(Path.Combine(root, "data", "config.json.present"))) return 3;
File.WriteAllText(Path.Combine(root, "data", "config.json"), "self-check-write");
File.WriteAllText(Path.Combine(root, "data", "usage_history.json"), "self-check-write");
File.WriteAllText(Path.Combine(root, "data", "config.json.present"), "self-check-write");
File.WriteAllText(Path.Combine(Environment.GetEnvironmentVariable("APPDATA"), "self-check-profile"), "self-check-write");
File.WriteAllText(Path.Combine(Environment.GetEnvironmentVariable("LOCALAPPDATA"), "self-check-profile"), "self-check-write");
Console.WriteLine("{\"version\":\"1.2.1-rc.1\",\"buildNumber\":\"5\"}");
return 0;
'@
    }
    foreach ($entry in $runnerBodies.GetEnumerator()) { New-RunnerFixture $entry.Key $entry.Value }
    New-RunnerFixture 'wrongNativeBuild' $runnerBodies.rc1 -FileVersion '1.2.1.4'
    New-RunnerFixture 'rc1FlutterWindowsString' $runnerBodies.rc1 -FileVersionString '1.2.1+5'

    Invoke-TestCase 'single release bundle is packaged without invoking Flutter' {
        $fixture = New-BuildFixture 'Failed assemble & stale output' -FlutterExitCode 37
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -eq 0) "Valid Release bundle failed: $($result.Output)"
        $sums = Join-Path $fixture.Root 'dist\SHA256SUMS.txt'
        $hash = (Get-FileHash -LiteralPath $fixture.Setup -Algorithm SHA256).Hash.ToLowerInvariant()
        Assert-True ([IO.File]::ReadAllText($sums).Trim() -ceq "$hash *EasyTunnel-Setup-v1.2.1-rc.1.exe") 'Wrong release checksum'
        Assert-True (-not $result.Output.Contains('mock Flutter assemble')) 'Builder invoked a second Flutter assemble'
        $hash = (Get-FileHash -LiteralPath $fixture.Setup -Algorithm SHA256).Hash.ToLowerInvariant()
        Assert-True ([IO.File]::ReadAllText($fixture.Checksums).Trim() -ceq ($hash + ' *' + [IO.Path]::GetFileName($fixture.Setup))) 'Installer and checksum output differ'
        Assert-True ([IO.File]::ReadAllText((Join-Path $fixture.Release 'data\app.so')) -eq 'release-snapshot') 'Builder changed the Release snapshot'
    }

    Invoke-TestCase 'Flutter Windows FileVersion base+build string is accepted for rc release' {
        $fixture = New-BuildFixture 'Flutter Windows version string' -Runner 'rc1FlutterWindowsString'
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -eq 0) "Flutter Windows FileVersion string was rejected: $($result.Output)"
        Assert-True (-not $result.Output.Contains('mock Flutter assemble')) 'Builder invoked a second Flutter assemble'
    }

    Invoke-TestCase 'missing release snapshot is rejected' {
        $fixture = New-BuildFixture 'Missing snapshot' -MissingSnapshot
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -ne 0) "Missing snapshot was packaged: $($result.Output)"
        Assert-True ([IO.File]::ReadAllText($fixture.Setup) -eq 'old-installer') 'Missing snapshot replaced the installer'
    }

    Invoke-TestCase 'empty release snapshot is rejected' {
        $fixture = New-BuildFixture 'Empty snapshot' -Snapshot ''
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -ne 0) "Empty snapshot was packaged: $($result.Output)"
        Assert-True ([IO.File]::ReadAllText($fixture.Setup) -eq 'old-installer') 'Empty snapshot replaced the existing installer'
    }

    Invoke-TestCase 'missing release assets are rejected' {
        $fixture = New-BuildFixture 'Missing assets' -MissingAssets
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -ne 0) "Missing assets were packaged: $($result.Output)"
        Assert-True ([IO.File]::ReadAllText((Join-Path $fixture.Release 'data\app.so')) -eq 'release-snapshot') 'Invalid assemble partially replaced the release bundle'
    }

    Invoke-TestCase 'empty release assets cannot reuse another snapshot' {
        $fixture = New-BuildFixture 'Empty assets' -MissingAssets
        $null = [IO.Directory]::CreateDirectory((Join-Path $fixture.Release 'data\flutter_assets\empty'))
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -ne 0) "Empty assets were accepted: $($result.Output)"
        Assert-True ([IO.File]::ReadAllText($fixture.Setup) -eq 'old-installer') 'Empty assets replaced the previous installer'
        Assert-True ([IO.File]::ReadAllText((Join-Path $fixture.Release 'data\app.so')) -eq 'release-snapshot') 'Empty assets replaced the previous snapshot'
    }

    Invoke-TestCase 'installer contains exactly the Release input assets' {
        $fixture = New-BuildFixture 'Deleted release asset'
        Write-TestFile (Join-Path $fixture.Root 'app\build\flutter_assets\removed.txt') 'deleted'
        Write-TestFile (Join-Path $fixture.Root 'app\build\flutter_assets\nested\obsolete.bin') 'deleted'
        Write-TestFile (Join-Path $fixture.Release 'data\flutter_assets\nested\current.bin') 'current'
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -eq 0) "Valid fresh assets failed: $($result.Output)"
        $assembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($fixture.Setup))
        $stream = $assembly.GetManifestResourceStream('app_package.zip')
        Add-Type -AssemblyName System.IO.Compression
        $archive = New-Object IO.Compression.ZipArchive($stream, [IO.Compression.ZipArchiveMode]::Read)
        try {
            $assets = @($archive.Entries | Where-Object { $_.Name } | ForEach-Object { $_.FullName.Replace('\', '/') } | Where-Object { $_ -like 'data/flutter_assets/*' } | Sort-Object)
            Assert-True (($assets -join ',') -eq 'data/flutter_assets/asset.txt,data/flutter_assets/nested/current.bin') "Unexpected asset set: $($assets -join ', ')"
            $entry = $archive.Entries | Where-Object { $_.FullName.Replace('\', '/') -eq 'data/flutter_assets/asset.txt' }
            $reader = New-Object IO.StreamReader($entry.Open())
            try { Assert-True ($reader.ReadToEnd() -eq 'release-asset') 'Packaged asset content is stale' }
            finally { $reader.Dispose() }
        }
        finally {
            $archive.Dispose()
            $stream.Dispose()
        }
    }

    Invoke-TestCase 'Release bundle is packaged without private runtime state' {
        $fixture = New-BuildFixture 'Cached successful assemble'
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -eq 0) "Successful assemble failed: $($result.Output)"
        Assert-True ([IO.File]::ReadAllText((Join-Path $fixture.Release 'data\app.so')) -eq 'release-snapshot') 'Snapshot source was changed'
        Assert-True ([IO.File]::ReadAllText((Join-Path $fixture.Release 'data\flutter_assets\asset.txt')) -eq 'release-asset') 'Asset source was changed'
        $assembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($fixture.Setup))
        $stream = $assembly.GetManifestResourceStream('app_package.zip')
        Assert-True ($null -ne $stream) 'Installer archive is missing'
        Add-Type -AssemblyName System.IO.Compression
        $archive = New-Object IO.Compression.ZipArchive($stream, [IO.Compression.ZipArchiveMode]::Read)
        try {
            $entries = @($archive.Entries | ForEach-Object { $_.FullName.Replace('\', '/') })
            Assert-True ($entries -contains 'data/app.so') 'Packaged snapshot is missing'
            Assert-True (-not ($entries -contains 'data/config.json')) 'Private credentials were packaged'
            Assert-True (-not ($entries -contains 'data/config.json.present')) 'Configuration presence was packaged'
            Assert-True (-not ($entries -contains 'data/flutter_assets/usage_history.json.present')) 'History presence was packaged'
            Assert-True (-not ($entries -contains 'data/device.json')) 'Private device identity was packaged'
            $snapshotEntry = $archive.Entries | Where-Object { $_.FullName.Replace('\', '/') -eq 'data/app.so' }
            $reader = New-Object IO.StreamReader($snapshotEntry.Open())
            try {
                Assert-True ($reader.ReadToEnd() -eq 'release-snapshot') 'Packaged snapshot is stale'
            }
            finally { $reader.Dispose() }
        }
        finally {
            $archive.Dispose()
            $stream.Dispose()
        }
    }

    Invoke-TestCase 'version disagreement preserves the previous installer' {
        $fixture = New-BuildFixture 'Version mismatch'
        $result = Invoke-BuildFixture $fixture -ExtraArguments @('-Version','1.2.2-rc.1')
        Assert-True ($result.ExitCode -ne 0) 'Version disagreement was accepted'
        Assert-True ([IO.File]::ReadAllText($fixture.Setup) -eq 'old-installer') 'Version disagreement replaced installer'
    }
    Invoke-TestCase 'data presence mixed into Flutter assets is rejected' {
        $fixture = New-BuildFixture 'Misplaced data presence'
        Write-TestFile (Join-Path $fixture.Release 'data\flutter_assets\usage_history.json.present') 'presence'
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -ne 0) 'Data presence in release assets was accepted'
        Assert-True ([IO.File]::ReadAllText($fixture.Setup) -eq 'old-installer') 'Invalid assets replaced installer'
    }
    Invoke-TestCase 'compiler failure preserves the previous installer' {
        $fixture = New-BuildFixture 'Compiler failure'
        Write-TestFile (Join-Path $fixture.Root 'installer\Setup.cs') 'invalid C# source'
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -ne 0) 'Compiler failure was accepted'
        Assert-True ([IO.File]::ReadAllText($fixture.Setup) -eq 'old-installer') 'Compiler failure replaced installer'
    }
    Invoke-TestCase 'explicit output directory preserves default outputs' {
        $fixture = New-BuildFixture 'Explicit output'
        $output = Join-Path $fixture.Root 'candidate output'
        $result = Invoke-BuildFixture $fixture -ExtraArguments @('-ReleaseDirectory',$fixture.Release,'-OutputDirectory',$output)
        Assert-True ($result.ExitCode -eq 0) $result.Output
        Assert-True ([IO.File]::Exists((Join-Path $output 'EasyTunnel-Setup-v1.2.1-rc.1.exe'))) 'Explicit output is missing'
        Assert-True ([IO.File]::ReadAllText($fixture.Setup) -eq 'old-installer') 'Explicit output changed default output'
    }
    Invoke-TestCase 'zero numbered prerelease is accepted' {
        $fixture = New-BuildFixture 'Prerelease zero' -Runner 'rc0'
        Write-TestFile (Join-Path $fixture.Root 'app\pubspec.yaml') ('version: 1.2.1-rc.0+5' + [Environment]::NewLine)
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -eq 0) $result.Output
        Assert-True ([IO.File]::Exists((Join-Path $fixture.Root 'dist\EasyTunnel-Setup-v1.2.1-rc.0.exe'))) 'Zero numbered prerelease output is missing'
    }

    $rejectedIdentities = [ordered]@{
        'stale RC.0 AOT cannot be packaged as RC.1' = 'rc0'
        'wrong Dart build number is rejected' = 'wrongBuild'
        'malformed self-check JSON is rejected' = 'malformed'
        'missing self-check output is rejected' = 'missing'
        'missing self-check field is rejected' = 'missingField'
        'wrong self-check field type is rejected' = 'wrongType'
        'additional self-check stdout is rejected' = 'extraOutput'
        'oversized self-check stdout is bounded and rejected' = 'largeOutput'
        'oversized self-check stderr is drained and rejected' = 'largeError'
        'failed self-check exit is rejected' = 'exitFailure'
        'wrong native build number is rejected' = 'wrongNativeBuild'
    }
    foreach ($entry in $rejectedIdentities.GetEnumerator()) {
        Invoke-TestCase $entry.Key {
            $fixture = New-BuildFixture ('Rejected identity ' + $entry.Value) -Runner $entry.Value
            $result = Invoke-BuildFixture $fixture
            Assert-True ($result.ExitCode -ne 0) "Invalid application identity was packaged: $($result.Output)"
            Assert-True ([IO.File]::ReadAllText($fixture.Setup) -eq 'old-installer') 'Self-check failure replaced the previous installer'
            Assert-True ([IO.File]::ReadAllText((Join-Path $fixture.Release 'data\app.so')) -eq 'release-snapshot') 'Self-check failure changed the Release snapshot'
            Assert-True (-not $result.Output.Contains('mock Flutter assemble')) 'Self-check failure invoked Flutter'
        }
    }

    Invoke-TestCase 'self-check reads stderr concurrently' {
        $fixture = New-BuildFixture 'Concurrent stderr' -Runner 'stderr'
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -eq 0) "Self-check with stderr failed: $($result.Output)"
        Assert-True ($result.ElapsedSeconds -lt 10) 'Self-check stderr delayed validation'
        Assert-True (-not $result.Output.Contains(('x' * 100))) 'Self-check echoed captured stderr'
    }

    Invoke-TestCase 'self-check startup and output share a 30-second budget' {
        $fixture = New-BuildFixture 'Self-check timeout' -Runner 'timeout'
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -ne 0) 'A hanging self-check was packaged'
        Assert-True ($result.ElapsedSeconds -lt 35) "Self-check exceeded the total waiting budget: $($result.ElapsedSeconds)"
        Assert-True ([IO.File]::ReadAllText($fixture.Setup) -eq 'old-installer') 'Self-check timeout replaced the previous installer'
    }

    Invoke-TestCase 'self-check protects Release data and user profile' {
        $fixture = New-BuildFixture 'Self-check isolation' -Runner 'isolation'
        $roaming = Join-Path $fixture.Root 'user-profile\roaming'
        $local = Join-Path $fixture.Root 'user-profile\local'
        Write-TestFile (Join-Path $roaming 'self-check-profile') 'user-profile'
        Write-TestFile (Join-Path $local 'self-check-profile') 'user-profile'
        $previousRoaming = $env:APPDATA
        $previousLocal = $env:LOCALAPPDATA
        try {
            $env:APPDATA = $roaming
            $env:LOCALAPPDATA = $local
            $result = Invoke-BuildFixture $fixture
        }
        finally {
            $env:APPDATA = $previousRoaming
            $env:LOCALAPPDATA = $previousLocal
        }
        Assert-True ($result.ExitCode -eq 0) "Isolated self-check failed: $($result.Output)"
        Assert-True ([IO.File]::ReadAllText((Join-Path $fixture.Release 'data\config.json')) -eq 'private-token') 'Self-check changed the Release configuration'
        Assert-True ([IO.File]::ReadAllText((Join-Path $fixture.Release 'data\config.json.present')) -eq 'presence') 'Self-check changed the Release presence record'
        Assert-True (-not [IO.File]::Exists((Join-Path $fixture.Release 'data\usage_history.json'))) 'Self-check created history in the Release bundle'
        Assert-True ([IO.File]::ReadAllText((Join-Path $roaming 'self-check-profile')) -eq 'user-profile') 'Self-check changed the roaming user profile'
        Assert-True ([IO.File]::ReadAllText((Join-Path $local 'self-check-profile')) -eq 'user-profile') 'Self-check changed the local user profile'
    }

    Invoke-TestCase 'locked checksum output preserves the previous installer and checksum' {
        $fixture = New-BuildFixture 'Locked checksum output'
        $held = [IO.File]::Open($fixture.Checksums, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
        try { $result = Invoke-BuildFixture $fixture }
        finally { $held.Dispose() }
        Assert-True ($result.ExitCode -ne 0) 'Locked checksum output was accepted'
        Assert-True ([IO.File]::ReadAllText($fixture.Setup) -eq 'old-installer') 'Checksum failure replaced the installer'
        Assert-True ([IO.File]::ReadAllText($fixture.Checksums) -eq 'old-checksum') 'Checksum failure changed the previous checksum'
    }

    Invoke-TestCase 'directory at checksum output preserves the previous installer' {
        $fixture = New-BuildFixture 'Directory checksum output'
        Remove-Item -LiteralPath $fixture.Checksums
        $null = [IO.Directory]::CreateDirectory($fixture.Checksums)
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -ne 0) 'Directory checksum output was accepted'
        Assert-True ([IO.File]::ReadAllText($fixture.Setup) -eq 'old-installer') 'Invalid checksum output replaced the installer'
        Assert-True ([IO.Directory]::Exists($fixture.Checksums)) 'Invalid checksum output was changed'
    }

    Assert-True ($script:failed -eq 0) "Installer build regressions: $script:passed passed, $script:failed failed"
    Write-Output "PASS installer build safety suite ($script:passed cases)"
}
finally {
    if ($testRoot.StartsWith($temporaryRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($testRoot).StartsWith('EasyTunnel-BuildTests-')) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force
    }
}
