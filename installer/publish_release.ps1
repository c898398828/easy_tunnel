[CmdletBinding()]
param(
    [string]$Version = '1.2.0',
    [ValidateSet('stable', 'beta', 'rc')]
    [string]$Channel = 'stable',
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

function ConvertTo-CurlConfigValue {
    param([Parameter(Mandatory = $true)][string]$Value)
    return $Value.Replace('\', '\\').Replace('"', '\"')
}

function Read-PlainSecret {
    param([Parameter(Mandatory = $true)][string]$Prompt)
    $secure = Read-Host -Prompt $Prompt -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    }
    finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        $secure.Dispose()
    }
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
if (-not $DryRun -and -not $Upload) {
    $DryRun = $true
}
if ($Version -notmatch '^[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?$') {
    throw "Invalid version: $Version"
}
$tag = "v$Version"
$channelLabel = switch ($Channel) {
    'stable' { ([string][char]0x7A33) + ([string][char]0x5B9A) + ([string][char]0x7248) }
    'rc' { ([string][char]0x5019) + ([string][char]0x9009) + ([string][char]0x7248) }
    'beta' { ([string][char]0x6D4B) + ([string][char]0x8BD5) + ([string][char]0x7248) }
}
$base = $BaseUrl.TrimEnd('/')
$r2Base = $R2Endpoint.TrimEnd('/')
if ($base -notmatch '^https://') {
    throw 'BaseUrl must use https://'
}
if ($r2Base -notmatch '^https://') {
    throw 'R2Endpoint must use https://'
}
if ([string]::IsNullOrWhiteSpace($R2Bucket) -or $R2Bucket -match '[/\\]') {
    throw "Invalid R2 bucket name: $R2Bucket"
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
$binDir = Join-Path $outputFull 'bin'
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
        url = "$base/bin/cloudflared.exe"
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
        url = "$base/bin/ngrok.exe"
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
$manifestPath = Join-Path $outputFull 'latest.json'
[IO.File]::WriteAllText($manifestPath, $manifestJson, $utf8NoBom)

$templatePath = Join-Path $scriptDir 'templates\release_index.html'
if (-not (Test-Path -LiteralPath $templatePath -PathType Leaf)) {
    throw "Release page template not found: $templatePath"
}
$html = [IO.File]::ReadAllText($templatePath)
$replacements = [ordered]@{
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
$indexPath = Join-Path $outputFull 'index.html'
[IO.File]::WriteAllText($indexPath, $html, $utf8NoBom)

if ($DryRun) {
    Write-Host "Dry run complete: $outputFull" -ForegroundColor Cyan
    Write-Host "Channel:   $Channel ($channelLabel)"
    Write-Host "Installer: $installerName ($(Format-Megabytes $installerSize) MB)"
    Write-Host "SHA256:    $installerHash"
    Write-Host "Manifest:  $manifestPath"
    Write-Host "Page:      $indexPath"
    return
}

$accessKey = [Environment]::GetEnvironmentVariable('R2_ACCESS_KEY_ID')
$secretKey = [Environment]::GetEnvironmentVariable('R2_SECRET_ACCESS_KEY')
if ([string]::IsNullOrWhiteSpace($accessKey) -or [string]::IsNullOrWhiteSpace($secretKey)) {
    if (-not $PromptForCredentials) {
        throw 'Set R2_ACCESS_KEY_ID and R2_SECRET_ACCESS_KEY, or pass -PromptForCredentials.'
    }
    if ([string]::IsNullOrWhiteSpace($accessKey)) {
        $accessKey = Read-PlainSecret 'R2 Access Key ID'
    }
    if ([string]::IsNullOrWhiteSpace($secretKey)) {
        $secretKey = Read-PlainSecret 'R2 Secret Access Key'
    }
    if ([string]::IsNullOrWhiteSpace($accessKey) -or [string]::IsNullOrWhiteSpace($secretKey)) {
        throw 'R2 credentials were not provided.'
    }
}
if (-not (Get-Command curl.exe -ErrorAction SilentlyContinue)) {
    throw 'curl.exe was not found. Windows 10/11 includes curl; install it before uploading.'
}
$curlHelp = (& curl.exe --help all 2>$null | Out-String)
if ($curlHelp -notmatch '--aws-sigv4') {
    throw 'This curl.exe does not support --aws-sigv4. Update Windows curl before uploading.'
}
$curlAuthConfig = "user = `"$((ConvertTo-CurlConfigValue $accessKey))`:$((ConvertTo-CurlConfigValue $secretKey))`"`naws-sigv4 = `"aws:amz:auto:s3`"`n"

function Invoke-R2Upload {
    param(
        [Parameter(Mandatory = $true)][string]$LocalPath,
        [Parameter(Mandatory = $true)][string]$ObjectKey,
        [Parameter(Mandatory = $true)][string]$ContentType,
        [Parameter(Mandatory = $true)][string]$CacheControl,
        [string]$ContentDisposition = ''
    )
    $url = "$r2Base/$R2Bucket/$ObjectKey"
    $curlArgs = @(
        '--config', '-',
        '--fail',
        '--silent',
        '--show-error',
        '--retry', '2',
        '--retry-delay', '2',
        '--connect-timeout', '15',
        '--max-time', '900',
        '--request', 'PUT',
        '--upload-file', $LocalPath,
        '--header', "Content-Type: $ContentType",
        '--header', "Cache-Control: $CacheControl"
    )
    if (-not [string]::IsNullOrWhiteSpace($ContentDisposition)) {
        $curlArgs += @('--header', "Content-Disposition: $ContentDisposition")
    }
    $curlArgs += $url
    Write-Host "Uploading $ObjectKey ..." -ForegroundColor Yellow
    $curlAuthConfig | & curl.exe @curlArgs
    if ($LASTEXITCODE -ne 0) {
        throw "R2 upload failed for $ObjectKey (curl exit code $LASTEXITCODE)."
    }
}

if ($null -ne $cloudflaredFull) {
    Invoke-R2Upload -LocalPath (Join-Path $binDir 'cloudflared.exe') -ObjectKey 'bin/cloudflared.exe' -ContentType 'application/octet-stream' -CacheControl 'public, max-age=86400' -ContentDisposition 'attachment; filename="cloudflared.exe"'
}
if ($null -ne $ngrokFull) {
    Invoke-R2Upload -LocalPath (Join-Path $binDir 'ngrok.exe') -ObjectKey 'bin/ngrok.exe' -ContentType 'application/octet-stream' -CacheControl 'public, max-age=86400' -ContentDisposition 'attachment; filename="ngrok.exe"'
}
if ($binSums.Count -gt 0) {
    Invoke-R2Upload -LocalPath (Join-Path $binDir 'SHA256SUMS.txt') -ObjectKey 'bin/SHA256SUMS.txt' -ContentType 'text/plain; charset=utf-8' -CacheControl 'public, max-age=300'
}
Invoke-R2Upload -LocalPath $stagedInstaller -ObjectKey $releaseRelative -ContentType 'application/octet-stream' -CacheControl 'public, max-age=31536000, immutable' -ContentDisposition "attachment; filename=`"$installerName`""
Invoke-R2Upload -LocalPath (Join-Path $releaseDir 'SHA256SUMS.txt') -ObjectKey "releases/$tag/SHA256SUMS.txt" -ContentType 'text/plain; charset=utf-8' -CacheControl 'public, max-age=31536000, immutable'
Invoke-R2Upload -LocalPath $stagedChangelog -ObjectKey "changelog/$Version.md" -ContentType 'text/markdown; charset=utf-8' -CacheControl 'public, max-age=300'
Invoke-R2Upload -LocalPath $manifestPath -ObjectKey 'latest.json' -ContentType 'application/json; charset=utf-8' -CacheControl 'no-cache, max-age=60'
Invoke-R2Upload -LocalPath $indexPath -ObjectKey 'index.html' -ContentType 'text/html; charset=utf-8' -CacheControl 'no-cache, max-age=60'

function Wait-PublicHead {
    param([Parameter(Mandatory = $true)][string]$Url)
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        & curl.exe --fail --silent --show-error --head --connect-timeout 8 --max-time 30 $Url *> $null
        if ($LASTEXITCODE -eq 0) {
            return
        }
        & curl.exe --fail --silent --show-error --range '0-0' --output NUL --connect-timeout 8 --max-time 30 $Url *> $null
        if ($LASTEXITCODE -eq 0) {
            return
        }
        if ($attempt -lt 5) {
            Start-Sleep -Seconds 2
        }
    }
    throw "Public verification failed: $Url"
}

function Wait-PublicText {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [string]$Contains = ''
    )
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        $body = (& curl.exe --fail --silent --show-error --connect-timeout 8 --max-time 30 $Url 2>$null | Out-String)
        if ($LASTEXITCODE -eq 0 -and ([string]::IsNullOrEmpty($Contains) -or $body.Contains($Contains))) {
            return $body
        }
        if ($attempt -lt 5) {
            Start-Sleep -Seconds 2
        }
    }
    throw "Public verification failed: $Url"
}

Wait-PublicHead "$base/$releaseRelative"
if ($null -ne $cloudflaredFull) {
    Wait-PublicHead "$base/bin/cloudflared.exe"
}
if ($null -ne $ngrokFull) {
    Wait-PublicHead "$base/bin/ngrok.exe"
}
$publicManifest = Wait-PublicText "$base/latest.json"
$parsedManifest = ConvertFrom-Json $publicManifest
if ($parsedManifest.version -ne $Version) {
    throw "Public latest.json version mismatch: $($parsedManifest.version)"
}
$null = Wait-PublicText "$base/index.html" -Contains $installerName
try {
    $health = Wait-PublicText "$base/health.txt"
    if (-not $health.Contains('EasyTunnel OK')) {
        Write-Warning 'health.txt is reachable but does not contain EasyTunnel OK.'
    }
}
catch {
    Write-Warning 'health.txt verification failed; the release files are still published.'
}

Write-Host 'Release published and verified.' -ForegroundColor Green
Write-Host "Download: $base/index.html"
Write-Host "Manifest: $base/latest.json"
Write-Host "Installer: $base/$releaseRelative"
Write-Host "SHA256: $installerHash"
