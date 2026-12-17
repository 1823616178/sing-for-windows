[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^v\d+\.\d+\.\d+$')][string]$Tag,
    [string]$OutputDir = (Join-Path $PSScriptRoot '../dist'),
    [ValidateRange(1, 10)][int]$Attempts = 5
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$repo = if ($env:CNB_REPO_SLUG) { $env:CNB_REPO_SLUG.Trim('/') } else { 'kakusun/sing-box-windows' }
$url = "https://cnb.cool/$repo/-/releases/latest"
. "$PSScriptRoot/InstallerFormats.ps1"
$expected = @{}
foreach ($file in Get-ChengliuReleaseFiles -Directory $OutputDir -Version $Tag.Substring(1)) {
    $expected[[IO.Path]::GetFileName($file)] = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
}

# Read the public endpoint used by the client, without publisher credentials.
for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
    try {
        $latest = Invoke-RestMethod -Uri $url -Headers @{ Accept = 'application/json' } -TimeoutSec 15
        if ($latest.tag_name -cne $Tag -or $latest.draft -or $latest.prerelease) {
            throw "预期正式版 $Tag，当前 latest 为 $($latest.tag_name)。"
        }
        foreach ($filename in $expected.Keys) {
            $asset = @($latest.assets | Where-Object { $_.name -ceq $filename })
            if ($asset.Count -ne 1 -or $asset[0].hash_algo -ne 'sha256' -or
                $asset[0].hash_value -ne $expected[$filename]) {
                throw "CNB 附件 $filename 缺失或 SHA-256 与本地不一致。"
            }
        }
        Write-Host "CNB latest 已核验 $Tag，全部安装文件和校验清单的 SHA-256 均与本地一致。" -ForegroundColor Green
        return
    } catch {
        if ($attempt -eq $Attempts) {
            throw "CNB latest 核验失败，发布可能已完成。请检查 $url 并单独重试核验。$($_.Exception.Message)"
        }
        Start-Sleep -Seconds 3
    }
}
