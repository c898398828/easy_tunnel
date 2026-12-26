function Get-EasyTunnelReleaseLayout {
    param(
        [Parameter(Mandatory = $true)][string]$Version,
        [string]$Channel = ''
    )
    $match = [regex]::Match($Version, '^(?<base>[0-9]+\.[0-9]+\.[0-9]+)(?:-(?<channel>rc|beta)\.(?<number>[1-9][0-9]*))?$')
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
        NotesKey = "changelog/$Version.md"
        ManifestKey = "$($prefix)latest.json"
        IndexKey = "$($prefix)index.html"
        HealthKey = "$($prefix)health.txt"
    }
}

