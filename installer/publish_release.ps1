[CmdletBinding()]
param(
    [string]$Version = '',
    [string]$Channel = '',
    [string]$InstallerPath = '',
    [string]$ChangelogPath = '',
    [string]$CloudflaredPath = '',
    [string]$NgrokPath = '',
    [string]$DependencyDirectory = '',
    [string]$BaseUrl = 'https://tunnel.0uu0.xyz',
    [string]$OutputDirectory = '',
    [string]$PublishedAt = '',
    [switch]$AllowMissingDependencies,
    [switch]$DryRun,
    [switch]$Upload
)

$ErrorActionPreference = 'Stop'
$scriptDir = [IO.Path]::GetFullPath((Split-Path -Parent $MyInvocation.MyCommand.Path))
$projectDir = [IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
$utf8NoBom = New-Object Text.UTF8Encoding($false)

function Assert-PeFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Label
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "$Label not found: $Path"
    }
    $item = Get-Item -LiteralPath $Path
    if ($item.Length -lt 1024) {
        throw "$Label is unexpectedly small: $($item.Length) bytes"
    }
    $stream = [IO.File]::OpenRead($Path)
    try {
        $first = $stream.ReadByte()
        $second = $stream.ReadByte()
        if ($first -ne 0x4D -or $second -ne 0x5A) {
            throw "$Label is not a Windows PE executable: $Path"
        }
    }
    finally {
        $stream.Dispose()
    }
}

function Get-Sha256 {
    param([Parameter(Mandatory = $true)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Format-Megabytes {
    param([Parameter(Mandatory = $true)][long]$Bytes)
    return ([math]::Round($Bytes / 1MB, 2)).ToString(
        '0.00',
        [Globalization.CultureInfo]::InvariantCulture
    )
}

function ConvertTo-HtmlText {
    param([AllowEmptyString()][string]$Value = '')
    return [Net.WebUtility]::HtmlEncode($Value)
}

function New-DependencyHtml {
    param($Dependencies)
    $items = @()
    if ($Dependencies.Contains('cloudflared')) {
        $dep = $Dependencies['cloudflared']
        $items += "<li><a href=`"$(ConvertTo-HtmlText $dep.url)`">cloudflared.exe</a> &middot; $(Format-Megabytes $dep.size) MB &middot; <code>$(ConvertTo-HtmlText $dep.sha256)</code></li>"
    }
    if ($Dependencies.Contains('ngrok')) {
        $dep = $Dependencies['ngrok']
        $items += "<li><a href=`"$(ConvertTo-HtmlText $dep.url)`">ngrok.exe</a> &middot; $(Format-Megabytes $dep.size) MB &middot; <code>$(ConvertTo-HtmlText $dep.sha256)</code></li>"
    }
    if ($items.Count -eq 0) {
        return '<p class="note">No dependency mirrors were uploaded for this release; clients will use the official download sources.</p>'
    }
    return '<ul class="dep-list">' + ($items -join "`n") + '</ul>'
}

if ($DryRun -and $Upload) {
    throw 'Choose either -DryRun or -Upload, not both.'
}
if (!$Version) {
    $spec = [IO.File]::ReadAllText((Join-Path $projectDir 'app\pubspec.yaml'))
    $Version = [regex]::Match($spec, '(?m)^version:\s*([^+\s]+)').Groups[1].Value
}
. (Join-Path $scriptDir 'release_layout.ps1')
$layout = Get-EasyTunnelReleaseLayout -Version $Version -Channel $Channel
$Channel = $layout.Channel
$tag = $layout.Tag
if ($Upload) {
    throw 'R2 sync runs only from a published GitHub Release. Run Sync published release to R2 with an existing tag on GitHub.'
}
$channelLabel = switch ($Channel) {
    'stable' { ([string][char]0x7A33) + ([string][char]0x5B9A) + ([string][char]0x7248) }
    'rc' { ([string][char]0x5019) + ([string][char]0x9009) + ([string][char]0x7248) }
    'beta' { ([string][char]0x6D4B) + ([string][char]0x8BD5) + ([string][char]0x7248) }
}
$base = $BaseUrl.TrimEnd('/')
if ($base -notmatch '^https://') {
    throw 'BaseUrl must use https://'
}
if ([string]::IsNullOrWhiteSpace($InstallerPath)) {
    $InstallerPath = Join-Path $projectDir "dist\EasyTunnel-Setup-v$Version.exe"
}
if ([string]::IsNullOrWhiteSpace($ChangelogPath)) {
    $ChangelogPath = Join-Path $projectDir "docs\releases\v$Version.md"
}
if ([string]::IsNullOrWhiteSpace($DependencyDirectory)) {
    $DependencyDirectory = Join-Path $projectDir 'dist\deps'
}
if ([string]::IsNullOrWhiteSpace($CloudflaredPath)) {
    $candidate = Join-Path $DependencyDirectory 'cloudflared.exe'
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
        $CloudflaredPath = $candidate
    }
}
if ([string]::IsNullOrWhiteSpace($NgrokPath)) {
    $candidate = Join-Path $DependencyDirectory 'ngrok.exe'
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
        $NgrokPath = $candidate
    }
}
if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
    $OutputDirectory = Join-Path $projectDir "app\build\release_artifacts\$tag"
}

$installerFull = [IO.Path]::GetFullPath($InstallerPath)
$installerName = [IO.Path]::GetFileName($installerFull)
$expectedInstallerName = "EasyTunnel-Setup-v$Version.exe"
if ($installerName -ne $expectedInstallerName) {
    throw "Installer filename must be $expectedInstallerName, got $installerName"
}
Assert-PeFile -Path $installerFull -Label 'Installer'

$changelogFull = [IO.Path]::GetFullPath($ChangelogPath)
if (-not (Test-Path -LiteralPath $changelogFull -PathType Leaf)) {
    throw "Release changelog not found: $changelogFull"
}

$cloudflaredFull = $null
$ngrokFull = $null
if (-not [string]::IsNullOrWhiteSpace($CloudflaredPath)) {
    $cloudflaredFull = [IO.Path]::GetFullPath($CloudflaredPath)
    Assert-PeFile -Path $cloudflaredFull -Label 'cloudflared'
}
if (-not [string]::IsNullOrWhiteSpace($NgrokPath)) {
    $ngrokFull = [IO.Path]::GetFullPath($NgrokPath)
    Assert-PeFile -Path $ngrokFull -Label 'ngrok'
}
if (-not $AllowMissingDependencies -and ($null -eq $cloudflaredFull -or $null -eq $ngrokFull)) {
    throw 'Both dependency mirrors are required. Pass -CloudflaredPath and -NgrokPath, or -AllowMissingDependencies.'
}

if ([string]::IsNullOrWhiteSpace($PublishedAt)) {
    $publishedAtUtc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
}
else {
    try {
        $publishedAtUtc = [DateTimeOffset]::Parse(
            $PublishedAt,
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::AssumeUniversal
        ).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')
    }
    catch {
        throw "Invalid PublishedAt value: $PublishedAt"
    }
}

$outputFull = [IO.Path]::GetFullPath($OutputDirectory)
$releaseRelative = "releases/$tag/$installerName"
$releaseDir = Join-Path $outputFull "releases\$tag"
$binDir = Join-Path $outputFull $layout.DependencyRoot
$null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName((Join-Path $outputFull $layout.ManifestKey)))
$changelogDir = Join-Path $outputFull 'changelog'
foreach ($directory in @($releaseDir, $binDir, $changelogDir)) {
    $null = [IO.Directory]::CreateDirectory($directory)
}

$stagedInstaller = Join-Path $releaseDir $installerName
Copy-Item -LiteralPath $installerFull -Destination $stagedInstaller -Force
$stagedChangelog = Join-Path $changelogDir "$Version.md"
Copy-Item -LiteralPath $changelogFull -Destination $stagedChangelog -Force

$installerHash = Get-Sha256 $stagedInstaller
$installerSize = (Get-Item -LiteralPath $stagedInstaller).Length
$releaseSums = "$installerHash *$installerName`n"
$null = [IO.Directory]::CreateDirectory($releaseDir)
[IO.File]::WriteAllText(
    (Join-Path $releaseDir 'SHA256SUMS.txt'),
    $releaseSums,
    $utf8NoBom
)

$dependencies = [ordered]@{}
$binSums = New-Object Collections.Generic.List[string]
if ($null -ne $cloudflaredFull) {
    $stagedCloudflared = Join-Path $binDir 'cloudflared.exe'
    Copy-Item -LiteralPath $cloudflaredFull -Destination $stagedCloudflared -Force
    $cloudflaredHash = Get-Sha256 $stagedCloudflared
    $cloudflaredSize = (Get-Item -LiteralPath $stagedCloudflared).Length
    $dependencies['cloudflared'] = [ordered]@{
        url = "$base/$($layout.DependencyRoot)/cloudflared.exe"
        size = $cloudflaredSize
        sha256 = $cloudflaredHash
    }
    $binSums.Add("$cloudflaredHash *cloudflared.exe")
}
if ($null -ne $ngrokFull) {
    $stagedNgrok = Join-Path $binDir 'ngrok.exe'
    Copy-Item -LiteralPath $ngrokFull -Destination $stagedNgrok -Force
    $ngrokHash = Get-Sha256 $stagedNgrok
    $ngrokSize = (Get-Item -LiteralPath $stagedNgrok).Length
    $dependencies['ngrok'] = [ordered]@{
        url = "$base/$($layout.DependencyRoot)/ngrok.exe"
        size = $ngrokSize
        sha256 = $ngrokHash
    }
    $binSums.Add("$ngrokHash *ngrok.exe")
}
if ($binSums.Count -gt 0) {
    [IO.File]::WriteAllText(
        (Join-Path $binDir 'SHA256SUMS.txt'),
        (($binSums -join "`n") + "`n"),
        $utf8NoBom
    )
}

$githubUrl = "https://github.com/c898398828/easy_tunnel/releases/download/$tag/$installerName"
$manifest = [ordered]@{
    schemaVersion = 1
    channel = $Channel
    version = $Version
    tag = $tag
    publishedAt = $publishedAtUtc
    releaseNotesUrl = "$base/changelog/$Version.md"
    downloads = [ordered]@{
        'windows-x64' = [ordered]@{
            fileName = $installerName
            url = "$base/$releaseRelative"
            size = $installerSize
            sha256 = $installerHash
        }
    }
    mirrors = @($githubUrl)
}
if ($dependencies.Count -gt 0) {
    $manifest['dependencies'] = $dependencies
}
$manifestJson = ($manifest | ConvertTo-Json -Depth 10) + "`n"
$manifestPath = Join-Path $outputFull $layout.ManifestKey
[IO.File]::WriteAllText($manifestPath, $manifestJson, $utf8NoBom)

$templatePath = Join-Path $scriptDir 'templates\release_index.html'
if (-not (Test-Path -LiteralPath $templatePath -PathType Leaf)) {
    throw "Release page template not found: $templatePath"
}
$html = [IO.File]::ReadAllText($templatePath)
$replacements = [ordered]@{
    '__PREFIX__' = $layout.Prefix
    '__CHANNEL_LINKS__' = "<a aria-current=`"page`" href=`"./index.html`">$channelLabel v$Version</a>"
    '__VERSION__' = ConvertTo-HtmlText $Version
    '__CHANNEL_LABEL__' = ConvertTo-HtmlText $channelLabel
    '__PUBLISHED_AT__' = ConvertTo-HtmlText $publishedAtUtc
    '__INSTALLER_NAME__' = ConvertTo-HtmlText $installerName
    '__INSTALLER_URL__' = ConvertTo-HtmlText "$base/$releaseRelative"
    '__INSTALLER_SIZE__' = ConvertTo-HtmlText (Format-Megabytes $installerSize)
    '__INSTALLER_SHA256__' = ConvertTo-HtmlText $installerHash
    '__GITHUB_URL__' = ConvertTo-HtmlText $githubUrl
    '__CHANGELOG_URL__' = ConvertTo-HtmlText "$base/changelog/$Version.md"
    '__DEPENDENCIES__' = New-DependencyHtml $dependencies
    '__BASE_URL__' = ConvertTo-HtmlText $base
}
foreach ($token in $replacements.Keys) {
    $html = $html.Replace($token, $replacements[$token])
}
if ($html -match '__[A-Z0-9_]+__') {
    throw 'Release page contains unresolved template tokens.'
}
$indexPath = Join-Path $outputFull $layout.IndexKey
[IO.File]::WriteAllText($indexPath, $html, $utf8NoBom)

Write-Host "Local preview only: $outputFull" -ForegroundColor Cyan
Write-Host "Channel:   $Channel ($channelLabel)"
Write-Host "Installer: $installerName ($(Format-Megabytes $installerSize) MB)"
Write-Host "SHA256:    $installerHash"
Write-Host "Manifest:  $manifestPath"
Write-Host "Page:      $indexPath"
