#requires -Version 7.0
# Compile isolated fixtures. Never install, sign, tag, publish, or use a client build.
[CmdletBinding()]
param([switch]$InstallTools)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/InstallerFormats.ps1"
$desktop = @(Get-ChengliuFormats Desktop)
if (($desktop -join ',') -cne 'MSI,Burn,Inno,NSIS' -or (Get-ChengliuFormats MSI) -cne 'MSI') {
    throw 'Expected four desktop formats by default and explicit MSI-only support.'
}
$selected = @(Get-ChengliuFormats All)
if ($selected.Count -ne 5 -or 'MSI' -notin (Get-ChengliuFormats 'Burn,NSIS')) {
    throw 'Invalid format selection'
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
    wix build fixture.wxs -arch x64 -o $msi
    if ($LASTEXITCODE) { throw 'Fixture MSI failed' }
    $exes = @(& "$PSScriptRoot/Build-SetupLaunchers.ps1" -Version 1.0.0 -Formats $desktop -Directory $dir -InstallTools:$InstallTools)
    if ($exes.Count -ne 3) { throw 'Expected three launcher outputs.' }
    foreach ($exe in $exes) {
        $file = Get-Item -LiteralPath $exe
        if ($file.Length -lt 65536 -or $file.VersionInfo.FileMajorPart -ne 1) { throw "Invalid PE $exe" }
    }
    '[assembly: System.Reflection.AssemblyFileVersion("1.0.0.7")] class Fixture { static void Main() {} }' |
        Set-Content fixture.cs
    & "$env:windir\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:winexe /platform:x64 "/out:$stage\chengliu.exe" fixture.cs
    if ($LASTEXITCODE) { throw 'Fixture compilation failed' }
    Copy-Item -LiteralPath "$stage/chengliu.exe" -Destination "$stage/chengliu-helper.exe"
    & "$PSScriptRoot/Set-HelperDigest.ps1" -BundleDirectory $stage
    & "$PSScriptRoot/Build-AppInstaller.ps1" -ValidateOnly -StageDirectory $stage -ProductVersion 1.0.0 -OutputDirectory $dir | Out-Null
    [xml]$xml = Get-Content Chengliu.appinstaller -Raw
    if ($xml.AppInstaller.MainPackage.Version -ne '1.0.0.7') { throw 'MSIX version mismatch' }
    $names = @($msi,'Chengliu-1.0.0-Setup.exe','Chengliu-1.0.0-Inno.exe','Chengliu-1.0.0-NSIS.exe',
        'Chengliu-1.0.0-x64.msix','Chengliu.appinstaller')
    Write-ChengliuChecksums $dir $names
    $files = @(Get-ChengliuReleaseFiles $dir '1.0.0')
    if ($files.Count -ne 7) { throw 'Incomplete multi-format release' }
    $original = Get-Content SHA256SUMS.txt
    foreach ($bad in @(($original[0] + 'extra'), $original[0], ('0' * 64 + '  ../outside.msi'))) {
        @($original + $bad) | Set-Content SHA256SUMS.txt
        $failed = $false
        try { Get-ChengliuReleaseFiles $dir '1.0.0' | Out-Null } catch { $failed = $true }
        if (!$failed) { throw 'Unexpected or duplicate asset accepted' }
    }
    $original | Set-Content SHA256SUMS.txt
    Add-Content Chengliu.appinstaller 'tampered'
    $failed = $false
    try { Get-ChengliuReleaseFiles $dir '1.0.0' | Out-Null } catch { $failed = $true }
    if (!$failed) { throw 'Modified release accepted' }
    Write-Host 'Five installer formats and checksum validation passed with test fixtures.'
} finally {
    Pop-Location
    $fixture = Get-Item -LiteralPath $dir
    if ($fixture.Parent.FullName -eq $tests -and !$fixture.LinkType) {
        Remove-Item -LiteralPath $fixture.FullName -Recurse -Force
    }
}
