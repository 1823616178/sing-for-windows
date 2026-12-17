[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Destination,
    [switch]$RustOnly
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
# App-local deployment from the x64 redistributable CRT. Never harvest System32.
$locator = Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) 'Microsoft Visual Studio/Installer/vswhere.exe'
$vs = & $locator -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (!$vs) { throw 'Missing Visual Studio x64 C++ tools' }
$base = Join-Path $vs 'VC/Redist/MSVC'
$crt = Get-ChildItem -Path "$base/*/x64/Microsoft.VC*.CRT" -Directory |
    Where-Object { $_.Parent.Parent.Name -match '^\d+\.\d+\.\d+(\.\d+)?$' } |
    Sort-Object { [version]$_.Parent.Parent.Name } -Descending | Select-Object -First 1
if (!$crt) { throw 'Missing x64 VC++ redistributable CRT' }
$files = @('vcruntime140.dll')
if (!$RustOnly) { $files += 'msvcp140.dll','vcruntime140_1.dll' }
foreach ($file in $files) {
    $path = Join-Path $crt.FullName $file
    $signature = Get-AuthenticodeSignature -LiteralPath $path
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch '(^|, )O=Microsoft Corporation(,|$)') {
        throw "Untrusted VC++ runtime $file"
    }
    Copy-Item -LiteralPath $path -Destination (Join-Path $Destination $file) -Force
}
