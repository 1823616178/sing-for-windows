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
    if ($localSha -ne $zeroSha -and $remoteRef -match '^refs/tags/(v\d+\.\d+\.\d+.*)$') {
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

$repoSlug = ''
if ($RemoteUrl -match 'cnb\.cool[:/]([^/]+/[^/.]+?)(?:\.git)?/?$') {
    $repoSlug = $Matches[1]
}
if ([string]::IsNullOrWhiteSpace($repoSlug)) {
    Write-Host "[pre-push] Remote '$RemoteUrl' is not a CNB repository; skipping CNB MSI auto-release."
    exit 0
}

$root = Split-Path -Parent $PSScriptRoot
$env:CHENGLIU_AUTO_MSI_ACTIVE = '1'

foreach ($entry in $pushedTags) {
    $tag = $entry.Tag
    $ver = $tag.TrimStart('v', 'V')
    Write-Host "==> [auto-msi] Detected version tag push '$tag' to CNB ($repoSlug)." -ForegroundColor Cyan
    Write-Host "==> [auto-msi] Building Windows MSI locally before publishing..." -ForegroundColor Cyan

    & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'Build-MsiInstaller.ps1') -Version $tag -InstallWix
    if ($LASTEXITCODE -ne 0) {
        Write-Error "[auto-msi] MSI packaging failed for $tag. Push aborted. (Use SKIP_AUTO_MSI=1 or --no-verify to skip.)"
        exit $LASTEXITCODE
    }

    # Push the tag ref first (with --no-verify) so CNB has the commit/tag before Release creation.
    Write-Host "==> [auto-msi] Pushing tag '$tag' to $RemoteName..." -ForegroundColor Cyan
    & git push --no-verify $RemoteName "$($entry.LocalRef):$($entry.RemoteRef)"
    if ($LASTEXITCODE -ne 0) {
        exit $LASTEXITCODE
    }

    $msiFile = Join-Path $root "dist/Chengliu-$ver-x64.msi"
    $sumsFile = Join-Path $root 'dist/SHA256SUMS.txt'
    $pubArgs = @(
        '-NoProfile', '-File', (Join-Path $PSScriptRoot 'Publish-CnbRelease.ps1'),
        '-Tag', $tag,
        '-RepoSlug', $repoSlug,
        '-TargetCommitish', $entry.LocalSha,
        '-Files', $msiFile, $sumsFile
    )
    if ($tag -match '-') {
        $pubArgs += '-Prerelease'
    }
    Write-Host "==> [auto-msi] Uploading MSI and SHA256SUMS.txt to CNB Releases..." -ForegroundColor Cyan
    & pwsh @pubArgs
    if ($LASTEXITCODE -ne 0) {
        Write-Error "[auto-msi] Tag '$tag' was pushed, but CNB Release upload failed. Retry manually with packaging/Publish-CnbRelease.ps1 -Tag $tag"
        exit $LASTEXITCODE
    }
}

exit 0
