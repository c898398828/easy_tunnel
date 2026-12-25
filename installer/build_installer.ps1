# Easy Tunnel Windows Installer Build Script
$ErrorActionPreference = "Stop"

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$projectDir = Resolve-Path "$scriptDir\.."
$releaseDir = "$projectDir\app\build\windows\x64\runner\Release"
$distDir = "$projectDir\dist"
$zipPath = "$scriptDir\app_package.zip"
$iconPath = "$projectDir\app\assets\tray_icon.ico"
$logoPath = "$projectDir\app\assets\logo.png"
$csc = "C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
$appVersion = "1.2.0"
$outExe = "$distDir\EasyTunnel-Setup-v$appVersion.exe"

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "  Easy Tunnel Setup Installer Builder v$appVersion" -ForegroundColor Cyan
Write-Host "=========================================================="

if (-not (Test-Path "$releaseDir\easy_tunnel.exe")) {
    Write-Error "Release artifact not found at: $releaseDir\easy_tunnel.exe. Please build release first."
    exit 1
}

if (-not (Test-Path $distDir)) {
    New-Item -ItemType Directory -Path $distDir -Force | Out-Null
}

Write-Host "[0/3] Compiling latest Flutter release snapshot..." -ForegroundColor Yellow
$flutterCmd = "flutter"
if (-not (Get-Command flutter -ErrorAction SilentlyContinue)) {
    if (Test-Path "D:\dev\flutter\bin\flutter.bat") {
        $flutterCmd = "D:\dev\flutter\bin\flutter.bat"
    }
}
Push-Location "$projectDir\app"
try {
    & $flutterCmd assemble --output="build" -dTargetPlatform="windows-x64" -dBuildMode="release" -dTargetFile="lib/main.dart" release_bundle_windows-x64_assets
    $flutterExitCode = $LASTEXITCODE
    if ($flutterExitCode -ne 0) {
        throw "Flutter assemble failed with exit code $flutterExitCode. Refusing to package existing binaries."
    }
    $snapshotPath = "$projectDir\app\build\windows\app.so"
    $assetsPath = "$projectDir\app\build\flutter_assets"
    if (-not (Test-Path -LiteralPath $snapshotPath -PathType Leaf) -or (Get-Item -LiteralPath $snapshotPath).Length -le 0) {
        throw "Flutter assemble did not produce a valid release snapshot: $snapshotPath"
    }
    if (-not (Test-Path -LiteralPath $assetsPath -PathType Container)) {
        throw "Flutter assemble did not produce the release assets: $assetsPath"
    }
    Copy-Item -LiteralPath $snapshotPath -Destination "$releaseDir\data\app.so" -Force
    Copy-Item -Path (Join-Path $assetsPath '*') -Destination "$releaseDir\data\flutter_assets\" -Recurse -Force
    Write-Host "      Synced: app.so and flutter_assets to release bundle." -ForegroundColor Green
} finally {
    Pop-Location
}

Write-Host "[1/3] Packing allowlisted release binaries into archive..." -ForegroundColor Yellow
if (Test-Path $zipPath) { Remove-Item -Path $zipPath -Force }
$stageDir = [IO.Path]::GetFullPath((Join-Path $scriptDir "_stage_release"))
$installerRoot = [IO.Path]::GetFullPath($scriptDir).TrimEnd([char[]]'\/')
if (-not $stageDir.StartsWith($installerRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetFileName($stageDir) -ne '_stage_release') {
    throw 'Release staging directory is outside the installer workspace.'
}
if (Test-Path -LiteralPath $stageDir) { Remove-Item -LiteralPath $stageDir -Recurse -Force }
New-Item -ItemType Directory -Path $stageDir -Force | Out-Null
$stageDataDir = Join-Path $stageDir "data"
New-Item -ItemType Directory -Path $stageDataDir -Force | Out-Null

# Strict allowlist: never ship runtime configs, credentials, device IDs, logs, or cached local binaries
$requiredFiles = @(
    "easy_tunnel.exe",
    "flutter_windows.dll",
    "data\app.so",
    "data\icudtl.dat"
)
foreach ($rel in $requiredFiles) {
    $src = Join-Path $releaseDir $rel
    if (-not (Test-Path $src)) {
        Write-Error "Required release artifact missing: $src"
        exit 1
    }
}
$flutterAssetsSrc = Join-Path $releaseDir "data\flutter_assets"
if (-not (Test-Path $flutterAssetsSrc)) {
    Write-Error "Required release directory missing: $flutterAssetsSrc"
    exit 1
}

Copy-Item -Path (Join-Path $releaseDir "easy_tunnel.exe") -Destination $stageDir -Force
Get-ChildItem -Path $releaseDir -Filter "*.dll" -File | ForEach-Object {
    Copy-Item -Path $_.FullName -Destination $stageDir -Force
}
Copy-Item -Path (Join-Path $releaseDir "data\app.so") -Destination $stageDataDir -Force
Copy-Item -Path (Join-Path $releaseDir "data\icudtl.dat") -Destination $stageDataDir -Force
Copy-Item -Path $flutterAssetsSrc -Destination $stageDataDir -Recurse -Force

# Sanity guard: ensure no sensitive runtime state entered staging
$forbiddenPatterns = @("config.json", "usage_history.json", "device.json", "*.token", "*.local.json", "tunnel.conf", "tunnel.*.pid", "*.tmp", "extracted_icon.png")
foreach ($pattern in $forbiddenPatterns) {
    $leaked = Get-ChildItem -Path $stageDir -Recurse -Filter $pattern -ErrorAction SilentlyContinue
    if ($leaked) {
        Write-Error "Forbidden runtime artifact found in staging directory: $($leaked.FullName -join ', ')"
        exit 1
    }
}

Compress-Archive -Path "$stageDir\*" -DestinationPath $zipPath -Force
Remove-Item -LiteralPath $stageDir -Recurse -Force
$zipSize = (Get-Item $zipPath).Length / 1MB
Write-Host "      Created package: app_package.zip ($([math]::Round($zipSize, 2)) MB)" -ForegroundColor Green

Write-Host "[2/3] Compiling C# Installer Wizard with embedded resources..." -ForegroundColor Yellow
if (Test-Path $outExe) { Remove-Item -Path $outExe -Force }

$setupCs = "$scriptDir\Setup.cs"
$compilerArguments = @(
    "/nologo",
    "/target:winexe",
    "/optimize+",
    "/codepage:65001",
    "/win32icon:$iconPath",
    "/resource:$zipPath,app_package.zip",
    "/resource:$logoPath,app_logo.png",
    "/resource:$scriptDir\Uninstall.ps1,Uninstall.ps1",
    "/r:System.dll",
    "/r:System.Windows.Forms.dll",
    "/r:System.Drawing.dll",
    "/r:System.IO.Compression.dll",
    "/r:System.IO.Compression.FileSystem.dll",
    "/out:$outExe",
    "$setupCs"
)

& $csc $compilerArguments
if ($LASTEXITCODE -ne 0) {
    Write-Error "C# compilation failed with exit code $LASTEXITCODE"
    exit $LASTEXITCODE
}

Write-Host "[3/3] Cleaning up temporary build artifacts..." -ForegroundColor Yellow
if (Test-Path $zipPath) { Remove-Item -Path $zipPath -Force }

$exeSize = (Get-Item $outExe).Length / 1MB
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "  [SUCCESS] Windows Installer created successfully!" -ForegroundColor Green
Write-Host "  Output: $outExe ($([math]::Round($exeSize, 2)) MB)" -ForegroundColor White
Write-Host "=========================================================="
