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

function New-BuildFixture {
    param(
        [string]$Name,
        [int]$FlutterExitCode = 0,
        [switch]$MissingSnapshot,
        [switch]$MissingAssets,
        [AllowEmptyString()][string]$Snapshot = 'assembled-snapshot'
    )
    $root = Join-Path $testRoot $Name
    $installer = Join-Path $root 'installer'
    $release = Join-Path $root 'app\build\windows\x64\runner\Release'
    $toolsDirectory = Join-Path $root 'mock-tools'
    $setup = Join-Path $root 'dist\EasyTunnel-Setup-v1.2.0.exe'
    $null = [IO.Directory]::CreateDirectory($installer)
    Copy-Item -LiteralPath $builderScript -Destination (Join-Path $installer 'build_installer.ps1')
    Write-TestFile (Join-Path $installer 'Setup.cs') 'public static class Program { public static void Main() {} }'
    Write-TestFile (Join-Path $installer 'Uninstall.ps1') 'Write-Output "fixture"'
    Write-TestFile (Join-Path $release 'easy_tunnel.exe')
    Write-TestFile (Join-Path $release 'flutter_windows.dll')
    Write-TestFile (Join-Path $release 'data\icudtl.dat')
    Write-TestFile (Join-Path $release 'data\app.so') 'release-snapshot'
    Write-TestFile (Join-Path $release 'data\flutter_assets\asset.txt') 'release-asset'
    Write-TestFile (Join-Path $release 'data\config.json') 'private-token'
    Write-TestFile (Join-Path $release 'data\device.json') 'private-device'
    Write-TestFile $setup 'old-installer'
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
    }
}

function Invoke-BuildFixture {
    param($Fixture)
    $originalPath = $env:PATH
    $originalErrorAction = $ErrorActionPreference
    try {
        $env:PATH = $Fixture.Tools + [IO.Path]::PathSeparator + $originalPath
        $ErrorActionPreference = 'Continue'
        $output = @(& (Join-Path $PSHOME 'powershell.exe') -NoProfile -ExecutionPolicy Bypass -File $Fixture.Builder 2>&1)
        $exitCode = $LASTEXITCODE
    }
    finally {
        $env:PATH = $originalPath
        $ErrorActionPreference = $originalErrorAction
    }
    return [pscustomobject]@{
        ExitCode = $exitCode
        Output = ($output | Out-String)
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
    Invoke-TestCase 'failed Flutter assemble preserves old installer and release bundle' {
        $fixture = New-BuildFixture 'Failed assemble & stale output' -FlutterExitCode 37
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -ne 0) "Failed Flutter assemble reported success: $($result.Output)"
        Assert-True ($result.Output.Contains('exit code 37')) "Flutter failure reason was lost: $($result.Output)"
        Assert-True ([IO.File]::ReadAllText($fixture.Setup) -eq 'old-installer') 'Failed assemble replaced the existing installer'
        Assert-True ([IO.File]::ReadAllText((Join-Path $fixture.Release 'data\app.so')) -eq 'release-snapshot') 'Failed assemble copied a stale snapshot'
    }

    Invoke-TestCase 'successful command without snapshot is rejected' {
        $fixture = New-BuildFixture 'Missing snapshot' -MissingSnapshot
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -ne 0) "Missing snapshot was packaged: $($result.Output)"
        Assert-True ([IO.File]::ReadAllText($fixture.Setup) -eq 'old-installer') 'Missing snapshot replaced the installer'
    }

    Invoke-TestCase 'empty assembled snapshot is rejected' {
        $fixture = New-BuildFixture 'Empty snapshot' -Snapshot ''
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -ne 0) "Empty snapshot was packaged: $($result.Output)"
        Assert-True ([IO.File]::ReadAllText((Join-Path $fixture.Release 'data\app.so')) -eq 'release-snapshot') 'Empty snapshot replaced the release snapshot'
    }

    Invoke-TestCase 'missing assembled assets is rejected before release synchronization' {
        $fixture = New-BuildFixture 'Missing assets' -MissingAssets
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -ne 0) "Missing assets were packaged: $($result.Output)"
        Assert-True ([IO.File]::ReadAllText((Join-Path $fixture.Release 'data\app.so')) -eq 'release-snapshot') 'Invalid assemble partially replaced the release bundle'
    }

    Invoke-TestCase 'empty assembled assets cannot reuse old release resources' {
        $fixture = New-BuildFixture 'Empty assets' -MissingAssets
        $null = [IO.Directory]::CreateDirectory((Join-Path $fixture.Root 'app\build\flutter_assets\empty'))
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -ne 0) "Empty assets were accepted: $($result.Output)"
        Assert-True ([IO.File]::ReadAllText($fixture.Setup) -eq 'old-installer') 'Empty assets replaced the previous installer'
        Assert-True ([IO.File]::ReadAllText((Join-Path $fixture.Release 'data\app.so')) -eq 'release-snapshot') 'Empty assets replaced the previous snapshot'
    }

    Invoke-TestCase 'installer contains exactly the currently assembled Flutter assets' {
        $fixture = New-BuildFixture 'Deleted release asset'
        Write-TestFile (Join-Path $fixture.Release 'data\flutter_assets\removed.txt') 'deleted'
        Write-TestFile (Join-Path $fixture.Release 'data\flutter_assets\nested\obsolete.bin') 'deleted'
        Write-TestFile (Join-Path $fixture.Root 'app\build\flutter_assets\nested\current.bin') 'current'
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
            try { Assert-True ($reader.ReadToEnd() -eq 'assembled-asset') 'Packaged asset content is stale' }
            finally { $reader.Dispose() }
        }
        finally {
            $archive.Dispose()
            $stream.Dispose()
        }
    }

    Invoke-TestCase 'cached successful assemble is packaged without private runtime state' {
        $fixture = New-BuildFixture 'Cached successful assemble'
        $result = Invoke-BuildFixture $fixture
        Assert-True ($result.ExitCode -eq 0) "Successful assemble failed: $($result.Output)"
        Assert-True ([IO.File]::ReadAllText((Join-Path $fixture.Release 'data\app.so')) -eq 'assembled-snapshot') 'Snapshot was not synchronized'
        Assert-True ([IO.File]::ReadAllText((Join-Path $fixture.Release 'data\flutter_assets\asset.txt')) -eq 'assembled-asset') 'Assets were not synchronized'
        $assembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($fixture.Setup))
        $stream = $assembly.GetManifestResourceStream('app_package.zip')
        Assert-True ($null -ne $stream) 'Installer archive is missing'
        Add-Type -AssemblyName System.IO.Compression
        $archive = New-Object IO.Compression.ZipArchive($stream, [IO.Compression.ZipArchiveMode]::Read)
        try {
            $entries = @($archive.Entries | ForEach-Object { $_.FullName.Replace('\', '/') })
            Assert-True ($entries -contains 'data/app.so') 'Packaged snapshot is missing'
            Assert-True (-not ($entries -contains 'data/config.json')) 'Private credentials were packaged'
            Assert-True (-not ($entries -contains 'data/device.json')) 'Private device identity was packaged'
            $snapshotEntry = $archive.Entries | Where-Object { $_.FullName.Replace('\', '/') -eq 'data/app.so' }
            $reader = New-Object IO.StreamReader($snapshotEntry.Open())
            try {
                Assert-True ($reader.ReadToEnd() -eq 'assembled-snapshot') 'Packaged snapshot is stale'
            }
            finally { $reader.Dispose() }
        }
        finally {
            $archive.Dispose()
            $stream.Dispose()
        }
    }

    Assert-True ($script:failed -eq 0) "Installer build regressions: $script:passed passed, $script:failed failed"
    Write-Output "PASS installer build safety suite ($script:passed cases)"
}
finally {
    if ($testRoot.StartsWith($temporaryRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($testRoot).StartsWith('EasyTunnel-BuildTests-')) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force
    }
}
