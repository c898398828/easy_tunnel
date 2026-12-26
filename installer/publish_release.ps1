[CmdletBinding()]
param(
    [string]$Version = '',
    [ValidateSet('', 'stable', 'beta', 'rc')][string]$Channel = '',
    [string]$PubspecPath = '',
    [string]$InstallerPath = '',
    [string]$ChangelogPath = '',
    [string]$CloudflaredPath = '',
    [string]$NgrokPath = '',
    [string]$DependencyDirectory = '',
    [string]$BaseUrl = 'https://tunnel.0uu0.xyz',
    [string]$R2Endpoint = 'https://088cbcbbdfd882e0dc9aa68cde040ad2.r2.cloudflarestorage.com',
    [string]$R2Bucket = 'easy-tunnel-r2',
    [string]$OutputDirectory = '',
    [string]$PublishedAt = '',
    [switch]$AllowMissingDependencies,
    [switch]$PromptForCredentials,
    [switch]$ApproveStable,
    [switch]$DryRun,
    [switch]$Upload
)

$ErrorActionPreference = 'Stop'
$scriptDir = [IO.Path]::GetFullPath((Split-Path -Parent $MyInvocation.MyCommand.Path))
$projectDir = [IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
$utf8NoBom = New-Object Text.UTF8Encoding($false)
. (Join-Path $scriptDir 'release_layout.ps1')

function Assert-PeFile {
    param([string]$Path, [string]$Label)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "$Label file was not found." }
    if ((Get-Item -LiteralPath $Path).Length -lt 1024) { throw "$Label file is unexpectedly small." }
    $stream = [IO.File]::OpenRead($Path)
    try {
        if ($stream.ReadByte() -ne 0x4D -or $stream.ReadByte() -ne 0x5A) { throw "$Label file is not a PE executable." }
    }
    finally { $stream.Dispose() }
}

function Get-FileDigest {
    param([string]$Path)
    return [pscustomobject]@{
        size = (Get-Item -LiteralPath $Path).Length
        sha256 = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    }
}

function Get-BytesDigest {
    param([byte[]]$Bytes)
    $hasher = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($hasher.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
    finally { $hasher.Dispose() }
}

function Assert-TargetDigest {
    param($Target, $Digest, [string]$Location)
    if ($Digest.size -ne $Target.size -or $Digest.sha256 -cne $Target.sha256) {
        throw "Content mismatch for $($Target.objectKey) at $Location."
    }
}

function Format-Megabytes {
    param([long]$Bytes)
    return ([math]::Round($Bytes / 1MB, 2)).ToString('0.00', [Globalization.CultureInfo]::InvariantCulture)
}

function ConvertTo-HtmlText {
    param([AllowEmptyString()][string]$Value = '')
    return [Net.WebUtility]::HtmlEncode($Value)
}

function New-PublishTarget {
    param(
        [string]$ObjectKey, [string]$ContentType, [bool]$Immutable,
        [string]$SourcePath = '', [AllowEmptyString()][string]$Text = '',
        [switch]$TextContent, [string]$ContentDisposition = ''
    )
    $bytes = $null
    if ($TextContent) {
        $bytes = $utf8NoBom.GetBytes($Text)
        $digest = [pscustomobject]@{ size = $bytes.LongLength; sha256 = Get-BytesDigest $bytes }
    }
    else { $digest = Get-FileDigest $SourcePath }
    $localPath = [IO.Path]::GetFullPath((Join-Path $outputFull $ObjectKey.Replace('/', [IO.Path]::DirectorySeparatorChar)))
    if (-not $localPath.StartsWith($outputFull.TrimEnd([char[]]'\/') + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Publish target escapes the output directory.'
    }
    return [pscustomobject]@{
        objectKey = $ObjectKey
        immutable = $Immutable
        localPath = $localPath
        sourcePath = $SourcePath
        bytes = $bytes
        url = "$base/$ObjectKey"
        size = $digest.size
        sha256 = $digest.sha256
        contentType = $ContentType
        cacheControl = if ($Immutable) { 'public, max-age=31536000, immutable' } else { 'no-cache, max-age=0' }
        contentDisposition = $ContentDisposition
    }
}

function Assert-LocalImmutableTargets {
    param($Targets)
    foreach ($target in $Targets | Where-Object { $_.immutable }) {
        if ([IO.Directory]::Exists($target.localPath)) { throw "A directory occupies $($target.objectKey)." }
        if ([IO.File]::Exists($target.localPath)) {
            Assert-TargetDigest $target (Get-FileDigest $target.localPath) 'local staging'
        }
    }
}

function Write-StagedTarget {
    param($Target)
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Target.localPath))
    $temporaryPath = $Target.localPath + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
    try {
        if ($null -ne $Target.bytes) { [IO.File]::WriteAllBytes($temporaryPath, $Target.bytes) }
        else { [IO.File]::Copy($Target.sourcePath, $temporaryPath, $false) }
        Assert-TargetDigest $Target (Get-FileDigest $temporaryPath) 'staging copy'
        if ($Target.immutable -and [IO.File]::Exists($Target.localPath)) {
            Assert-TargetDigest $Target (Get-FileDigest $Target.localPath) 'local staging'
            return
        }
        if ([IO.File]::Exists($Target.localPath)) { [IO.File]::Replace($temporaryPath, $Target.localPath, [NullString]::Value) }
        else {
            try { [IO.File]::Move($temporaryPath, $Target.localPath) }
            catch [IO.IOException] {
                if (-not [IO.File]::Exists($Target.localPath)) { throw }
                if ($Target.immutable) { Assert-TargetDigest $Target (Get-FileDigest $Target.localPath) 'concurrent local staging' }
                else { [IO.File]::Replace($temporaryPath, $Target.localPath, [NullString]::Value) }
            }
        }
    }
    finally { if ([IO.File]::Exists($temporaryPath)) { [IO.File]::Delete($temporaryPath) } }
}

function New-DependencyHtml {
    param($Dependencies)
    $items = @()
    foreach ($name in @('cloudflared', 'ngrok')) {
        if ($Dependencies.Contains($name)) {
            $dep = $Dependencies[$name]
            $items += "<li><a href=`"$(ConvertTo-HtmlText $dep.url)`">$name.exe</a> &middot; $(Format-Megabytes $dep.size) MB &middot; <code>$(ConvertTo-HtmlText $dep.sha256)</code></li>"
        }
    }
    if ($items.Count -eq 0) { return '<p class="note">No dependency mirrors were uploaded for this release; clients will use the official download sources.</p>' }
    return '<ul class="dep-list">' + ($items -join "`n") + '</ul>'
}

if ($DryRun -and $Upload) { throw 'Choose either -DryRun or -Upload.' }
if ($Upload) { throw 'R2 sync runs only from a published GitHub Release. Run Sync published release to R2 with an existing tag on GitHub.' }
$DryRun = $true
if (-not $PubspecPath) { $PubspecPath = Join-Path $projectDir 'app\pubspec.yaml' }
$application = Get-EasyTunnelApplicationVersion -PubspecPath $PubspecPath
if (-not $Version) { $Version = $application.Version }
$layout = Get-EasyTunnelReleaseLayout -Version $Version -Channel $Channel
if ($layout.Version -cne $application.Version) { throw 'Release version and pubspec.yaml version differ.' }
$Channel = $layout.Channel

try { $publicUri = [uri]$BaseUrl; $r2Uri = [uri]$R2Endpoint }
catch { throw 'Release endpoints must be valid HTTPS URLs.' }
foreach ($uri in @($publicUri, $r2Uri)) {
    if (-not $uri.IsAbsoluteUri -or $uri.Scheme -ne 'https' -or -not $uri.Host -or $uri.Query -or $uri.Fragment -or $uri.UserInfo) {
        throw 'Release endpoints must be HTTPS URLs without credentials, queries, or fragments.'
    }
}
$base = $publicUri.AbsoluteUri.TrimEnd('/')
$r2Base = $r2Uri.AbsoluteUri.TrimEnd('/')
if ([string]::IsNullOrWhiteSpace($R2Bucket) -or $R2Bucket -match '[/\\\s]') { throw 'Invalid R2 bucket name.' }
if (-not $InstallerPath) { $InstallerPath = Join-Path $projectDir "dist\$($layout.InstallerName)" }
if (-not $ChangelogPath) { $ChangelogPath = Join-Path $projectDir "docs\releases\v$Version.md" }
if (-not $DependencyDirectory) { $DependencyDirectory = Join-Path $projectDir 'dist\deps' }
if (-not $CloudflaredPath -and (Test-Path -LiteralPath (Join-Path $DependencyDirectory 'cloudflared.exe') -PathType Leaf)) { $CloudflaredPath = Join-Path $DependencyDirectory 'cloudflared.exe' }
if (-not $NgrokPath -and (Test-Path -LiteralPath (Join-Path $DependencyDirectory 'ngrok.exe') -PathType Leaf)) { $NgrokPath = Join-Path $DependencyDirectory 'ngrok.exe' }
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $projectDir "app\build\release_artifacts\$($layout.Tag)" }
$outputFull = [IO.Path]::GetFullPath($OutputDirectory)
$installerFull = [IO.Path]::GetFullPath($InstallerPath)
if ([IO.Path]::GetFileName($installerFull) -cne $layout.InstallerName) { throw 'Installer filename and release version differ.' }
Assert-PeFile $installerFull 'Installer'
$changelogFull = [IO.Path]::GetFullPath($ChangelogPath)
if (-not (Test-Path -LiteralPath $changelogFull -PathType Leaf)) { throw 'Release changelog was not found.' }
if (-not $AllowMissingDependencies -and (-not $CloudflaredPath -or -not $NgrokPath)) { throw 'Both dependency mirrors are required. Use -AllowMissingDependencies for an explicit omission.' }
if ($CloudflaredPath) { $CloudflaredPath = [IO.Path]::GetFullPath($CloudflaredPath); Assert-PeFile $CloudflaredPath 'cloudflared' }
if ($NgrokPath) { $NgrokPath = [IO.Path]::GetFullPath($NgrokPath); Assert-PeFile $NgrokPath 'ngrok' }

if (-not $PublishedAt) { $publishedAtUtc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ') }
else {
    try { $publishedAtUtc = [DateTimeOffset]::Parse($PublishedAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ') }
    catch { throw 'Invalid PublishedAt value.' }
}
$channelLabel = switch ($Channel) {
    'stable' { ([string][char]0x7A33) + ([string][char]0x5B9A) + ([string][char]0x7248) }
    'rc' { ([string][char]0x5019) + ([string][char]0x9009) + ([string][char]0x7248) }
    'beta' { ([string][char]0x6D4B) + ([string][char]0x8BD5) + ([string][char]0x7248) }
}
$targets = New-Object Collections.Generic.List[object]
$installerTarget = New-PublishTarget -ObjectKey $layout.InstallerKey -ContentType 'application/octet-stream' -Immutable $true -SourcePath $installerFull -ContentDisposition "attachment; filename=`"$($layout.InstallerName)`""
$targets.Add($installerTarget)
$targets.Add((New-PublishTarget -ObjectKey $layout.ReleaseChecksumsKey -ContentType 'text/plain; charset=utf-8' -Immutable $true -TextContent -Text "$($installerTarget.sha256) *$($layout.InstallerName)`n"))
$targets.Add((New-PublishTarget -ObjectKey $layout.NotesKey -ContentType 'text/markdown; charset=utf-8' -Immutable $true -SourcePath $changelogFull))
$dependencies = [ordered]@{}
$dependencySums = New-Object Collections.Generic.List[string]
foreach ($dependency in @(
    [pscustomobject]@{ name = 'cloudflared'; path = $CloudflaredPath },
    [pscustomobject]@{ name = 'ngrok'; path = $NgrokPath }
)) {
    if ($dependency.path) {
        $target = New-PublishTarget -ObjectKey "$($layout.DependencyRoot)/$($dependency.name).exe" -ContentType 'application/octet-stream' -Immutable $true -SourcePath $dependency.path -ContentDisposition "attachment; filename=`"$($dependency.name).exe`""
        $targets.Add($target)
        $dependencies[$dependency.name] = [ordered]@{ url = $target.url; size = $target.size; sha256 = $target.sha256 }
        $dependencySums.Add("$($target.sha256) *$($dependency.name).exe")
        if ($Channel -eq 'stable') {
            $targets.Add((New-PublishTarget -ObjectKey "bin/$($dependency.name).exe" -ContentType 'application/octet-stream' -Immutable $false -SourcePath $dependency.path -ContentDisposition $target.contentDisposition))
        }
    }
}
if ($dependencySums.Count -gt 0) {
    $sumsText = ($dependencySums -join "`n") + "`n"
    $targets.Add((New-PublishTarget -ObjectKey $layout.DependencyChecksumsKey -ContentType 'text/plain; charset=utf-8' -Immutable $true -TextContent -Text $sumsText))
    if ($Channel -eq 'stable') { $targets.Add((New-PublishTarget -ObjectKey 'bin/SHA256SUMS.txt' -ContentType 'text/plain; charset=utf-8' -Immutable $false -TextContent -Text $sumsText)) }
}
$versionObjects = @($targets | Where-Object { $_.immutable } | Sort-Object objectKey | ForEach-Object {
    [ordered]@{ objectKey = $_.objectKey; size = $_.size; sha256 = $_.sha256 }
})
$versionManifest = [ordered]@{ schemaVersion = 1; version = $Version; channel = $Channel; buildNumber = $application.BuildNumber; objects = $versionObjects }
$targets.Add((New-PublishTarget -ObjectKey $layout.VersionManifestKey -ContentType 'application/json; charset=utf-8' -Immutable $true -TextContent -Text (($versionManifest | ConvertTo-Json -Depth 10) + "`n")))
$githubUrl = "https://github.com/c898398828/easy_tunnel/releases/download/$($layout.Tag)/$($layout.InstallerName)"
$manifest = [ordered]@{
    schemaVersion = 1
    channel = $Channel
    version = $Version
    tag = $layout.Tag
    publishedAt = $publishedAtUtc
    releaseNotesUrl = "$base/$($layout.NotesKey)"
    downloads = [ordered]@{ 'windows-x64' = [ordered]@{ fileName = $layout.InstallerName; url = $installerTarget.url; size = $installerTarget.size; sha256 = $installerTarget.sha256 } }
    mirrors = @($githubUrl)
}
if ($dependencies.Count -gt 0) { $manifest['dependencies'] = $dependencies }
$targets.Add((New-PublishTarget -ObjectKey $layout.ManifestKey -ContentType 'application/json; charset=utf-8' -Immutable $false -TextContent -Text (($manifest | ConvertTo-Json -Depth 10) + "`n")))
$templatePath = Join-Path $scriptDir 'templates\release_index.html'
$html = [IO.File]::ReadAllText($templatePath)
$replacements = [ordered]@{
    '__PREFIX__' = $layout.Prefix
    '__CHANNEL_LINKS__' = "<a aria-current=`"page`" href=`"./index.html`">$channelLabel v$Version</a>"
    '__VERSION__' = ConvertTo-HtmlText $Version
    '__BUILD_NUMBER__' = ConvertTo-HtmlText $application.BuildNumber
    '__CHANNEL_LABEL__' = ConvertTo-HtmlText $channelLabel
    '__PUBLISHED_AT__' = ConvertTo-HtmlText $publishedAtUtc
    '__INSTALLER_NAME__' = ConvertTo-HtmlText $layout.InstallerName
    '__INSTALLER_URL__' = ConvertTo-HtmlText $installerTarget.url
    '__INSTALLER_SIZE__' = ConvertTo-HtmlText (Format-Megabytes $installerTarget.size)
    '__INSTALLER_BYTES__' = [string]$installerTarget.size
    '__INSTALLER_SHA256__' = ConvertTo-HtmlText $installerTarget.sha256
    '__GITHUB_URL__' = ConvertTo-HtmlText $githubUrl
    '__CHANGELOG_URL__' = ConvertTo-HtmlText "$base/$($layout.NotesKey)"
    '__DEPENDENCIES__' = New-DependencyHtml $dependencies
    '__BASE_URL__' = ConvertTo-HtmlText $base
    '__MANIFEST_KEY__' = ConvertTo-HtmlText $layout.ManifestKey
    '__MANIFEST_URL__' = ConvertTo-HtmlText "$base/$($layout.ManifestKey)"
    '__HEALTH_KEY__' = ConvertTo-HtmlText $layout.HealthKey
    '__INSTALLER_URL_JSON__' = ConvertTo-Json -InputObject $installerTarget.url -Compress
    '__GITHUB_URL_JSON__' = ConvertTo-Json -InputObject $githubUrl -Compress
    '__CHANGELOG_URL_JSON__' = ConvertTo-Json -InputObject "$base/$($layout.NotesKey)" -Compress
    '__BASE_URL_JSON__' = ConvertTo-Json -InputObject $base -Compress
    '__MANIFEST_URL_JSON__' = ConvertTo-Json -InputObject "$base/$($layout.ManifestKey)" -Compress
    '__HEALTH_URL_JSON__' = ConvertTo-Json -InputObject "$base/$($layout.HealthKey)" -Compress
    '__RELEASE_SUMS_URL_JSON__' = ConvertTo-Json -InputObject "$base/$($layout.ReleaseChecksumsKey)" -Compress
    '__DEPENDENCY_SUMS_URL_JSON__' = ConvertTo-Json -InputObject $(if ($dependencySums.Count -gt 0) { "$base/$($layout.DependencyChecksumsKey)" } else { '' }) -Compress
    '__DEPENDENCIES_JSON__' = ConvertTo-Json -InputObject $dependencies -Depth 10 -Compress
}
foreach ($token in $replacements.Keys) { $html = $html.Replace($token, $replacements[$token]) }
if ($html -match '__[A-Z0-9_]+__') { throw 'Release page contains unresolved template tokens.' }
$targets.Add((New-PublishTarget -ObjectKey $layout.IndexKey -ContentType 'text/html; charset=utf-8' -Immutable $false -TextContent -Text $html))
$targets.Add((New-PublishTarget -ObjectKey $layout.HealthKey -ContentType 'text/plain; charset=utf-8' -Immutable $false -TextContent -Text "EasyTunnel OK`nversion=$Version`nchannel=$Channel`n"))

Assert-LocalImmutableTargets $targets
foreach ($target in $targets) { Write-StagedTarget $target }
$targetReport = [ordered]@{
    schemaVersion = 1
    version = $Version
    channel = $Channel
    tag = $layout.Tag
    buildNumber = $application.BuildNumber
    publishedAt = $publishedAtUtc
    targets = @($targets | Sort-Object @{ Expression = { -not $_.immutable } }, objectKey | ForEach-Object {
        [ordered]@{
            objectKey = $_.objectKey; channel = $Channel; immutable = $_.immutable; localPath = $_.localPath
            url = $_.url; size = $_.size; sha256 = $_.sha256; contentType = $_.contentType; cacheControl = $_.cacheControl
        }
    })
}
$reportPath = Join-Path $outputFull 'publish-targets.json'
[IO.File]::WriteAllText($reportPath, (($targetReport | ConvertTo-Json -Depth 10) + "`n"), $utf8NoBom)
if ($DryRun) {
    Write-Host "Dry run complete for $($layout.Tag) ($Channel), Build $($application.BuildNumber)."
    foreach ($target in $targetReport.targets) { Write-Host "$($target.objectKey)  $($target.size) bytes  $($target.sha256)" }
    Write-Host "Publish targets saved to $reportPath"
    return
}
