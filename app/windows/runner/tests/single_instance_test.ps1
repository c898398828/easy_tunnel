param([Parameter(Mandatory = $true)][string]$Executable)

$ErrorActionPreference = 'Stop'
$sourceExecutable = [IO.Path]::GetFullPath($Executable)
if (-not [IO.File]::Exists($sourceExecutable) -or [IO.Path]::GetFileName($sourceExecutable) -ne 'easy_tunnel.exe') {
    throw 'A built easy_tunnel.exe is required.'
}
$sourceDirectory = [IO.Path]::GetDirectoryName($sourceExecutable)
$temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([char[]]'\/')
$fixtureRoot = [IO.Path]::GetFullPath((Join-Path $temporaryRoot ('easy-tunnel-instance-' + [Guid]::NewGuid().ToString('N'))))
if (-not $fixtureRoot.StartsWith($temporaryRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'The fixture directory is outside the temporary root.'
}
[IO.Directory]::CreateDirectory($fixtureRoot) | Out-Null

Add-Type -TypeDefinition @'
using System;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;

public static class EasyTunnelInstanceTestHash {
    [DllImport("user32.dll", EntryPoint = "CharLowerBuffW", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern uint LowerPath(StringBuilder path, uint length);

    public static string MutexName(string path) {
        var buffer = new StringBuilder(path, 32768);
        LowerPath(buffer, (uint)path.Length);
        ulong hash = 14695981039346656037UL;
        unchecked {
            foreach (char character in buffer.ToString()) {
                hash ^= character;
                hash *= 1099511628211UL;
            }
        }
        return @"Local\EasyTunnel." + hash.ToString(CultureInfo.InvariantCulture);
    }
}
'@

$guardMutex = $null
$probeProcess = $null
try {
    $fixtureExecutable = Join-Path $fixtureRoot 'easy_tunnel.exe'
    Copy-Item -LiteralPath $sourceExecutable -Destination $fixtureExecutable
    foreach ($library in (Get-ChildItem -LiteralPath $sourceDirectory -Filter '*.dll' -File)) {
        Copy-Item -LiteralPath $library.FullName -Destination (Join-Path $fixtureRoot $library.Name)
    }
    $created = $false
    $mutexName = [EasyTunnelInstanceTestHash]::MutexName($fixtureExecutable)
    $guardMutex = [System.Threading.Mutex]::new($false, $mutexName, [ref]$created)
    if (-not $created) { throw 'The test mutex already exists.' }

    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $fixtureExecutable
    $startInfo.WorkingDirectory = $fixtureRoot
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    $probeProcess = [System.Diagnostics.Process]::Start($startInfo)
    if (-not $probeProcess.WaitForExit(5000)) {
        throw 'The duplicate runner did not exit before Flutter initialization.'
    }
    if ($probeProcess.ExitCode -ne 0) {
        throw ('The duplicate runner returned exit code ' + $probeProcess.ExitCode)
    }
    if ([IO.Directory]::Exists((Join-Path $fixtureRoot 'data')) -or [IO.Directory]::Exists((Join-Path $fixtureRoot 'bin'))) {
        throw 'The duplicate runner initialized application data.'
    }
    Write-Output 'Single-instance runner guard passed without starting Flutter or a proxy.'
} finally {
    if ($probeProcess) {
        if (-not $probeProcess.HasExited) {
            $probeProcess.Kill()
            if (-not $probeProcess.WaitForExit(5000)) {
                throw 'The fixture process could not be terminated.'
            }
        }
        $probeProcess.Dispose()
    }
    if ($guardMutex) { $guardMutex.Dispose() }
    $checkedRoot = [IO.Path]::GetFullPath($fixtureRoot)
    if (-not $checkedRoot.StartsWith($temporaryRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetFileName($checkedRoot) -notlike 'easy-tunnel-instance-*') {
        throw 'Refusing to remove an unexpected fixture directory.'
    }
    if (Test-Path -LiteralPath $checkedRoot) {
        if ((Get-Item -LiteralPath $checkedRoot).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Refusing to remove a reparse point.'
        }
        Remove-Item -LiteralPath $checkedRoot -Recurse -Force
    }
}
