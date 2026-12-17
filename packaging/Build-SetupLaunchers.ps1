#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version,
    [Parameter(Mandatory)][string]$Directory,
    [Parameter(Mandatory)][string[]]$Formats,
    [switch]$InstallTools,
    [string]$CertificateThumbprint,
    [ValidateSet('CurrentUser','LocalMachine')][string]$CertificateStore = 'CurrentUser'
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/InstallerFormats.ps1"
$Directory = (Get-Item -LiteralPath $Directory).FullName
$msi = (Get-Item -LiteralPath "$Directory/Chengliu-$Version-x64.msi").FullName
$source = (Get-Item -LiteralPath "$PSScriptRoot/../apps/client/windows/installer").FullName
$icon = (Get-Item -LiteralPath "$source/../runner/resources/chengliu.ico").FullName
$sign = @{ CertificateThumbprint = $CertificateThumbprint; CertificateStore = $CertificateStore }
$signScript = Join-Path $PSScriptRoot 'Sign-WindowsArtifacts.ps1'
function Invoke-SetupCompiler([string]$File, [string[]]$Arguments) {
    & $File @Arguments | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "Compiler $File failed ($LASTEXITCODE)" }
}

if ('Burn' -in $Formats) {
    $workRoot = (New-Item -ItemType Directory -Force -Path "$PSScriptRoot/../target/setup-tests").FullName
    $work = New-Item -ItemType Directory -Path "$workRoot/$([guid]::NewGuid())"
    $wix = (Get-Command wix -ErrorAction Stop).Source
    $semver = ((& $wix --version) -split '\+')[0].Trim()
    $tools = New-Item -ItemType Directory -Force -Path "$PSScriptRoot/../target/packaging-tools"
    Push-Location $tools.FullName
    try {
        if ((& $wix extension list | Out-String) -notmatch 'WixToolset\.BootstrapperApplications\.wixext' -and
            (& $wix extension list -g | Out-String) -notmatch 'WixToolset\.BootstrapperApplications\.wixext') {
            if (!$InstallTools) { throw "Install WixToolset.BootstrapperApplications.wixext/$semver or use -InstallTools" }
            Invoke-SetupCompiler $wix @('extension','add',"WixToolset.BootstrapperApplications.wixext/$semver")
        }
        $setup = "$Directory/Chengliu-$Version-Setup.exe"
        $unsigned = "$work/bundle.exe"
        Invoke-SetupCompiler $wix @('build',"$source/Chengliu.Bundle.wxs",'-arch','x64',
            '-ext','WixToolset.BootstrapperApplications.wixext','-d',"Version=$Version",'-d',"Msi=$msi",'-d',"Icon=$icon",
            '-intermediatefolder',"$work/obj",'-o',$unsigned)
        if ($CertificateThumbprint) {
            $engine = "$work/engine.exe"
            Invoke-SetupCompiler $wix @('burn','detach',$unsigned,'-engine',$engine)
            & $signScript -Path $engine @sign | Out-Host
            Invoke-SetupCompiler $wix @('burn','reattach',$unsigned,'-engine',$engine,'-o',$setup)
        } else {
            Copy-Item -LiteralPath $unsigned -Destination $setup -Force
        }
    } finally { Pop-Location }
    $extracted = Join-Path $work 'extracted'
    Invoke-SetupCompiler $wix @('burn','extract',$setup,'-o',$extracted)
    $payloads = @(Get-ChildItem -LiteralPath $extracted -File -Recurse)
    if ($payloads.Count -ne 1 -or (Get-FileHash -LiteralPath $payloads[0].FullName).Hash -ne (Get-FileHash -LiteralPath $msi).Hash) {
        throw 'Burn payload differs from the verified MSI.'
    }
    if ($work.Parent.FullName -eq $workRoot -and !$work.LinkType) {
        Remove-Item -LiteralPath $work.FullName -Recurse -Force
    }
    $setup
}
if ('Inno' -in $Formats) {
    $compiler = Get-ChengliuCompiler Inno -InstallTools:$InstallTools
    $name = "Chengliu-$Version-Inno"
    Invoke-SetupCompiler $compiler @('/Q',"/DProductVersion=$Version","/DProductIcon=$icon",
        "/DTargetDir=$Directory","/DTargetName=$name","/DPayload=$msi","$source/Chengliu.iss")
    "$Directory/$name.exe"
}
if ('NSIS' -in $Formats) {
    $compiler = Get-ChengliuCompiler NSIS -InstallTools:$InstallTools
    $target = "$Directory/Chengliu-$Version-NSIS.exe"
    Invoke-SetupCompiler $compiler @('/V2','/INPUTCHARSET','UTF8',"/DProductVersion=$Version",
        "/DProductIcon=$icon","/DTargetFile=$target","/DPayload=$msi","$source/Chengliu.nsi")
    $target
}
