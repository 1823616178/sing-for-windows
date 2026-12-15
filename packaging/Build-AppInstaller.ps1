[CmdletBinding(DefaultParameterSetName='Release')]
param(
    [Parameter(Mandatory, ParameterSetName='Release')][uri]$FeedRoot,
    [Parameter(Mandatory, ParameterSetName='Release')][ValidatePattern('^[A-Fa-f0-9]{40}$')][string]$CertificateThumbprint,
    [Parameter(Mandatory, ParameterSetName='Validate')][switch]$ValidateOnly
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$build = Join-Path $root 'apps/client/build/windows/x64/runner/Release'
$exe = Get-Item -LiteralPath (Join-Path $build 'chengliu.exe')
$version = $exe.VersionInfo.FileVersion.Replace('+','.')
if ($version -notmatch '^\d+\.\d+\.\d+\.\d+$') { throw 'Invalid application version.' }
foreach ($name in @('chengliu-helper.exe','chengliu_bridge.dll')) {
    $rust = Get-FileHash -LiteralPath (Join-Path $root "target/release/$name")
    $bundled = Get-FileHash -LiteralPath (Join-Path $build $name)
    if ($rust.Hash -ne $bundled.Hash) { throw "Rebuild Flutter release. Outdated $name" }
}
$kit = Get-ChildItem -Path "${env:ProgramFiles(x86)}/Windows Kits/10/bin/*/x64/makeappx.exe" |
    Sort-Object { [version]$_.Directory.Parent.Name } -Descending | Select-Object -First 1
if (!$kit) { throw 'Install Windows SDK with MakeAppx and SignTool.' }
if ($ValidateOnly) {
    $FeedRoot = [uri]'https://updates.example.invalid/windows/'
    $publisher = 'CN=Chengliu Validation Only'
} else {
    if (!$FeedRoot.IsAbsoluteUri -or $FeedRoot.Scheme -ne 'https' -or $FeedRoot.UserInfo -or $FeedRoot.Query -or $FeedRoot.Fragment) {
        throw 'Use an absolute HTTPS feed directory without credentials, query or fragment.'
    }
    $cert = Get-Item -LiteralPath "Cert:/CurrentUser/My/$CertificateThumbprint"
    if (!$cert.HasPrivateKey -or $cert.NotAfter -le (Get-Date)) { throw 'Valid signing certificate with private key required.' }
    $publisher = $cert.Subject
}
$identity = 'Chengliu.Desktop'
$xmlPublisher = [Security.SecurityElement]::Escape($publisher)
$feed = [Security.SecurityElement]::Escape($FeedRoot.AbsoluteUri.TrimEnd('/'))
$filename = "Chengliu-$version-x64.msix"
$folder = if ($ValidateOnly) { 'validation' } else { 'release' }
$out = Join-Path $root "target/distribution/$folder/$version/$([guid]::NewGuid().ToString('N'))"
$stage = Join-Path $out 'files'
New-Item -ItemType Directory -Path $stage -Force | Out-Null
Get-ChildItem -LiteralPath $build | Copy-Item -Destination $stage -Recurse
Copy-Item -LiteralPath (Join-Path $root 'apps/client/assets/chengliu.png') -Destination (Join-Path $stage 'Logo.png')
$manifest = @"
<?xml version="1.0" encoding="utf-8"?>
<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"
 xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10"
 xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities"
 IgnorableNamespaces="uap rescap">
 <Identity Name="$identity" Publisher="$xmlPublisher" Version="$version" ProcessorArchitecture="x64" />
 <Properties><DisplayName>Chengliu</DisplayName><PublisherDisplayName>Chengliu</PublisherDisplayName><Logo>Logo.png</Logo></Properties>
 <Dependencies><TargetDeviceFamily Name="Windows.Desktop" MinVersion="10.0.22000.0" MaxVersionTested="10.0.26100.0" /></Dependencies>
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
    & $sign sign /fd SHA256 /sha1 $CertificateThumbprint $package
    if ($LASTEXITCODE -ne 0) { throw 'Signing failed.' }
    & $sign verify /pa $package
    if ($LASTEXITCODE -ne 0) { throw 'Signature verification failed.' }
}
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
if ($ValidateOnly) { Write-Warning 'Unsigned validation build. Do not publish or install.' }
Write-Output $out
