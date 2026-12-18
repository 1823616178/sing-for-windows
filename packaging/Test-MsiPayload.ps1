#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$MsiPath,
    [string]$WixPath = 'wix.exe',
    [string]$ExpectedDirectory
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$msi = (Get-Item -LiteralPath $MsiPath).FullName
$root = Split-Path -Parent $PSScriptRoot
$target = (New-Item -ItemType Directory -Path (Join-Path $root 'target') -Force).FullName
$name = 'msi-check-' + [guid]::NewGuid().ToString('N')
$work = (New-Item -ItemType Directory -Path (Join-Path $target $name)).FullName
try {
    $extracted = Join-Path $work 'extracted'
    & $WixPath msi decompile $msi -x $extracted -o (Join-Path $work 'verify.wxs')
    if ($LASTEXITCODE -ne 0) { throw "无法解包核验 $msi" }

    # WiX extracts each binary under its File/@Id, not its installed name.
    $files = @{
        ChengliuExecutable = 'chengliu.exe'
        ChengliuHelperExe  = 'chengliu-helper.exe'
        ChengliuBridgeDll  = 'chengliu_bridge.dll'
    }
    foreach ($id in $files.Keys) {
        $source = Join-Path $extracted "File/$id"
        $filename = $files[$id]
        if ($ExpectedDirectory) {
            $expected = Get-FileHash -LiteralPath (Join-Path $ExpectedDirectory $filename) -Algorithm SHA256
            if ((Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash -ne $expected.Hash) {
                throw "MSI 中的 $filename 与打包目录不一致。"
            }
        }
        Copy-Item -LiteralPath $source -Destination (Join-Path $work $filename)
    }
    & (Join-Path $PSScriptRoot 'Set-HelperDigest.ps1') -BundleDirectory $work -VerifyOnly
    $decompiled = Get-Content -LiteralPath (Join-Path $work 'verify.wxs') -Raw
    & (Join-Path $PSScriptRoot 'Test-WindowsBaseline.ps1') -Source (Join-Path $work 'verify.wxs') -MsiPath $msi -RunnerPath (Join-Path $work 'chengliu.exe')
    [xml]$authoring = $decompiled
    foreach ($dll in 'vcruntime140.dll','vcruntime140_1.dll','msvcp140.dll') {
        $entry = $authoring.SelectSingleNode("//*[local-name()='File' and @Name='$dll']")
        if (!$entry) { throw "MSI 缺少运行库 $dll" }
        $actual = Get-FileHash -LiteralPath (Join-Path $extracted "File/$($entry.Id)") -Algorithm SHA256
        if ($ExpectedDirectory -and $actual.Hash -ne (Get-FileHash -LiteralPath (Join-Path $ExpectedDirectory $dll) -Algorithm SHA256).Hash) {
            throw "MSI 运行库摘要不匹配 $dll"
        }
    }
    $coreManifest = Get-Content -LiteralPath (Join-Path $root 'crates/core_dist/core-manifest.json') -Raw | ConvertFrom-Json
    $coreZipName = [string]$coreManifest.amd64.zip_name
    $coreZipSha = ([string]$coreManifest.amd64.zip_sha256).ToLowerInvariant()
    $coreEntry = $authoring.SelectSingleNode("//*[local-name()='File' and @Name='$coreZipName']")
    if (!$coreEntry) { throw "MSI 缺少内置代理核心压缩包 $coreZipName" }
    $actualCoreHash = (Get-FileHash -LiteralPath (Join-Path $extracted "File/$($coreEntry.Id)") -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualCoreHash -cne $coreZipSha) {
        throw "MSI 内置代理核心摘要与清单不一致：$coreZipName"
    }
    if ($ExpectedDirectory) {
        $expectedCore = Get-FileHash -LiteralPath (Join-Path $ExpectedDirectory "bundled/$coreZipName") -Algorithm SHA256
        if ($actualCoreHash -cne $expectedCore.Hash.ToLowerInvariant()) {
            throw "MSI 内置代理核心与打包目录不一致：$coreZipName"
        }
    }
    $licenseEntry = $authoring.SelectSingleNode("//*[local-name()='File' and @Name='THIRD_PARTY_SING_BOX_LICENSE.txt']")
    if (!$licenseEntry) { throw 'MSI 缺少 sing-box GPLv3 第三方声明文件 THIRD_PARTY_SING_BOX_LICENSE.txt' }
    foreach ($marker in @('ChengliuTunService', '--service', '--configure-service-acl')) {
        if ($decompiled -notlike "*$marker*") {
            throw "MSI 中缺少预期的按需 TUN 服务定义标记：$marker"
        }
    }
    Write-Host "MSI 内的客户端、助手、内置核心（v$($coreManifest.version)）与按需 TUN 服务校验通过。 $msi" -ForegroundColor Green
} finally {
    $resolved = (Resolve-Path -LiteralPath $work).Path
    if ($resolved -eq (Join-Path $target $name) -and !(Get-Item -LiteralPath $resolved).LinkType) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
