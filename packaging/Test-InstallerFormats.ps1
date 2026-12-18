#requires -Version 7.0
# Compile isolated fixtures. Never install, sign, tag, publish, or use a client build.
[CmdletBinding()]
param([switch]$InstallTools)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/InstallerFormats.ps1"
$desktop = @(Get-ChengliuFormats Desktop)
if (($desktop -join ',') -cne 'MSI,Setup,Portable' -or
    (Get-ChengliuFormats ($desktop -join ',')) -join ',' -cne 'MSI,Setup,Portable') {
    throw 'Expected three Windows x64 editions.'
}
foreach ($script in 'Build-MsiInstaller.ps1','Release-Version.ps1') {
    $content = Get-Content -LiteralPath "$PSScriptRoot/$script" -Raw
    if ($content -match 'CertificateThumbprint|signingThumbprint|Sign-WindowsArtifacts|signtool|MSIX') {
        throw "Unexpected signing or MSIX dependency: $script"
    }
}
$tests = (New-Item -ItemType Directory -Force -Path "$PSScriptRoot/../target/installer tests").FullName
$dir = (New-Item -ItemType Directory -Path "$tests/$([guid]::NewGuid())").FullName
$stage = (New-Item -ItemType Directory -Path "$dir/stage").FullName
Push-Location $dir
try {
    $msi = 'Chengliu-1.0.0-x64.msi'
    Set-Content fixture.txt 'Compiler test only'
    @'
<Wix xmlns="http://wixtoolset.org/schemas/v4/wxs">
 <Package Name="Compiler fixture" Manufacturer="Test" Version="1.0.0" UpgradeCode="A146522E-F090-4E59-89BF-F55F0644C8F7">
  <MediaTemplate EmbedCab="yes"/>
  <StandardDirectory Id="ProgramFiles64Folder"><Directory Id="APP" Name="Fixture"/></StandardDirectory>
  <Feature Id="Test"><Component Directory="APP"><File Source="fixture.txt"/></Component></Feature>
 </Package>
</Wix>
'@ | Set-Content fixture.wxs
    '[assembly: System.Reflection.AssemblyFileVersion("1.0.0.7")] class Fixture { static void Main() {} }' |
        Set-Content fixture.cs
    & "$env:windir\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:winexe /platform:x64 "/out:$stage\chengliu.exe" fixture.cs
    if ($LASTEXITCODE) { throw 'Fixture compilation failed' }
    Copy-Item -LiteralPath "$stage/chengliu.exe" -Destination "$stage/chengliu-helper.exe"
    & "$PSScriptRoot/Set-HelperDigest.ps1" -BundleDirectory $stage
    [void][IO.Directory]::CreateDirectory("$stage/data/flutter_assets")
    [void][IO.Directory]::CreateDirectory("$stage/bundled")
    $coreManifest = Get-Content -LiteralPath "$PSScriptRoot/../crates/core_dist/core-manifest.json" -Raw | ConvertFrom-Json
    $coreZipRel = "bundled/$($coreManifest.amd64.zip_name)"
    foreach ($name in 'chengliu_bridge.dll','flutter_windows.dll','msvcp140.dll','vcruntime140.dll',
                      'vcruntime140_1.dll','data/app.so','data/icudtl.dat','data/flutter_assets/AssetManifest.bin',
                      $coreZipRel,'bundled/THIRD_PARTY_SING_BOX_LICENSE.txt') {
        Set-Content -LiteralPath "$stage/$name" -Value "Test fixture $name"
    }
    $options = @{Version = '1.0.0'; StageDirectory = $stage; Directory = $dir; InstallTools = $InstallTools}
    # No MSI exists yet. The standalone installer must compile without one.
    $packages = @(& "$PSScriptRoot/Build-SetupLaunchers.ps1" @options)
    if ($packages.Count -ne 2 -or $packages[0] -cne 'Chengliu-1.0.0-x64-Setup.exe' -or
        $packages[1] -cne 'Chengliu-1.0.0-x64-Portable.zip') { throw 'Unexpected standalone outputs' }
    if ((Get-AuthenticodeSignature -LiteralPath $packages[0]).Status -ne 'NotSigned') { throw 'Setup was signed' }
    [IO.Compression.ZipFile]::ExtractToDirectory("$dir/$($packages[1])", "$dir/extracted")
    $portable = "$dir/extracted/Chengliu"
    & "$PSScriptRoot/Set-HelperDigest.ps1" -BundleDirectory $portable -VerifyOnly
    if (!(Test-Path "$portable/chengliu.portable") -or (Test-Path "$stage/chengliu.portable") -or
        (Test-Path "$portable/chengliu.setup")) { throw 'Edition markers are not isolated' }
    [void][IO.Directory]::CreateDirectory("$stage/ChengliuData")
    $failed = $false
    try { & "$PSScriptRoot/Build-SetupLaunchers.ps1" @options | Out-Null }
    catch { $failed = $_.Exception.Message -match 'Unexpected payload: ChengliuData' }
    if (!$failed) { throw 'User data accepted in staging' }
    wix build fixture.wxs -arch x64 -o $msi
    if ($LASTEXITCODE) { throw 'Fixture MSI failed' }
    $names = @($msi) + $packages
    Write-ChengliuChecksums $dir $names
    $files = @(Get-ChengliuReleaseFiles $dir '1.0.0')
    if ($files.Count -ne 4) { throw 'Incomplete multi-format release' }
    $original = Get-Content SHA256SUMS.txt
    $original[0..1] | Set-Content SHA256SUMS.txt
    $failed = $false
    try { Get-ChengliuReleaseFiles $dir '1.0.0' | Out-Null } catch { $failed = $true }
    if (!$failed) { throw 'Missing portable ZIP accepted' }
    foreach ($bad in @(($original[0] + 'extra'), $original[0], ('0' * 64 + '  ../outside.msi'))) {
        @($original + $bad) | Set-Content SHA256SUMS.txt
        $failed = $false
        try { Get-ChengliuReleaseFiles $dir '1.0.0' | Out-Null } catch { $failed = $true }
        if (!$failed) { throw 'Unexpected or duplicate asset accepted' }
    }
    $original | Set-Content SHA256SUMS.txt
    Add-Content -LiteralPath $packages[1] -Value 'tampered'
    $failed = $false
    try { Get-ChengliuReleaseFiles $dir '1.0.0' | Out-Null } catch { $failed = $true }
    if (!$failed) { throw 'Modified release accepted' }
    Write-Host 'MSI, standalone Setup, portable ZIP and checksum validation passed with test fixtures.'
} finally {
    Pop-Location
    $fixture = Get-Item -LiteralPath $dir
    if ($fixture.Parent.FullName -eq $tests -and !$fixture.LinkType) {
        Remove-Item -LiteralPath $fixture.FullName -Recurse -Force
    }
}
