function Get-EasyTunnelReleaseLayout {
    param(
        [Parameter(Mandatory = $true)][string]$Version,
        [string]$Channel = ''
    )
    $match = [regex]::Match($Version, '\A(?<base>(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))(?:-(?<channel>rc|beta)\.(?<number>0|[1-9][0-9]*))?\z')
    if (-not $match.Success) { throw "Unsupported release version: $Version" }
    $inferred = if ($match.Groups['channel'].Success) { $match.Groups['channel'].Value } else { 'stable' }
    if ($Channel -and $Channel -ne $inferred) { throw "Version $Version requires channel $inferred." }
    $prefix = if ($inferred -eq 'stable') { '' } else { "channels/$inferred/" }
    $tag = "v$Version"
    return [pscustomobject]@{
        Version = $Version
        BaseVersion = $match.Groups['base'].Value
        Tag = $tag
        Channel = $inferred
        Prerelease = $inferred -ne 'stable'
        Prefix = $prefix
        InstallerName = "EasyTunnel-Setup-v$Version.exe"
        ReleaseRoot = "releases/$tag"
        DependencyRoot = "releases/$tag/bin"
        InstallerKey = "releases/$tag/EasyTunnel-Setup-v$Version.exe"
        ReleaseChecksumsKey = "releases/$tag/SHA256SUMS.txt"
        DependencyChecksumsKey = "releases/$tag/bin/SHA256SUMS.txt"
        VersionManifestKey = "releases/$tag/release.json"
        NotesKey = "releases/$tag/CHANGELOG.md"
        ManifestKey = "$($prefix)latest.json"
        IndexKey = "$($prefix)index.html"
        HealthKey = "$($prefix)health.txt"
    }
}

function Get-EasyTunnelApplicationVersion {
    param([Parameter(Mandatory = $true)][string]$PubspecPath)
    $lines = @(Get-Content -LiteralPath $PubspecPath | Where-Object { $_ -match '^version:' })
    if ($lines.Count -ne 1) { throw 'pubspec.yaml must define one application version.' }
    $match = [regex]::Match($lines[0], '\Aversion:\s*(?<version>[^+\s]+)(?:\+(?<build>0|[1-9][0-9]*))?\s*(?:#.*)?\z')
    if (-not $match.Success) { throw 'Invalid application version in pubspec.yaml.' }
    $layout = Get-EasyTunnelReleaseLayout -Version $match.Groups['version'].Value
    $build = if ($match.Groups['build'].Success) { $match.Groups['build'].Value } else { '1' }
    $numericBuild = [long]0
    if (-not [long]::TryParse($build, [ref]$numericBuild)) { throw 'Application build number exceeds integer range.' }
    return [pscustomobject]@{
        Version = $layout.Version
        BuildNumber = $build
        Channel = $layout.Channel
    }
}

