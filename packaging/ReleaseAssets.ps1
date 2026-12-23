#requires -Version 7.0
# Each platform owns a separate manifest so existing updaters keep their format.
function Get-CheckedPackageFiles {
    param(
        [string]$Directory,
        [string]$Manifest,
        [string[]]$Names
    )
    $sums = Join-Path $Directory $Manifest
    $seen = @()
    foreach ($line in Get-Content -LiteralPath $sums -ErrorAction Stop) {
        if ($line -notmatch '^([a-f0-9]{64})  (.+)$') { throw "Invalid $Manifest entry" }
        $name = $Matches[2]
        $hash = $Matches[1]
        if ($name -cnotin $Names -or $name -in $seen) { throw "Unexpected or duplicate package $name" }
        $file = Join-Path $Directory $name
        if ((Get-FileHash -LiteralPath $file -Algorithm SHA256 -ErrorAction Stop).Hash -ne $hash) {
            throw "SHA-256 mismatch for $name"
        }
        $magic = [Convert]::ToHexString([byte[]](Get-Content -LiteralPath $file -AsByteStream -TotalCount 4))
        if ($name.EndsWith('.tar.gz')) {
            if (!$magic.StartsWith('1F8B08')) { throw "Invalid gzip header for $name" }
        } elseif ($magic -cne '504B0304') {
            throw "Invalid ZIP header for $name"
        }
        $seen += $name
        $file
    }
    if ($seen.Count -ne $Names.Count) { throw "Missing entries in $Manifest" }
    $sums
}

function Get-ChengliuPlatformFiles([string]$Directory, [string]$Version) {
    Get-CheckedPackageFiles -Directory $Directory -Manifest 'SHA256SUMS-linux.txt' -Names @(
        "Chengliu-TUI-$Version-linux-amd64.tar.gz"
    )
    $android = "Chengliu-$Version-android"
    Get-CheckedPackageFiles -Directory $Directory -Manifest "$android-SHA256SUMS.txt" -Names @(
        "$android-arm64-v8a.apk", "$android-armeabi-v7a.apk", "$android-x86_64.apk",
        "$android-universal.apk", "$android.aab"
    )
}
