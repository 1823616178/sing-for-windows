[CmdletBinding(DefaultParameterSetName='Release')]
param(
    [Parameter(ParameterSetName='Release')][uri]$FeedRoot,
    [ValidateSet('CurrentUser','LocalMachine')][string]$CertificateStore='CurrentUser',
    [string]$StageDirectory,
    [string]$ProductVersion,
    [string]$OutputDirectory,
    [Parameter(Mandatory, ParameterSetName='Release')][ValidatePattern('^[A-Fa-f0-9]{40}$')][string]$CertificateThumbprint,
    [Parameter(Mandatory, ParameterSetName='Validate')][switch]$ValidateOnly
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$build = Join-Path $root 'apps/client/build/windows/x64/runner/Release'
if ($StageDirectory) { $build = (Get-Item -LiteralPath $StageDirectory).FullName }
$exe = Get-Item -LiteralPath (Join-Path $build 'chengliu.exe')
$info = $exe.VersionInfo
$displayVersion = "$($info.FileMajorPart).$($info.FileMinorPart).$($info.FileBuildPart)"
if ($ProductVersion -and $displayVersion -ne $ProductVersion) { throw 'MSIX and runner versions differ.' }
$version = "$displayVersion.$($info.FilePrivatePart)"
& (Join-Path $PSScriptRoot 'Set-HelperDigest.ps1') -BundleDirectory $build -VerifyOnly
if (!$StageDirectory) {
    foreach ($name in @('chengliu-helper.exe','chengliu_bridge.dll')) {
        $rust = Get-FileHash -LiteralPath (Join-Path $root "target/release/$name")
        $bundled = Get-FileHash -LiteralPath (Join-Path $build $name)
        if ($rust.Hash -ne $bundled.Hash) { throw "Rebuild Flutter release. Outdated $name" }
    }
}
$kit = Get-ChildItem -Path "${env:ProgramFiles(x86)}/Windows Kits/10/bin/*/x64/makeappx.exe" |
    Sort-Object { [version]$_.Directory.Parent.Name } -Descending | Select-Object -First 1
if (!$kit) { throw 'Install Windows SDK with MakeAppx and SignTool.' }
if ($ValidateOnly) {
    $FeedRoot = [uri]'https://updates.example.invalid/windows/'
    $publisher = 'CN=Chengliu Validation Only'
} else {
    . "$PSScriptRoot/InstallerFormats.ps1"
    Test-ChengliuMsixSigning $CertificateThumbprint $CertificateStore $FeedRoot
    $cert = Get-Item -LiteralPath "Cert:/$CertificateStore/My/$CertificateThumbprint"
    if (!$cert.HasPrivateKey -or $cert.NotBefore -gt (Get-Date) -or $cert.NotAfter -le (Get-Date)) { throw 'Valid signing certificate with private key required.' }
    $publisher = $cert.Subject
}
$identity = 'Chengliu.Desktop'
$xmlPublisher = [Security.SecurityElement]::Escape($publisher)
if ($FeedRoot) { $feed = [Security.SecurityElement]::Escape($FeedRoot.AbsoluteUri.TrimEnd('/')) }
$filename = "Chengliu-$displayVersion-x64.msix"
$folder = if ($ValidateOnly) { 'validation' } else { 'release' }
$out = if ($ValidateOnly -and $OutputDirectory) {
    Join-Path $OutputDirectory "validation/$([guid]::NewGuid().ToString('N'))"
} else {
    Join-Path $root "target/distribution/$folder/$version/$([guid]::NewGuid().ToString('N'))"
}
$stage = Join-Path $out 'files'
New-Item -ItemType Directory -Path $stage -Force | Out-Null
Get-ChildItem -LiteralPath $build | Where-Object { $_.Extension -notin '.exp','.lib','.pdb' } | Copy-Item -Destination $stage -Recurse
if (!$StageDirectory) { & (Join-Path $PSScriptRoot 'Copy-VcRuntime.ps1') -Destination $stage }
Copy-Item -LiteralPath (Join-Path $root 'apps/client/assets/chengliu.png') -Destination (Join-Path $stage 'Logo.png')
$manifest = @"
<?xml version="1.0" encoding="utf-8"?>
<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"
 xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10"
 xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities"
 IgnorableNamespaces="uap rescap">
 <Identity Name="$identity" Publisher="$xmlPublisher" Version="$version" ProcessorArchitecture="x64" />
 <Properties><DisplayName>Chengliu</DisplayName><PublisherDisplayName>Chengliu</PublisherDisplayName><Logo>Logo.png</Logo></Properties>
 <Dependencies><TargetDeviceFamily Name="Windows.Desktop" MinVersion="10.0.17763.0" MaxVersionTested="10.0.19045.0" /></Dependencies>
 <Resources><Resource Language="zh-CN" /></Resources>
 <Applications>
  <Application Id="Chengliu" Executable="chengliu.exe" EntryPoint="Windows.FullTrustApplication">
   <uap:VisualElements DisplayName="Chengliu" Description="Chengliu for Windows"
     BackgroundColor="#10140F" Square150x150Logo="Logo.png" Square44x44Logo="Logo.png" />
  </Application>
 </Applications>
 <Capabilities><rescap:Capability Name="runFullTrust" /><rescap:Capability Name="allowElevation" /></Capabilities>
</Package>
"@
$utf8 = [Text.UTF8Encoding]::new($false)
[IO.File]::WriteAllText((Join-Path $stage 'AppxManifest.xml'),$manifest,$utf8)
$package = Join-Path $out $filename
& $kit.FullName pack /d $stage /p $package /h SHA256
if ($LASTEXITCODE -ne 0) { throw 'MSIX build failed.' }
if (!$ValidateOnly) {
    $sign = Join-Path $kit.DirectoryName 'signtool.exe'
    $signArgs = @('sign','/fd','SHA256','/sha1',$CertificateThumbprint)
    if ($CertificateStore -eq 'LocalMachine') { $signArgs += '/sm' }
    & $sign @signArgs $package
    if ($LASTEXITCODE -ne 0) { throw 'Signing failed.' }
    & $sign verify /pa $package
    if ($LASTEXITCODE -ne 0) { throw 'Signature verification failed.' }
}
if ($FeedRoot) {
$installer = @"
<?xml version="1.0" encoding="utf-8"?>
<AppInstaller xmlns="http://schemas.microsoft.com/appx/appinstaller/2018"
 Version="$version" Uri="$feed/Chengliu.appinstaller">
 <MainPackage Name="$identity" Publisher="$xmlPublisher" Version="$version"
   ProcessorArchitecture="x64" Uri="$feed/$filename" />
 <UpdateSettings>
  <OnLaunch HoursBetweenUpdateChecks="12" />
  <AutomaticBackgroundTask />
 </UpdateSettings>
</AppInstaller>
"@
$parsed = [xml]$installer
$embedded = [xml]$manifest
foreach($key in 'Name','Publisher','Version','ProcessorArchitecture') {
    if ($parsed.AppInstaller.MainPackage.GetAttribute($key) -cne $embedded.Package.Identity.GetAttribute($key)) {
        throw "Manifest identity mismatch for $key"
    }
}
[IO.File]::WriteAllText((Join-Path $out 'Chengliu.appinstaller'),$installer,$utf8)
}
if ($OutputDirectory) {
    Copy-Item -LiteralPath $package -Destination $OutputDirectory -Force
    if ($FeedRoot) { Copy-Item -LiteralPath "$out/Chengliu.appinstaller" -Destination $OutputDirectory -Force }
}
if ($ValidateOnly) { Write-Warning 'Unsigned validation build. Do not publish or install.' }
Write-Output $out
