$ErrorActionPreference = 'Stop'
$installerDirectory = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([char[]]'\/')
$testRoot = [IO.Path]::GetFullPath((Join-Path $temporaryRoot ('EasyTunnel-UpgradeTests-' + [Guid]::NewGuid().ToString('N'))))
if (-not $testRoot.StartsWith($temporaryRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { throw 'Unsafe test fixture root.' }
$null = [IO.Directory]::CreateDirectory($testRoot)
$compiler = Join-Path ([Environment]::GetFolderPath('Windows')) 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
try {
    $executable = Join-Path $testRoot 'UpgradeRollbackTest.exe'
    $arguments = @(
        '/nologo','/target:exe','/optimize+','/codepage:65001',
        '/main:EasyTunnelInstaller.UpgradeRollbackTest',
        '/r:System.dll','/r:System.IO.Compression.dll','/r:System.IO.Compression.FileSystem.dll','/r:System.Xml.dll','/r:System.Web.Extensions.dll',
        ("/out:" + $executable),
        (Join-Path $installerDirectory 'InstallTransaction.cs'),
        (Join-Path $PSScriptRoot 'UpgradeRollbackTest.cs')
    )
    & $compiler $arguments
    if ($LASTEXITCODE -ne 0) { throw 'Upgrade regression compilation failed.' }
    & $executable $testRoot
    if ($LASTEXITCODE -ne 0) { throw 'Upgrade rollback regressions failed.' }
} finally {
    if ($testRoot.StartsWith($temporaryRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($testRoot).StartsWith('EasyTunnel-UpgradeTests-')) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force
    }
}
