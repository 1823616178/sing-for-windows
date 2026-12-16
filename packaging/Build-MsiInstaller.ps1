[CmdletBinding()]
param(
    [string]$Version = '',
    [string]$OutputDir = '',
    [switch]$SkipBuild,
    [switch]$InstallWix,
    [ValidatePattern('^$|^[A-Fa-f0-9]{40}$')]
    [string]$CertificateThumbprint = '',
    [string]$Culture = 'zh-CN',
    [ValidateSet('CurrentUser', 'LocalMachine')]
    [string]$CertificateStore = 'CurrentUser'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Add-PathIfExists([string]$Dir) {
    if ($Dir -and (Test-Path -LiteralPath $Dir)) {
        $parts = $env:PATH -split ';'
        if ($parts -notcontains $Dir) {
            $env:PATH = "$Dir;$env:PATH"
        }
    }
}

Add-PathIfExists (Join-Path $env:USERPROFILE '.cargo\bin')
Add-PathIfExists (Join-Path $env:USERPROFILE '.dotnet\tools')

$root = Split-Path -Parent $PSScriptRoot
if (!$PSBoundParameters.ContainsKey('CertificateThumbprint') -and (Test-Path -LiteralPath (Join-Path $root '.git'))) {
    $configured = git -C $root config --local --get chengliu.signingThumbprint
    if ($LASTEXITCODE -eq 0) {
        if ($configured -notmatch '^[0-9a-fA-F]{40}$') { throw 'Invalid local signing thumbprint.' }
        $CertificateThumbprint = $configured
    } elseif ($LASTEXITCODE -ne 1) {
        throw 'Failed to read local signing configuration.'
    }
}
$clientDir = Join-Path $root 'apps/client'
$releaseDir = Join-Path $clientDir 'build/windows/x64/runner/Release'
$installerDir = Join-Path $clientDir 'windows/installer'
$wxsPath = Join-Path $installerDir 'Chengliu.wxs'

if (-not (Test-Path -LiteralPath $wxsPath)) {
    throw "Missing WiX authoring file: $wxsPath"
}

if ([string]::IsNullOrWhiteSpace($Version)) {
    $cargoToml = Get-Content -LiteralPath (Join-Path $root 'Cargo.toml') -Raw
    if ($cargoToml -match '(?ms)\[workspace\.package\].*?version\s*=\s*"([^"]+)"') {
        $Version = $Matches[1]
    } else {
        throw 'Unable to determine version from Cargo.toml. Pass -Version explicitly.'
    }
}

$displayVersion = $Version.Trim().TrimStart('v', 'V')
$msiVersion = ($displayVersion -split '[+-]')[0]
if ($msiVersion -notmatch '^\d+\.\d+\.\d+(\.\d+)?$') {
    throw "Invalid MSI ProductVersion '$msiVersion' derived from '$Version'."
}

if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $OutputDir = Join-Path $root 'dist'
}

Write-Host "==> Packaging Chengliu MSI v$displayVersion (MSI ProductVersion: $msiVersion)" -ForegroundColor Cyan

if (-not $SkipBuild) {
    Write-Host '==> Building Rust release binaries (chengliu-windows-helper, chengliu-bridge)...'
    Push-Location $root
    try {
        & cargo build --release --locked -p chengliu-windows-helper -p chengliu-bridge
        if ($LASTEXITCODE -ne 0) { throw 'Rust release build failed.' }
    } finally {
        Pop-Location
    }

    Write-Host '==> Building Flutter Windows release bundle...'
    Push-Location $clientDir
    try {
        & flutter pub get --enforce-lockfile
        if ($LASTEXITCODE -ne 0) { throw 'flutter pub get failed.' }
        & flutter build windows --release --no-pub "--build-name=$msiVersion"
        if ($LASTEXITCODE -ne 0) { throw 'Flutter Windows release build failed.' }
    } finally {
        Pop-Location
    }
}

foreach ($required in @('chengliu.exe', 'chengliu_bridge.dll', 'chengliu-helper.exe')) {
    $p = Join-Path $releaseDir $required
    if (-not (Test-Path -LiteralPath $p)) {
        throw "Missing release binary: $p. Run without -SkipBuild first."
    }
}

foreach ($native in @('chengliu-helper.exe', 'chengliu_bridge.dll')) {
    $builtPath = Join-Path $root "target/release/$native"
    $bundledPath = Join-Path $releaseDir $native
    if (Test-Path -LiteralPath $builtPath) {
        $builtHash = (Get-FileHash -LiteralPath $builtPath -Algorithm SHA256).Hash
        $bundledHash = (Get-FileHash -LiteralPath $bundledPath -Algorithm SHA256).Hash
        if ($builtHash -ne $bundledHash) {
            throw "Bundle hash mismatch for $native (target/release vs Flutter Release). Rebuild without -SkipBuild."
        }
    }
}

# Stage clean payload directory for WiX harvesting.
$stageDir = Join-Path $root "target/msi-stage/$displayVersion"
if (Test-Path -LiteralPath $stageDir) {
    Remove-Item -LiteralPath $stageDir -Recurse -Force
}
New-Item -ItemType Directory -Path $stageDir -Force | Out-Null

Get-ChildItem -LiteralPath $releaseDir | Where-Object {
    $_.Extension -notin @('.pdb', '.exp', '.lib')
} | Copy-Item -Destination $stageDir -Recurse -Force

$iconInStage = Join-Path $stageDir 'chengliu.ico'
if (-not (Test-Path -LiteralPath $iconInStage)) {
    Copy-Item -LiteralPath (Join-Path $clientDir 'windows/runner/resources/chengliu.ico') -Destination $iconInStage -Force
}

$signScript = Join-Path $PSScriptRoot 'Sign-WindowsArtifacts.ps1'
if ($CertificateThumbprint) {
    $signParams = @{ CertificateThumbprint = $CertificateThumbprint; CertificateStore = $CertificateStore }
    $nativeFiles = @('chengliu-helper.exe', 'chengliu_bridge.dll') |
        ForEach-Object { Join-Path $stageDir $_ }
    & $signScript -Path $nativeFiles @signParams
}
& (Join-Path $PSScriptRoot 'Set-HelperDigest.ps1') -BundleDirectory $stageDir
if ($CertificateThumbprint) {
    & $signScript -Path (Join-Path $stageDir 'chengliu.exe') @signParams
}

# Locate or install WiX Toolset (v5+ required for <Files Include=...>).
$wixCmd = Get-Command wix -ErrorAction SilentlyContinue
if (-not $wixCmd) {
    if (-not $InstallWix) {
        throw 'WiX Toolset CLI (wix) not found. Install via `dotnet tool install --global wix --version 5.*` or pass -InstallWix.'
    }
    Write-Host '==> Installing WiX Toolset v5 global dotnet tool...'
    & dotnet tool install --global wix --version 5.0.2
    if ($LASTEXITCODE -ne 0) {
        & dotnet tool update --global wix --version 5.0.2
        if ($LASTEXITCODE -ne 0) { throw 'Failed to install WiX Toolset.' }
    }
    Add-PathIfExists (Join-Path $env:USERPROFILE '.dotnet\tools')
    $wixCmd = Get-Command wix -ErrorAction Stop
}

$wixRawVer = (& $wixCmd.Source --version | Select-Object -First 1).Trim()
$wixSemVer = ($wixRawVer -split '\+')[0]
Write-Host "==> Using WiX Toolset $wixRawVer"

$extList = (& $wixCmd.Source extension list -g 2>$null | Out-String)
if ($extList -notmatch 'WixToolset\.UI\.wixext') {
    Write-Host "==> Installing WixToolset.UI.wixext/$wixSemVer..."
    & $wixCmd.Source extension add -g "WixToolset.UI.wixext/$wixSemVer"
    if ($LASTEXITCODE -ne 0) {
        & $wixCmd.Source extension add -g WixToolset.UI.wixext
        if ($LASTEXITCODE -ne 0) { throw 'Failed to install WixToolset.UI.wixext.' }
    }
}

New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
$msiName = "Chengliu-$displayVersion-x64.msi"
$msiPath = Join-Path $OutputDir $msiName
if (Test-Path -LiteralPath $msiPath) {
    Remove-Item -LiteralPath $msiPath -Force
}

Write-Host "==> Building $msiName..."
$wixArgs = @(
    'build', $wxsPath,
    '-arch', 'x64',
    '-ext', 'WixToolset.UI.wixext',
    '-d', "ProductVersion=$msiVersion",
    '-b', "payload=$stageDir",
    '-b', "installer=$installerDir",
    '-o', $msiPath
)
if (-not [string]::IsNullOrWhiteSpace($Culture)) {
    $wixArgs += @('-culture', $Culture)
}
& $wixCmd.Source @wixArgs
if ($LASTEXITCODE -ne 0) {
    throw "wix build failed with exit code $LASTEXITCODE"
}

if ($CertificateThumbprint) {
    Write-Host "==> Signing $msiName..."
    & $signScript -Path $msiPath -CertificateThumbprint $CertificateThumbprint -CertificateStore $CertificateStore
}

# Validate generated MSI file magic header (OLE Compound File: D0 CF 11 E0 A1 B1 1A E1).
$msiItem = Get-Item -LiteralPath $msiPath
if ($msiItem.Length -lt 102400) {
    throw "Generated MSI is unexpectedly small ($($msiItem.Length) bytes)."
}
$magic = [byte[]]::new(8)
$fs = [IO.File]::OpenRead($msiPath)
try {
    $read = $fs.Read($magic, 0, 8)
} finally {
    $fs.Dispose()
}
$expectedMagic = [byte[]](0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1)
if ($read -ne 8 -or ([BitConverter]::ToString($magic) -ne [BitConverter]::ToString($expectedMagic))) {
    throw 'Generated MSI failed OLE header verification.'
}

& (Join-Path $PSScriptRoot 'Test-MsiPayload.ps1') -MsiPath $msiPath -WixPath $wixCmd.Source -ExpectedDirectory $stageDir

$sha256 = (Get-FileHash -LiteralPath $msiPath -Algorithm SHA256).Hash.ToLowerInvariant()
$sumsPath = Join-Path $OutputDir 'SHA256SUMS.txt'
$utf8NoBom = [Text.UTF8Encoding]::new($false)
[IO.File]::WriteAllText($sumsPath, "$sha256  $msiName`n", $utf8NoBom)

$sizeMb = [Math]::Round($msiItem.Length / 1MB, 2)
Write-Host "==> MSI built successfully!" -ForegroundColor Green
Write-Host "    File   : $msiPath ($sizeMb MB)"
Write-Host "    SHA256 : $sha256"
Write-Host "    Sums   : $sumsPath"
