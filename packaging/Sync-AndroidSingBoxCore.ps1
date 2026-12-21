#requires -Version 7.0
[CmdletBinding(PositionalBinding = $false)]
param(
    [string]$Version = '',
    [string]$CacheDir = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = Split-Path -Parent $PSScriptRoot
$manifestPath = Join-Path $root 'crates/core_dist/core-manifest.json'
$jniRoot = Join-Path $root 'apps/client/android/app/src/main/jniLibs'
$licenseRoot = Join-Path $root 'apps/client/android/app/src/main/assets/sing-box'

if ([string]::IsNullOrWhiteSpace($Version)) {
    $Version = [string]((Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json).version)
}
if ([string]::IsNullOrWhiteSpace($CacheDir)) {
    $CacheDir = Join-Path $root 'target/android-core-cache'
}

$headers = @{
    Accept       = 'application/vnd.github+json'
    'User-Agent' = 'Chengliu-android-core-sync'
}
$release = Invoke-RestMethod `
    -Uri "https://api.github.com/repos/SagerNet/sing-box/releases/tags/v$Version" `
    -Headers $headers `
    -TimeoutSec 60

$architectures = @(
    @{ asset = "sing-box-$Version-android-arm64.tar.gz"; abi = 'arm64-v8a' },
    @{ asset = "sing-box-$Version-android-amd64.tar.gz"; abi = 'x86_64' },
    @{ asset = "sing-box-$Version-android-arm.tar.gz"; abi = 'armeabi-v7a' },
    @{ asset = "sing-box-$Version-android-386.tar.gz"; abi = 'x86' }
)

function Get-AssetSha256($asset) {
    $digest = [string]$asset.digest
    if ($digest -match '^sha256:([0-9a-fA-F]{64})$') {
        return $Matches[1].ToLowerInvariant()
    }
    throw "GitHub asset $($asset.name) has no SHA-256 digest."
}

New-Item -ItemType Directory -Path $CacheDir -Force | Out-Null
New-Item -ItemType Directory -Path $jniRoot -Force | Out-Null
New-Item -ItemType Directory -Path $licenseRoot -Force | Out-Null

foreach ($item in $architectures) {
    $asset = @($release.assets | Where-Object { $_.name -ceq $item.asset })
    if ($asset.Count -ne 1) {
        throw "Expected one official Android core asset named $($item.asset)."
    }
    $asset = $asset[0]
    $expectedSha = Get-AssetSha256 $asset
    $archive = Join-Path $CacheDir $asset.name
    if (-not (Test-Path -LiteralPath $archive) -or
        (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant() -cne $expectedSha) {
        Invoke-WebRequest `
            -Uri ([string]$asset.browser_download_url) `
            -OutFile $archive `
            -Headers @{ 'User-Agent' = 'Chengliu-android-core-sync' } `
            -TimeoutSec 600
    }
    $actualSha = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualSha -cne $expectedSha) {
        throw "SHA-256 mismatch for $($asset.name): expected $expectedSha, got $actualSha"
    }

    $stage = Join-Path ([IO.Path]::GetTempPath()) ('chengliu-android-core-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    try {
        $listing = @(tar -tzf $archive)
        $archivePrefix = ($item.asset -replace '\.tar\.gz$', '/')
        foreach ($entry in $listing) {
            $normalized = ([string]$entry).Replace('\', '/')
            if ($normalized.StartsWith('/') -or $normalized.Contains('..') -or
                -not $normalized.StartsWith($archivePrefix, [StringComparison]::Ordinal)) {
                throw "Unexpected path in $($asset.name): $normalized"
            }
            $leaf = $normalized.Substring($archivePrefix.Length)
            if ($leaf -and $leaf -notin @('LICENSE', 'sing-box')) {
                throw "Unexpected file in $($asset.name): $leaf"
            }
        }
        $payload = @($listing | Where-Object { $_ -match "/(sing-box|LICENSE)$" })
        if ($payload.Count -ne 2) {
            throw "Unexpected archive layout in $($asset.name)."
        }
        tar -xzf $archive -C $stage
        $directory = Join-Path $stage ("sing-box-$Version-android-" + $item.abi.Replace('_', ''))
        if (-not (Test-Path -LiteralPath $directory)) {
            $directory = Get-ChildItem -LiteralPath $stage -Directory | Select-Object -First 1 -ExpandProperty FullName
        }
        $binary = Join-Path $directory 'sing-box'
        $license = Join-Path $directory 'LICENSE'
        if (-not (Test-Path -LiteralPath $binary) -or -not (Test-Path -LiteralPath $license)) {
            throw "Archive $($asset.name) is missing sing-box or LICENSE."
        }
        $abiDir = Join-Path $jniRoot $item.abi
        New-Item -ItemType Directory -Path $abiDir -Force | Out-Null
        Copy-Item -LiteralPath $binary -Destination (Join-Path $abiDir 'libsingbox.so') -Force
        Copy-Item -LiteralPath $license -Destination (Join-Path $licenseRoot ("LICENSE-$($item.abi).txt")) -Force
    } finally {
        if (Test-Path -LiteralPath $stage) {
            Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

$manifest = [ordered]@{
    source = 'https://github.com/SagerNet/sing-box'
    version = $Version
    assets = @($architectures | ForEach-Object {
        $descriptor = $_
        $asset = $release.assets | Where-Object { $_.name -ceq $descriptor.asset }
        [ordered]@{
            abi = $descriptor.abi
            archive = $descriptor.asset
            sha256 = Get-AssetSha256 $asset
        }
    })
}
$manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $licenseRoot 'manifest.json') -Encoding utf8
Write-Host "Android sing-box cores v$Version are staged under $jniRoot" -ForegroundColor Green
