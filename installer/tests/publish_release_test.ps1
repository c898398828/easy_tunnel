$ErrorActionPreference = 'Stop'
$installerDirectory = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$publishScript = Join-Path $installerDirectory 'publish_release.ps1'
$temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([char[]]'\/')
$testRoot = [IO.Path]::GetFullPath((Join-Path $temporaryRoot ('EasyTunnel-PublishTests-' + [Guid]::NewGuid().ToString('N'))))
$script:passed = 0
$script:failed = 0
. (Join-Path $installerDirectory 'release_layout.ps1')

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
        [string]$Version = '1.2.0',
        [string]$BuildNumber = '7'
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
    $changelog = Join-Path $root "v$Version.md"
    [IO.File]::WriteAllText($changelog, "# Test release`n")
    $pubspec = Join-Path $root 'pubspec.yaml'
    [IO.File]::WriteAllText($pubspec, "name: publish_fixture`nversion: $Version+$BuildNumber`n")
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
        Pubspec = $pubspec
        Dependencies = $dependencies
        Output = Join-Path $root 'out'
    }
}

function Invoke-Publish {
    param(
        [Parameter(Mandatory = $true)]$Fixture,
        [string[]]$ExtraArguments = @(),
        [switch]$DefaultMode,
        [switch]$InferVersion
    )
    $arguments = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', $publishScript,
        '-PubspecPath', $Fixture.Pubspec,
        '-InstallerPath', $Fixture.Installer,
        '-ChangelogPath', $Fixture.Changelog,
        '-DependencyDirectory', $Fixture.Dependencies,
        '-BaseUrl', 'https://updates.example.test',
        '-R2Endpoint', 'https://r2.example.test',
        '-OutputDirectory', $Fixture.Output,
        '-PublishedAt', '2026-12-25T04:00:00Z'
    )
    if (-not $InferVersion) { $arguments += @('-Version', $Fixture.Version) }
    if (-not $DefaultMode) { $arguments += '-DryRun' }
    $arguments += $ExtraArguments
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

function New-RemoteState {
    return [pscustomobject]@{
        Objects = @{}
        Puts = New-Object Collections.Generic.List[object]
        Gets = New-Object Collections.Generic.List[object]
        Events = New-Object Collections.Generic.List[string]
        DeniedKey = ''
        BadOriginKey = ''
        BadPublicKey = ''
        TruncatePublic = $false
        RaceKey = ''
        RaceCorrupt = $false
        RaceDone = $false
    }
}

function Seed-RemoteState {
    param($Fixture, $State)
    $report = [IO.File]::ReadAllText((Join-Path $Fixture.Output 'publish-targets.json')) | ConvertFrom-Json
    foreach ($target in $report.targets) { $State.Objects[$target.objectKey] = [IO.File]::ReadAllBytes($target.localPath) }
    return $report
}

function Invoke-MockPublish {
    param($Fixture, $State, [hashtable]$ExtraParameters = @{})
    if ($Fixture.Version -notmatch '-' -and -not $ExtraParameters.ApproveStable) {
        return Invoke-Publish $Fixture -DefaultMode -ExtraArguments @('-Upload')
    }
    $preview = Invoke-Publish $Fixture
    if ($preview.ExitCode -ne 0) { return $preview }
    $objects = @{}
    foreach ($key in $State.Objects.Keys) {
        $objects[$key] = [Convert]::ToBase64String($State.Objects[$key])
    }
    $inputPath = Join-Path $Fixture.Root 'mock-sync-input.json'
    $outputPath = Join-Path $Fixture.Root 'mock-sync-output.json'
    $input = [ordered]@{
        module = Join-Path $installerDirectory 'sync_release.mjs'
        report = Join-Path $Fixture.Output 'publish-targets.json'
        objects = $objects
        deniedKey = $State.DeniedKey
        badOriginKey = $State.BadOriginKey
        badPublicKey = $State.BadPublicKey
        truncatePublic = $State.TruncatePublic
        raceKey = $State.RaceKey
        raceCorrupt = $State.RaceCorrupt
    }
    [IO.File]::WriteAllText($inputPath, (ConvertTo-Json -InputObject $input -Depth 8 -Compress))
    & node (Join-Path $testRoot 'mock-sync.mjs') $inputPath $outputPath
    if ($LASTEXITCODE -ne 0 -or -not [IO.File]::Exists($outputPath)) {
        throw 'Mock GitHub release synchronization failed to run.'
    }
    $result = [IO.File]::ReadAllText($outputPath) | ConvertFrom-Json
    $State.Objects = @{}
    foreach ($property in $result.Objects.PSObject.Properties) {
        $State.Objects[$property.Name] = [Convert]::FromBase64String($property.Value)
    }
    $State.Puts.Clear()
    foreach ($put in $result.Puts) { $State.Puts.Add($put) }
    $State.Gets.Clear()
    foreach ($get in $result.Gets) { $State.Gets.Add($get) }
    $State.Events.Clear()
    foreach ($event in $result.Events) { $State.Events.Add($event) }
    $State.RaceDone = $result.RaceDone
    return [pscustomobject]@{ ExitCode = $result.ExitCode; Output = $result.Output }
}

function Add-StableMarkers {
    param($Fixture)
    $null = [IO.Directory]::CreateDirectory((Join-Path $Fixture.Output 'bin'))
    [IO.File]::WriteAllText((Join-Path $Fixture.Output 'latest.json'), 'stable manifest marker')
    [IO.File]::WriteAllText((Join-Path $Fixture.Output 'index.html'), 'stable page marker')
    [IO.File]::WriteAllText((Join-Path $Fixture.Output 'bin\cloudflared.exe'), 'stable dependency marker')
}

function Assert-StableMarkers {
    param($Fixture)
    Assert-True ([IO.File]::ReadAllText((Join-Path $Fixture.Output 'latest.json')) -ceq 'stable manifest marker') 'candidate changed root latest.json'
    Assert-True ([IO.File]::ReadAllText((Join-Path $Fixture.Output 'index.html')) -ceq 'stable page marker') 'candidate changed root index.html'
    Assert-True ([IO.File]::ReadAllText((Join-Path $Fixture.Output 'bin\cloudflared.exe')) -ceq 'stable dependency marker') 'candidate changed root bin/'
}

Assert-True ($testRoot.StartsWith($temporaryRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) 'Invalid test root'
$null = [IO.Directory]::CreateDirectory($testRoot)

$mockSyncSource = @'
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { pathToFileURL } from 'node:url';

const input = JSON.parse(readFileSync(process.argv[2], 'utf8'));
const report = JSON.parse(readFileSync(input.report, 'utf8'));
const { publishTargets, publicVerificationUrl } = await import(pathToFileURL(input.module));
const digest = bytes => createHash('sha256').update(bytes).digest('hex');
const objects = new Map(Object.entries(input.objects).map(([key, value]) => [key, Buffer.from(value, 'base64')]));
const puts = [], gets = [], events = [];
let raceDone = false;
const store = {
  read(key) {
    gets.push({Key:key, Public:false, Query:''});
    events.push('GET origin '+key);
    if (key === input.deniedKey) throw Error('Origin permission denied');
    const original = objects.get(key);
    if (!original) return null;
    const body = Buffer.from(original);
    if (key === input.badOriginKey && puts.some(put => put.Key === key)) body[body.length-1] ^= 1;
    return {body, etag:digest(original)};
  },
  put(key, body, previous, immutable) {
    if (key.startsWith('releases/')) assert.equal(immutable, true, 'Missing immutable creation condition');
    puts.push({Key:key, Conditional:immutable === true});
    events.push('PUT '+key);
    if (key === input.raceKey && !raceDone) {
      raceDone = true;
      const winner = Buffer.from(body);
      if (input.raceCorrupt) winner[winner.length-1] ^= 1;
      objects.set(key,winner);
      throw Object.assign(Error('Concurrent object creation'), {conflict:true});
    }
    const current = objects.get(key);
    if ((immutable && current) || previous?.etag !== (current ? digest(current) : undefined)) {
      throw Object.assign(Error('Concurrent object change'), {conflict:true});
    }
    objects.set(key,Buffer.from(body));
  },
  async verify(key, expected, url) {
    const target = new URL(publicVerificationUrl(key,expected,url));
    assert.equal(target.host,'updates.example.test');
    assert.match(target.search,/sha256=[0-9a-f]{64}/);
    assert.match(target.search,/verify=/);
    gets.push({Key:key, Public:true, Query:target.search});
    events.push('GET public '+key);
    if (key === input.deniedKey || !objects.has(key)) throw Error('Public read failed');
    let body = Buffer.from(objects.get(key));
    if (key === input.badPublicKey) {
      if (input.truncatePublic) body = body.subarray(0,Math.max(1,Math.floor(body.length/2)));
      else body[body.length-1] ^= 1;
    }
    if (!body.equals(expected)) throw Error('Public full-content verification failed: '+key);
  }
};
let exitCode = 0, output = '';
try {
  const targets = report.targets.map(target => ({...target,body:readFileSync(target.localPath)}));
  await publishTargets(store,targets);
} catch (error) {
  exitCode = 1;
  output = error.message;
}
writeFileSync(process.argv[3],JSON.stringify({
  ExitCode:exitCode, Output:output, Objects:Object.fromEntries([...objects].map(([key,body])=>[key,body.toString('base64')])),
  Puts:puts, Gets:gets, Events:events, RaceDone:raceDone
}));
'@
[IO.File]::WriteAllText((Join-Path $testRoot 'mock-sync.mjs'), $mockSyncSource)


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

    Invoke-TestCase 'default mode derives the candidate version from pubspec and performs a dry run' {
        $fixture = New-Fixture 'Default candidate' -Version '1.2.1-rc.0'
        $result = Invoke-Publish $fixture -DefaultMode -InferVersion
        Assert-True ($result.ExitCode -eq 0) "Default dry run failed: $($result.Output)"
        $report = [IO.File]::ReadAllText((Join-Path $fixture.Output 'publish-targets.json')) | ConvertFrom-Json
        Assert-True ($report.version -eq '1.2.1-rc.0' -and $report.channel -eq 'rc') 'default version or channel mismatch'
        Assert-True ($report.buildNumber -eq '7') 'build number was not read from pubspec'
    }

    foreach ($version in @('1.2.1-rc.0', '1.2.1-rc.1', '1.2.1-beta.0', '1.2.1-beta.2')) {
        Invoke-TestCase "candidate layout isolates root entries for $version" {
            $fixture = New-Fixture $version -Version $version
            Add-StableMarkers $fixture
            $result = Invoke-Publish $fixture
            Assert-True ($result.ExitCode -eq 0) "Candidate dry run failed: $($result.Output)"
            Assert-StableMarkers $fixture
            $layout = Get-EasyTunnelReleaseLayout $version
            $report = [IO.File]::ReadAllText((Join-Path $fixture.Output 'publish-targets.json')) | ConvertFrom-Json
            $latestPath = Join-Path $fixture.Output $layout.ManifestKey.Replace('/', '\')
            $manifest = [IO.File]::ReadAllText($latestPath) | ConvertFrom-Json
            Assert-True ($manifest.version -eq $version -and $manifest.channel -eq $layout.Channel) 'candidate manifest identity mismatch'
            Assert-True (@($report.targets | Where-Object { -not $_.immutable -and -not $_.objectKey.StartsWith($layout.Prefix) }).Count -eq 0) 'candidate has root mutable targets'
            Assert-True (@($report.targets | Where-Object { $_.immutable -and -not $_.objectKey.StartsWith($layout.ReleaseRoot + '/') }).Count -eq 0) 'immutable target is outside the version directory'
            Assert-True (@($report.targets | Where-Object { $_.objectKey.StartsWith('bin/') }).Count -eq 0) 'candidate lists root dependency targets'
            $html = [IO.File]::ReadAllText((Join-Path $fixture.Output $layout.IndexKey.Replace('/', '\')))
            Assert-True ($html.Contains("https://updates.example.test/$($layout.ManifestKey)")) 'candidate page points to another manifest channel'
            Assert-True ($html.Contains("https://updates.example.test/$($layout.HealthKey)")) 'candidate page points to another health channel'
            Assert-True ($html.Contains("https://updates.example.test/$($layout.DependencyChecksumsKey)")) 'candidate dependency checksum URL mismatch'
            Assert-True ($html.Contains('Build 7') -and -not $html.Contains('Build 4')) 'candidate page has a hard-coded build number'
            Assert-True ($manifest.releaseNotesUrl -eq "https://updates.example.test/$($layout.NotesKey)") 'release notes are outside the immutable version directory'
            $health = [IO.File]::ReadAllText((Join-Path $fixture.Output $layout.HealthKey.Replace('/', '\')))
            Assert-True ($health.Contains("version=$version") -and $health.Contains("channel=$($layout.Channel)")) 'health metadata does not identify its release'
        }
    }

    Invoke-TestCase 'stable dry run does not require upload approval' {
        $fixture = New-Fixture 'Stable dry run approval'
        $result = Invoke-Publish $fixture
        Assert-True ($result.ExitCode -eq 0) "Stable dry run failed: $($result.Output)"
        $report = [IO.File]::ReadAllText((Join-Path $fixture.Output 'publish-targets.json')) | ConvertFrom-Json
        Assert-True (@($report.targets | Where-Object { $_.objectKey -eq 'bin/cloudflared.exe' -and -not $_.immutable }).Count -eq 1) 'stable legacy dependency alias is missing'
    }

    foreach ($invalid in @('01.2.3', '1.02.3', '1.2.03', '1.2.3-rc.01', '1.2.3-beta.00', '1.2.3-rc.-1', '1.2.3-rc', '1.2.3-alpha.1', '1.2.3+4', "1.2.3`n")) {
        Invoke-TestCase "strict version validation rejects $($invalid.Replace("`n", '<newline>'))" {
            $rejected = $false
            try { $null = Get-EasyTunnelReleaseLayout $invalid }
            catch { $rejected = $true }
            Assert-True $rejected 'invalid version was accepted'
        }
    }

    foreach ($mismatch in @(
        [pscustomobject]@{ Version = '1.2.1-rc.1'; Channel = 'stable' },
        [pscustomobject]@{ Version = '1.2.1-beta.1'; Channel = 'rc' },
        [pscustomobject]@{ Version = '1.2.1'; Channel = 'beta' }
    )) {
        Invoke-TestCase "channel validation rejects $($mismatch.Version) with $($mismatch.Channel)" {
            $fixture = New-Fixture ("Mismatch " + $mismatch.Version) -Version $mismatch.Version
            $result = Invoke-Publish $fixture -ExtraArguments @('-Channel', $mismatch.Channel)
            Assert-True ($result.ExitCode -ne 0) 'channel/version mismatch was accepted'
            Assert-True (-not (Test-Path -LiteralPath $fixture.Output)) 'channel mismatch produced artifacts'
        }
    }

    Invoke-TestCase 'pubspec and installer release versions must match' {
        $fixture = New-Fixture 'Mismatched application version' -Version '1.2.1-rc.1'
        [IO.File]::WriteAllText($fixture.Pubspec, "version: 1.2.1-rc.2+7`n")
        $result = Invoke-Publish $fixture
        Assert-True ($result.ExitCode -ne 0) 'application version mismatch was accepted'
        Assert-True (-not (Test-Path -LiteralPath $fixture.Output)) 'application version mismatch produced artifacts'
        [IO.File]::WriteAllText($fixture.Pubspec, "version: 1.2.1-rc.1+7`n")
        $fixture.Installer = Join-Path $fixture.Root 'EasyTunnel-Setup-v1.2.1-rc.2.exe'
        New-PeFile $fixture.Installer
        $result = Invoke-Publish $fixture
        Assert-True ($result.ExitCode -ne 0) 'installer filename version mismatch was accepted'
    }

    Invoke-TestCase 'local repetition reuses matching bytes and rejects changed installer content' {
        $fixture = New-Fixture 'Local immutable repetition' -Version '1.2.1-rc.1'
        $first = Invoke-Publish $fixture
        Assert-True ($first.ExitCode -eq 0) "Initial dry run failed: $($first.Output)"
        $second = Invoke-Publish $fixture
        Assert-True ($second.ExitCode -eq 0) "Matching repetition failed: $($second.Output)"
        $manifestPath = Join-Path $fixture.Output 'channels\rc\latest.json'
        $originalManifest = [IO.File]::ReadAllText($manifestPath)
        $originalInstaller = [IO.File]::ReadAllBytes((Join-Path $fixture.Output 'releases\v1.2.1-rc.1\EasyTunnel-Setup-v1.2.1-rc.1.exe'))
        $bytes = [IO.File]::ReadAllBytes($fixture.Installer)
        $bytes[1000] = 1
        [IO.File]::WriteAllBytes($fixture.Installer, $bytes)
        $conflict = Invoke-Publish $fixture
        Assert-True ($conflict.ExitCode -ne 0) 'same-version changed bytes were overwritten'
        Assert-True ([IO.File]::ReadAllText($manifestPath) -ceq $originalManifest) 'local conflict changed channel metadata'
        $staged = [IO.File]::ReadAllBytes((Join-Path $fixture.Output 'releases\v1.2.1-rc.1\EasyTunnel-Setup-v1.2.1-rc.1.exe'))
        Assert-True ([Convert]::ToBase64String($staged) -ceq [Convert]::ToBase64String($originalInstaller)) 'local conflict changed the staged installer'
    }

    Invoke-TestCase 'local release identity rejects omitted dependencies for an existing version' {
        $fixture = New-Fixture 'Local dependency omission' -Version '1.2.1-beta.1'
        Assert-True ((Invoke-Publish $fixture).ExitCode -eq 0) 'initial dry run failed'
        Remove-Item -LiteralPath (Join-Path $fixture.Dependencies 'cloudflared.exe'), (Join-Path $fixture.Dependencies 'ngrok.exe')
        $result = Invoke-Publish $fixture -ExtraArguments @('-AllowMissingDependencies')
        Assert-True ($result.ExitCode -ne 0) 'same-version dependency identity was changed'
    }

    Invoke-TestCase 'local upload requires a published GitHub release before network or staging' {
        $fixture = New-Fixture 'Unapproved stable upload'
        $state = New-RemoteState
        $result = Invoke-MockPublish $fixture $state
        Assert-True ($result.ExitCode -ne 0 -and $result.Output.Contains('published GitHub Release')) 'GitHub-only synchronization was not enforced'
        Assert-True ($state.Puts.Count -eq 0 -and $state.Gets.Count -eq 0) 'unapproved stable upload reached the network'
        Assert-True (-not (Test-Path -LiteralPath $fixture.Output)) 'unapproved stable upload wrote staging files'
    }

    Invoke-TestCase 'mock candidate upload verifies immutable files before changing channel metadata' {
        $fixture = New-Fixture 'Mock candidate publication' -Version '1.2.1-rc.1'
        $state = New-RemoteState
        $result = Invoke-MockPublish $fixture $state
        Assert-True ($result.ExitCode -eq 0) "Mock publication failed: $($result.Output)"
        $report = [IO.File]::ReadAllText((Join-Path $fixture.Output 'publish-targets.json')) | ConvertFrom-Json
        Assert-True ($state.Puts.Count -eq $report.targets.Count) 'mock publication did not upload all targets'
        Assert-True (@($state.Puts | Where-Object { -not $_.Key.StartsWith('releases/') -and -not $_.Key.StartsWith('channels/rc/') }).Count -eq 0) 'candidate wrote a root object'
        $firstMutable = @($state.Events | Where-Object { $_ -like 'PUT channels/*' })[0]
        $firstMutableIndex = $state.Events.IndexOf($firstMutable)
        foreach ($target in $report.targets | Where-Object { $_.immutable }) {
            $verifiedIndex = $state.Events.IndexOf("GET public $($target.objectKey)")
            Assert-True ($verifiedIndex -ge 0 -and $verifiedIndex -lt $firstMutableIndex) 'metadata changed before immutable public readback'
        }
        foreach ($target in $report.targets) {
            Assert-True (@($state.Gets | Where-Object { $_.Public -and $_.Key -eq $target.objectKey }).Count -gt 0) 'target was not fully verified through its public address'
        }
        Assert-True (-not $result.Output.Contains('publish-test-secret')) 'credentials were printed'
    }

    Invoke-TestCase 'mock stable upload preserves approved legacy aliases' {
        $fixture = New-Fixture 'Mock stable publication'
        $state = New-RemoteState
        $result = Invoke-MockPublish $fixture $state @{ ApproveStable = $true }
        Assert-True ($result.ExitCode -eq 0) "Approved stable publication failed: $($result.Output)"
        Assert-True ($state.Objects.ContainsKey('latest.json') -and $state.Objects.ContainsKey('bin/cloudflared.exe')) 'stable legacy objects were not published'
    }

    Invoke-TestCase 'remote repetition reuses matching immutable objects' {
        $fixture = New-Fixture 'Remote matching repetition' -Version '1.2.1-beta.1'
        Assert-True ((Invoke-Publish $fixture).ExitCode -eq 0) 'initial dry run failed'
        $state = New-RemoteState
        $null = Seed-RemoteState $fixture $state
        $result = Invoke-MockPublish $fixture $state
        Assert-True ($result.ExitCode -eq 0) "Matching remote repetition failed: $($result.Output)"
        Assert-True (@($state.Puts | Where-Object { $_.Key.StartsWith('releases/') }).Count -eq 0) 'matching immutable objects were uploaded again'
        Assert-True ($state.Puts.Count -eq 0) 'matching repetition replaced unchanged channel metadata'
    }

    Invoke-TestCase 'remote equal-length content conflict preserves all existing objects' {
        $fixture = New-Fixture 'Remote immutable conflict' -Version '1.2.1-rc.1'
        Assert-True ((Invoke-Publish $fixture).ExitCode -eq 0) 'initial dry run failed'
        $state = New-RemoteState
        $null = Seed-RemoteState $fixture $state
        $installerObjectKey = (Get-EasyTunnelReleaseLayout $fixture.Version).InstallerKey
        $state.Objects[$installerObjectKey][1000] = 1
        $before = [Convert]::ToBase64String($state.Objects[$installerObjectKey])
        $result = Invoke-MockPublish $fixture $state
        Assert-True ($result.ExitCode -ne 0) 'remote equal-length content conflict was accepted'
        Assert-True ($state.Puts.Count -eq 0) 'remote conflict caused an upload'
        Assert-True ([Convert]::ToBase64String($state.Objects[$installerObjectKey]) -ceq $before) 'remote conflict overwrote the existing object'
    }

    foreach ($corrupt in @($false, $true)) {
        Invoke-TestCase "create-only concurrent PUT verifies the winning content corrupt=$corrupt" {
            $fixture = New-Fixture ("Conditional race " + $corrupt) -Version '1.2.1-rc.1'
            $state = New-RemoteState
            $state.RaceKey = 'releases/v1.2.1-rc.1/EasyTunnel-Setup-v1.2.1-rc.1.exe'
            $state.RaceCorrupt = $corrupt
            $result = Invoke-MockPublish $fixture $state
            Assert-True ($state.RaceDone) 'conditional race was not exercised'
            Assert-True (($result.ExitCode -eq 0) -eq (-not $corrupt)) "Unexpected conditional-race result: $($result.Output)"
            if ($corrupt) { Assert-True (@($state.Puts | Where-Object { $_.Key.StartsWith('channels/') }).Count -eq 0) 'conflicting race changed channel metadata' }
        }
    }

    Invoke-TestCase 'failed origin readback prevents metadata publication' {
        $fixture = New-Fixture 'Bad origin readback' -Version '1.2.1-rc.1'
        $state = New-RemoteState
        $state.BadOriginKey = 'releases/v1.2.1-rc.1/EasyTunnel-Setup-v1.2.1-rc.1.exe'
        $result = Invoke-MockPublish $fixture $state
        Assert-True ($result.ExitCode -ne 0) 'incorrect origin bytes passed verification'
        Assert-True (@($state.Puts | Where-Object { $_.Key.StartsWith('channels/') }).Count -eq 0) 'incorrect origin bytes changed metadata'
    }

    foreach ($truncate in @($false, $true)) {
        Invoke-TestCase "public full-content verification rejects incorrect binary truncate=$truncate" {
            $fixture = New-Fixture ("Bad public bytes " + $truncate) -Version '1.2.1-beta.1'
            $state = New-RemoteState
            $state.BadPublicKey = 'releases/v1.2.1-beta.1/EasyTunnel-Setup-v1.2.1-beta.1.exe'
            $state.TruncatePublic = $truncate
            $result = Invoke-MockPublish $fixture $state
            Assert-True ($result.ExitCode -ne 0) 'incorrect public bytes passed verification'
            Assert-True (@($state.Puts | Where-Object { $_.Key.StartsWith('channels/') }).Count -eq 0) 'incorrect public bytes changed metadata'
        }
    }

    Invoke-TestCase 'final public metadata must match the generated bytes' {
        $fixture = New-Fixture 'Bad public metadata' -Version '1.2.1-rc.1'
        $state = New-RemoteState
        $state.BadPublicKey = 'channels/rc/latest.json'
        $result = Invoke-MockPublish $fixture $state
        Assert-True ($result.ExitCode -ne 0) 'incorrect public metadata was reported as verified'
        Assert-True ($state.Objects.ContainsKey('channels/rc/latest.json')) 'final metadata verification was not reached'
    }

    Invoke-TestCase 'R2 permission failures are not treated as missing objects' {
        $fixture = New-Fixture 'Denied origin lookup' -Version '1.2.1-rc.1'
        $state = New-RemoteState
        $state.DeniedKey = 'releases/v1.2.1-rc.1/EasyTunnel-Setup-v1.2.1-rc.1.exe'
        $result = Invoke-MockPublish $fixture $state
        Assert-True ($result.ExitCode -ne 0) '403 was treated as an absent object'
        Assert-True ($state.Puts.Count -eq 0) '403 caused a write'
    }

    Assert-True ($script:failed -eq 0) "Release publish regressions: $script:passed passed, $script:failed failed"
    Write-Output "PASS release publish suite ($script:passed cases)"
}
finally {
    if ($testRoot.StartsWith($temporaryRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($testRoot).StartsWith('EasyTunnel-PublishTests-')) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force
    }
}
