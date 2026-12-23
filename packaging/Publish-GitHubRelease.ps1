#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^v\d+\.\d+\.\d+$')][string]$Tag,
    [string]$Body = '',
    [string]$OutputDir = (Join-Path $PSScriptRoot '../dist'),
    [switch]$VerifyOnly
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/InstallerFormats.ps1"
. "$PSScriptRoot/ReleaseAssets.ps1"
$repo = '1823616178/sing-for-windows'
$api = "https://api.github.com/repos/$repo"
$headers = @{ Accept = 'application/json'; 'User-Agent' = 'Chengliu-release' }
$expected = @{}
$version = $Tag.Substring(1)
$paths = @(Get-ChengliuReleaseFiles -Directory $OutputDir -Version $version)
$paths += @(Get-ChengliuPlatformFiles -Directory $OutputDir -Version $version)
foreach ($path in $paths) {
    $file = Get-Item -LiteralPath $path
    $expected[$file.Name] = @{
        Path = $file.FullName
        Size = $file.Length
        Digest = 'sha256:' + (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    }
}

function Test-ReleaseAssets($Release) {
    if ($Release.tag_name -cne $Tag -or $Release.prerelease) { throw "Unexpected release for $Tag" }
    if ($Release.assets.Count -ne $expected.Count) { throw "Unexpected asset count for $Tag" }
    foreach ($name in $expected.Keys) {
        $asset = @($Release.assets | Where-Object { $_.name -ceq $name })
        if ($asset.Count -ne 1 -or $asset[0].state -ne 'uploaded' -or
            $asset[0].size -ne $expected[$name].Size -or $asset[0].digest -ne $expected[$name].Digest) {
            throw "GitHub asset missing or incorrect: $name"
        }
    }
}

if (!$VerifyOnly) {
    if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REF -cne "refs/tags/$Tag" -or
        $env:GITHUB_REPOSITORY -cne $repo) { throw 'Publish from the GitHub release workflow.' }
    $token = $env:GH_TOKEN
    if (!$token) { throw 'Missing GH_TOKEN' }
    $auth = $headers.Clone()
    $auth.Authorization = "Bearer $token"
    $commit = git -C "$PSScriptRoot/.." rev-parse --verify "refs/tags/$Tag^{commit}"
    if ($LASTEXITCODE -ne 0) { throw "Missing local tag $Tag" }
    $remote = Invoke-RestMethod "$api/commits/$Tag" -Headers $auth -TimeoutSec 30
    if ($remote.sha -cne $commit) { throw "GitHub tag differs from local $Tag" }

    $releases = Invoke-RestMethod "$api/releases?per_page=100" -Headers $auth -TimeoutSec 30
    $release = $releases | Where-Object { $_.tag_name -ceq $Tag } | Select-Object -First 1
    if (!$release) {
        $coreManifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../crates/core_dist/core-manifest.json') -Raw | ConvertFrom-Json
        if (!$Body) { $Body = "澄流 $Tag" }
        $Body += @"


内置 SagerNet/sing-box v$($coreManifest.version)（GPLv3，[对应源码]($($coreManifest.source_repo)/tree/v$($coreManifest.version))）。

### Windows x64

请选择一种格式。升级时请沿用原格式。

- Setup.exe 为独立安装版（已内置官方 sing-box v$($coreManifest.version) 代理核心）。
- Portable.zip 为免安装版（已内置官方 sing-box v$($coreManifest.version) 代理核心）。完整解压到可写目录，运行 Chengliu 文件夹中的 chengliu.exe。升级前请退出程序并保留 ChengliuData 文件夹。
- MSI 提供按需 TUN 服务和应用内 MSI 升级（已内置官方 sing-box v$($coreManifest.version) 代理核心）。旧版通过 Burn、Inno 或 NSIS 引导安装的用户请继续使用 MSI。

本版未进行代码签名，Windows 可能提示未知发布者。请使用 SHA256SUMS.txt 核对下载文件。

### Linux x86-64

解压 Chengliu-TUI-$version-linux-amd64.tar.gz 后运行 ./chengliu-tui doctor。使用 SHA256SUMS-linux.txt 校验。

### Android

较新的手机可选 arm64-v8a，架构不确定时可选 universal。使用 Chengliu-$version-android-SHA256SUMS.txt 校验。
"@
        $payload = @{ tag_name = $Tag; target_commitish = $commit; name = "澄流 $Tag"
                      body = $Body; draft = $true; prerelease = $false } | ConvertTo-Json
        $release = Invoke-RestMethod "$api/releases" -Headers $auth -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($payload)) -ContentType 'application/json' -TimeoutSec 45
    }
    $id = [long]$release.id
    if ($release.draft) {
        foreach ($name in ($expected.Keys | Sort-Object)) {
            $item = $expected[$name]
            $existing = $release.assets | Where-Object { $_.name -ceq $name }
            if ($existing) {
                if ($existing.digest -ne $item.Digest) { throw "Conflicting draft asset: $name" }
                continue
            }
            Write-Host "Uploading $name"
            $url = "https://uploads.github.com/repos/$repo/releases/$id/assets?name=$([uri]::EscapeDataString($name))"
            $asset = Invoke-RestMethod $url -Headers $auth -Method Post -InFile $item.Path -ContentType 'application/octet-stream' -TimeoutSec 600
            if ($asset.digest -ne $item.Digest) { throw "Upload digest mismatch: $name" }
        }
        $release = Invoke-RestMethod "$api/releases/$id" -Headers $auth -TimeoutSec 30
        Test-ReleaseAssets $release
        $release = Invoke-RestMethod "$api/releases/$id" -Headers $auth -Method Patch -Body '{"draft":false,"make_latest":"true"}' -ContentType 'application/json' -TimeoutSec 45
    }
    Test-ReleaseAssets $release
    Write-Host $release.html_url
}

# Check the same unauthenticated endpoint as the Windows client.
for ($attempt = 1; $attempt -le 16; $attempt++) {
    try {
        $latest = Invoke-RestMethod "$api/releases/latest" -Headers $headers -TimeoutSec 20
        if ($latest.draft) { throw "Release $Tag is a draft" }
        Test-ReleaseAssets $latest
        Write-Host "GitHub latest verified $Tag ($($expected.Count) assets, SHA-256)"
        return
    } catch {
        if ($attempt -eq 16) { throw }
        Start-Sleep -Seconds 5
    }
}
