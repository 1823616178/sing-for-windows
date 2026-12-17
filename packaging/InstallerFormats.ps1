#requires -Version 7.0
# A release always contains the same three Windows x64 distributions.
function Get-ChengliuFormats([string]$Formats) {
    $desktop = @('MSI','Setup','Portable')
    if ($Formats.Trim() -in 'Desktop','All') { return $desktop }
    if (($Formats.Split(',').Trim() | Sort-Object) -join ',' -ne 'MSI,Portable,Setup') {
        throw 'Expected MSI,Setup,Portable.'
    }
    return $desktop
}

function Get-ChengliuCompiler([switch]$InstallTools) {
    $dir = Join-Path $PSScriptRoot '../target/packaging-tools'
    $tool = 'ISCC.exe'
    $package = 'tools.innosetup'
    $version = '6.7.3'
    $digest = 'F780898E402FF80612CC8D9FCB8C6E02932BD1CB4C900FFDAA31F9341CFB49F4'
    $locations = @('Inno Setup 6','Inno Setup 7')
    $cmd = Get-Command $tool -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    foreach ($parent in @([Environment]::GetFolderPath('ProgramFilesX86'),$env:ProgramFiles,"$env:LOCALAPPDATA/Programs")) {
        foreach ($location in $locations) {
            $exe = Join-Path $parent "$location/$tool"
            if (Test-Path -LiteralPath $exe -PathType Leaf) { return $exe }
        }
    }
    $cache = Join-Path $dir "$package-$version"
    $exe = Join-Path $cache "tools/$tool"
    if (!(Test-Path -LiteralPath $exe)) {
        if (!$InstallTools) { throw "Missing $tool. Install Inno Setup or use -InstallTools." }
        [void][IO.Directory]::CreateDirectory($dir)
        $zip = Join-Path $dir "$package-$version.zip"
        if (!(Test-Path -LiteralPath $zip) -or (Get-FileHash -LiteralPath $zip).Hash -ne $digest) {
            Invoke-WebRequest "https://api.nuget.org/v3-flatcontainer/$package/$version/$package.$version.nupkg" -OutFile $zip -TimeoutSec 120
        }
        if ((Get-FileHash -LiteralPath $zip).Hash -ne $digest) { throw "Invalid $package digest" }
        Expand-Archive -LiteralPath $zip -DestinationPath $cache -Force
    }
    return (Get-Item -LiteralPath $exe).FullName
}

function Write-ChengliuChecksums([string]$Directory, [string[]]$Names) {
    $lines = foreach ($name in $Names) {
        $hash = (Get-FileHash -LiteralPath (Join-Path $Directory $name) -Algorithm SHA256).Hash.ToLowerInvariant()
        "$hash  $name"
    }
    $lines | Set-Content -LiteralPath (Join-Path $Directory 'SHA256SUMS.txt') -Encoding utf8NoBOM
}

function Get-ChengliuReleaseFiles([string]$Directory, [string]$Version) {
    $sums = Join-Path $Directory 'SHA256SUMS.txt'
    $allowed = @("Chengliu-$Version-x64.msi", "Chengliu-$Version-x64-Setup.exe",
                 "Chengliu-$Version-x64-Portable.zip")
    $seen = @()
    foreach ($line in Get-Content -LiteralPath $sums) {
        if ($line -notmatch '^([a-f0-9]{64})  (.+)$') { throw 'Malformed checksum list' }
        $name = $Matches[2]
        $hash = $Matches[1]
        if ($name -cnotin $allowed -or $name -in $seen) { throw "Unexpected or duplicate artifact $name" }
        $path = Join-Path $Directory $name
        if ((Get-FileHash -LiteralPath $path).Hash -ne $hash) { throw "SHA-256 mismatch for $name" }
        if ($name -match '\.(msi|exe)$' -and (Get-AuthenticodeSignature -LiteralPath $path).Status -ne 'NotSigned') {
            throw "Expected unsigned installer $name"
        }
        $seen += $name
    }
    if ($seen.Count -ne $allowed.Count) { throw "Expected all three Windows packages for $Version" }
    foreach ($name in $seen) { Join-Path $Directory $name }
    $sums
}
