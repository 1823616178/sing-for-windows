#requires -Version 7.0
# Shared release selection. Always emit the MSI used by existing clients.
function Get-ChengliuFormats([string]$Formats) {
    $desktop = @('MSI','Burn','Inno','NSIS')
    $options = $desktop + 'MSIX'
    $selected = @('MSI')
    if ($Formats.Trim() -eq 'Desktop') { return $desktop }
    if ($Formats.Trim() -eq 'All') { return $options }
    foreach ($name in $Formats.Split(',').Trim()) {
        if ($name -notin $options) { throw "Unknown installer format '$name'" }
        if ($name -notin $selected) { $selected += $name }
    }
    return $selected
}

function Get-ChengliuCompiler([string]$Name, [switch]$InstallTools) {
    $dir = Join-Path $PSScriptRoot '../target/packaging-tools'
    if ($Name -eq 'Inno') {
        $tool = 'ISCC.exe'
        $package = 'tools.innosetup'
        $version = '6.7.3'
        $digest = 'F780898E402FF80612CC8D9FCB8C6E02932BD1CB4C900FFDAA31F9341CFB49F4'
        $locations = @('Inno Setup 6','Inno Setup 7')
    } else {
        $tool = 'makensis.exe'
        $package = 'nsis-tool'
        $version = '3.13.0'
        $digest = '11B9880836E6D25389A63D2D3F547FD8638C094E5BED4B7AE436E252F8511E3C'
        $locations = @('NSIS')
    }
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
        if (!$InstallTools) { throw "Missing $tool. Install $Name or use -InstallTools." }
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
    $allowed = @("Chengliu-$Version-x64.msi","Chengliu-$Version-Setup.exe",
        "Chengliu-$Version-Inno.exe","Chengliu-$Version-NSIS.exe","Chengliu-$Version-x64.msix",
        'Chengliu.appinstaller')
    $seen = @()
    foreach ($line in Get-Content -LiteralPath $sums) {
        if ($line -notmatch '^([a-f0-9]{64})  (.+)$') { throw 'Malformed checksum list' }
        $name = $Matches[2]
        $hash = $Matches[1]
        if ($name -cnotin $allowed -or $name -in $seen) { throw "Unexpected or duplicate artifact $name" }
        $path = Join-Path $Directory $name
        if ((Get-FileHash -LiteralPath $path).Hash -ne $hash) { throw "SHA-256 mismatch for $name" }
        $seen += $name
    }
    if ($allowed[0] -notin $seen) { throw 'Mandatory MSI missing from checksums' }
    if ('Chengliu.appinstaller' -in $seen -and $allowed[4] -notin $seen) { throw 'App Installer requires the MSIX package' }
    foreach ($name in $seen) { Join-Path $Directory $name }
    $sums
}

function Test-ChengliuMsixSigning([string]$Thumbprint, [string]$Store, [uri]$FeedRoot) {
    if ($FeedRoot -and (!$FeedRoot.IsAbsoluteUri -or $FeedRoot.Scheme -ne 'https' -or
        $FeedRoot.UserInfo -or $FeedRoot.Query -or $FeedRoot.Fragment)) {
        throw 'MSIX updates require an absolute HTTPS feed directory without credentials, query or fragment.'
    }
    if (!$Thumbprint) {
        $Thumbprint = git -C "$PSScriptRoot/.." config --local --get chengliu.signingThumbprint
    }
    if (!$Thumbprint -or $Thumbprint -notmatch '^[a-f0-9]{40}$') {
        throw 'A code signing certificate is required for MSIX.'
    }
    $cert = Get-Item -LiteralPath "Cert:/$Store/My/$Thumbprint" -ErrorAction Stop
    if (!$cert.HasPrivateKey -or '1.3.6.1.5.5.7.3.3' -notin $cert.EnhancedKeyUsageList.ObjectId -or !$cert.Verify()) {
        throw 'MSIX requires a trusted, valid code signing certificate with its private key. Check the certificate chain before releasing.'
    }
}
