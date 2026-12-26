$ErrorActionPreference = 'Stop'
$installerDirectory = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$publishScript = Join-Path $installerDirectory 'publish_release.ps1'
$temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([char[]]'\/')
$testRoot = [IO.Path]::GetFullPath((Join-Path $temporaryRoot ('EasyTunnel-PublishTests-' + [Guid]::NewGuid().ToString('N'))))
$script:passed = 0
$script:failed = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function New-PeFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    $bytes = New-Object byte[] 2048
    $bytes[0] = 0x4D
    $bytes[1] = 0x5A
    [IO.File]::WriteAllBytes($Path, $bytes)
}

function New-Fixture {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [switch]$InvalidInstaller,
        [switch]$NoDependencies,
        [string]$Version = '1.2.0'
    )
    $root = Join-Path $testRoot $Name
    $null = [IO.Directory]::CreateDirectory($root)
    $installer = Join-Path $root "EasyTunnel-Setup-v$Version.exe"
    if ($InvalidInstaller) {
        [IO.File]::WriteAllText($installer, 'not a portable executable')
    }
    else {
        New-PeFile $installer
    }
    $changelog = Join-Path $root 'v1.2.0.md'
    [IO.File]::WriteAllText($changelog, "# Test release`n")
    $dependencies = Join-Path $root 'deps'
    $null = [IO.Directory]::CreateDirectory($dependencies)
    if (-not $NoDependencies) {
        New-PeFile (Join-Path $dependencies 'cloudflared.exe')
        New-PeFile (Join-Path $dependencies 'ngrok.exe')
    }
    return [pscustomobject]@{
        Version = $Version
        Root = $root
        Installer = $installer
        Changelog = $changelog
        Dependencies = $dependencies
        Output = Join-Path $root 'out'
    }
}

function Invoke-Publish {
    param(
        [Parameter(Mandatory = $true)]$Fixture,
        [string[]]$ExtraArguments = @()
    )
    $arguments = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', $publishScript,
        '-Version', $Fixture.Version,
        '-InstallerPath', $Fixture.Installer,
        '-ChangelogPath', $Fixture.Changelog,
        '-DependencyDirectory', $Fixture.Dependencies,
        '-BaseUrl', 'https://updates.example.test',
        '-R2Endpoint', 'https://r2.example.test',
        '-OutputDirectory', $Fixture.Output,
        '-PublishedAt', '2026-12-25T04:00:00Z',
        '-DryRun'
    ) + $ExtraArguments
    $originalErrorAction = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& powershell.exe @arguments 2>&1)
        $exitCode = $LASTEXITCODE
    }
    finally {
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

Assert-True ($testRoot.StartsWith($temporaryRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) 'Invalid test root'
$null = [IO.Directory]::CreateDirectory($testRoot)

try {
    Invoke-TestCase 'dry run generates manifest, checksums, page, and dependency mirrors' {
        $fixture = New-Fixture 'Dry run'
        $result = Invoke-Publish $fixture
        Assert-True ($result.ExitCode -eq 0) "Dry run failed: $($result.Output)"

        $latestPath = Join-Path $fixture.Output 'latest.json'
        $indexPath = Join-Path $fixture.Output 'index.html'
        Assert-True (Test-Path -LiteralPath $latestPath -PathType Leaf) 'latest.json was not generated'
        Assert-True (Test-Path -LiteralPath $indexPath -PathType Leaf) 'index.html was not generated'
        Assert-True (Test-Path -LiteralPath (Join-Path $fixture.Output 'releases\v1.2.0\EasyTunnel-Setup-v1.2.0.exe') -PathType Leaf) 'staged installer is missing'
        Assert-True (Test-Path -LiteralPath (Join-Path $fixture.Output 'releases\v1.2.0\bin\cloudflared.exe') -PathType Leaf) 'staged cloudflared is missing'
        Assert-True (Test-Path -LiteralPath (Join-Path $fixture.Output 'releases\v1.2.0\bin\ngrok.exe') -PathType Leaf) 'staged ngrok is missing'

        $raw = [IO.File]::ReadAllText($latestPath)
        Assert-True ($raw -match '"mirrors"\s*:\s*\[') 'mirrors must be a JSON array'
        $manifest = $raw | ConvertFrom-Json
        $expectedHash = (Get-FileHash -LiteralPath $fixture.Installer -Algorithm SHA256).Hash.ToLowerInvariant()
        $download = $manifest.downloads.PSObject.Properties['windows-x64'].Value
        Assert-True ($manifest.version -eq '1.2.0') 'manifest version mismatch'
        Assert-True ($manifest.channel -eq 'stable') 'manifest channel mismatch'
        Assert-True ($download.size -eq 2048) 'manifest size mismatch'
        Assert-True ($download.sha256 -eq $expectedHash) 'manifest hash mismatch'
        Assert-True ($download.url -eq 'https://updates.example.test/releases/v1.2.0/EasyTunnel-Setup-v1.2.0.exe') 'manifest download URL mismatch'
        Assert-True ($manifest.dependencies.cloudflared.url -eq 'https://updates.example.test/releases/v1.2.0/bin/cloudflared.exe') 'cloudflared mirror URL mismatch'
        Assert-True ($manifest.dependencies.ngrok.url -eq 'https://updates.example.test/releases/v1.2.0/bin/ngrok.exe') 'ngrok mirror URL mismatch'
        Assert-True ($manifest.mirrors -contains 'https://github.com/c898398828/easy_tunnel/releases/download/v1.2.0/EasyTunnel-Setup-v1.2.0.exe') 'GitHub fallback URL missing'

        $html = [IO.File]::ReadAllText($indexPath)
        $stableLabel = ([string][char]0x7A33) + ([string][char]0x5B9A) + ([string][char]0x7248)
        Assert-True ($html.Contains($stableLabel)) 'stable channel label missing'
        Assert-True ($html.Contains($expectedHash)) 'installer hash missing from page'
        Assert-True ($html.Contains('https://updates.example.test/releases/v1.2.0/EasyTunnel-Setup-v1.2.0.exe')) 'installer URL missing from page'
        Assert-True ($html.Contains('https://updates.example.test/releases/v1.2.0/bin/cloudflared.exe')) 'cloudflared URL missing from page'
        Assert-True ($html.Contains('https://github.com/c898398828/easy_tunnel/releases/download/v1.2.0/EasyTunnel-Setup-v1.2.0.exe')) 'GitHub fallback missing from page'
        Assert-True ($html -notmatch '__[A-Z0-9_]+__') 'unresolved template token remains'
    }

    Invoke-TestCase 'rc channel is shown as candidate release' {
        $fixture = New-Fixture 'RC channel' -Version '1.2.1-rc.1'
        $result = Invoke-Publish $fixture -ExtraArguments @('-Channel', 'rc')
        Assert-True ($result.ExitCode -eq 0) "RC dry run failed: $($result.Output)"
        $manifest = [IO.File]::ReadAllText((Join-Path $fixture.Output 'channels\rc\latest.json')) | ConvertFrom-Json
        Assert-True ($manifest.channel -eq 'rc') 'RC channel missing from manifest'
        $html = [IO.File]::ReadAllText((Join-Path $fixture.Output 'channels\rc\index.html'))
        $candidateLabel = ([string][char]0x5019) + ([string][char]0x9009) + ([string][char]0x7248)
        Assert-True ($html.Contains($candidateLabel)) 'candidate label missing from page'
    }

    Invoke-TestCase 'missing dependency mirrors require explicit opt-in' {
        $fixture = New-Fixture 'Missing dependencies' -NoDependencies
        $result = Invoke-Publish $fixture
        Assert-True ($result.ExitCode -ne 0) 'missing dependencies were accepted'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $fixture.Output 'latest.json'))) 'manifest was written despite missing dependencies'
        $allowed = Invoke-Publish $fixture -ExtraArguments @('-AllowMissingDependencies')
        Assert-True ($allowed.ExitCode -eq 0) "explicit opt-in failed: $($allowed.Output)"
        $manifest = [IO.File]::ReadAllText((Join-Path $fixture.Output 'latest.json')) | ConvertFrom-Json
        Assert-True ($null -eq $manifest.PSObject.Properties['dependencies']) 'dependencies unexpectedly present'
    }

    Invoke-TestCase 'invalid installer PE is rejected' {
        $fixture = New-Fixture 'Invalid installer' -InvalidInstaller
        $result = Invoke-Publish $fixture
        Assert-True ($result.ExitCode -ne 0) 'invalid installer was accepted'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $fixture.Output 'latest.json'))) 'manifest was written for invalid installer'
    }

    Invoke-TestCase 'dry run and upload cannot be combined' {
        $fixture = New-Fixture 'Conflicting switches'
        $result = Invoke-Publish $fixture -ExtraArguments @('-Upload')
        Assert-True ($result.ExitCode -ne 0) 'conflicting switches were accepted'
        Assert-True ($result.Output.Contains('Choose either -DryRun or -Upload')) 'conflicting switch error was not clear'
    }

    Assert-True ($script:failed -eq 0) "Release publish regressions: $script:passed passed, $script:failed failed"
    Write-Output "PASS release publish suite ($script:passed cases)"
}
finally {
    if ($testRoot.StartsWith($temporaryRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($testRoot).StartsWith('EasyTunnel-PublishTests-')) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force
    }
}
