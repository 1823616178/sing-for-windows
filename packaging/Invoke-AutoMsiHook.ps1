[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$RemoteName,
    [Parameter(Mandatory)][string]$RemoteUrl
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if ($env:SKIP_AUTO_MSI -eq '1' -or $env:CHENGLIU_AUTO_MSI_ACTIVE -eq '1') {
    exit 0
}

$zeroSha = '0000000000000000000000000000000000000000'
$pushedTags = [System.Collections.Generic.List[hashtable]]::new()

while ($null -ne ($line = [Console]::In.ReadLine())) {
    $trimmed = $line.Trim()
    if ([string]::IsNullOrWhiteSpace($trimmed)) { continue }
    $parts = $trimmed -split '\s+'
    if ($parts.Length -lt 4) { continue }
    $localRef = $parts[0]
    $localSha = $parts[1]
    $remoteRef = $parts[2]

    # Only trigger auto-packaging on newly pushed version tags (`refs/tags/v*`), never on normal branch pushes or deletions.
    if ($localSha -ne $zeroSha -and $remoteRef -match '^refs/tags/(v\d+\.\d+\.\d+)$') {
        $pushedTags.Add(@{
            Tag       = $Matches[1]
            LocalRef  = $localRef
            LocalSha  = $localSha
            RemoteRef = $remoteRef
        })
    }
}

if ($pushedTags.Count -eq 0) {
    exit 0
}

if ($RemoteUrl -notmatch '^(https://github\.com/|git@github\.com:)1823616178/sing-for-windows(?:\.git)?/?$') {
    exit 0
}

$env:CHENGLIU_AUTO_MSI_ACTIVE = '1'
foreach ($entry in $pushedTags) {
    $tag = $entry.Tag
    $commit = git rev-parse --verify "$($entry.LocalSha)^{commit}"
    if ($LASTEXITCODE -ne 0 -or $commit -ne (git rev-parse HEAD) -or (git status --porcelain)) {
        throw "Only release a tag from a clean checkout of its commit: $tag"
    }
    if ($entry.LocalRef -cne $entry.RemoteRef) { throw "Tag names must match: $tag" }
    $version = (cargo metadata --locked --no-deps --format-version 1 | ConvertFrom-Json).packages.version | Sort-Object -Unique
    if ($LASTEXITCODE -ne 0 -or "v$version" -cne $tag) { throw "Version mismatch: $tag" }
    & pwsh -NoProfile -File "$PSScriptRoot/Sync-SingBoxCore.ps1" -CheckOnly
    & pwsh -NoProfile -File "$PSScriptRoot/Build-MsiInstaller.ps1" -Version $tag -InstallWix -InstallTools -SkipCoreUpdateCheck
    if ($LASTEXITCODE -ne 0) { throw "Windows packaging failed for $tag." }
    & git push --no-verify $RemoteName "$($entry.LocalRef):$($entry.RemoteRef)"
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    & "$PSScriptRoot/Publish-GitHubRelease.ps1" -Tag $tag
}
exit 0
