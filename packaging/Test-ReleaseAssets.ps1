#requires -Version 7.0
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/ReleaseAssets.ps1"

$dir = [IO.Directory]::CreateTempSubdirectory('chengliu-manifests-').FullName
$linux = 'Chengliu-TUI-1.2.3-linux-amd64.tar.gz'
$android = 'Chengliu-1.2.3-android'
$manifest = Join-Path $dir "$android-SHA256SUMS.txt"

function Write-Fixture([string]$Name, [byte[]]$Header) {
    $path = Join-Path $dir $Name
    [IO.File]::WriteAllBytes($path, $Header)
    "$( (Get-FileHash $path -Algorithm SHA256).Hash.ToLowerInvariant() )  $Name"
}

function Assert-Rejected([string[]]$Lines, [string]$Reason) {
    $Lines | Set-Content -LiteralPath $manifest
    try {
        Get-ChengliuPlatformFiles $dir '1.2.3' | Out-Null
    } catch {
        if ($_.Exception.Message -notlike "$Reason*") { throw }
        return
    }
    throw "Expected rejection for $Reason"
}

try {
    Write-Fixture $linux @(31,139,8,0) | Set-Content (Join-Path $dir 'SHA256SUMS-linux.txt')
    $entries = foreach ($suffix in '-arm64-v8a.apk','-armeabi-v7a.apk','-x86_64.apk','-universal.apk','.aab') {
        Write-Fixture "$android$suffix" @(80,75,3,4)
    }
    $entries | Set-Content -LiteralPath $manifest
    if (@(Get-ChengliuPlatformFiles $dir '1.2.3').Count -ne 8) { throw 'Incomplete release list' }
    Assert-Rejected $entries[1..4] 'Missing entries'
    Assert-Rejected ($entries + $entries[0]) 'Unexpected or duplicate'
    Assert-Rejected ($entries -replace '  Chengliu','  ../Chengliu') 'Unexpected or duplicate'
    Assert-Rejected ($entries -replace '^[a-f0-9]{64}',('0' * 64)) 'SHA-256 mismatch'
    $entries[4] = Write-Fixture "$android.aab" @(0,0,0,0)
    Assert-Rejected $entries 'Invalid ZIP header'
    Write-Fixture $linux @(0,0,0,0) | Set-Content (Join-Path $dir 'SHA256SUMS-linux.txt')
    Assert-Rejected $entries 'Invalid gzip header'
    Write-Host 'Release manifest checks passed.'
} finally {
    if ((Split-Path $dir -Leaf) -like 'chengliu-manifests-*' -and
        (Split-Path $dir -Parent) -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())) {
        Remove-Item -LiteralPath $dir -Recurse -Force
    }
}
