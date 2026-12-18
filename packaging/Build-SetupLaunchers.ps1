#requires -Version 7.0
# Build both non-MSI editions directly from the verified Flutter staging tree.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version,
    [Parameter(Mandatory)][string]$Directory,
    [Parameter(Mandatory)][string]$StageDirectory,
    [switch]$InstallTools
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/InstallerFormats.ps1"
$out = (Get-Item -LiteralPath $Directory).FullName
$stage = (Get-Item -LiteralPath $StageDirectory).FullName
$source = (Get-Item -LiteralPath "$PSScriptRoot/../apps/client/windows/installer").FullName
$icon = (Get-Item -LiteralPath "$source/../runner/resources/chengliu.ico").FullName
$entries = @{}
foreach ($file in Get-ChildItem -LiteralPath $stage -Recurse -Force) {
    $relative = [IO.Path]::GetRelativePath($stage, $file.FullName).Replace('\','/')
    if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        $relative -match '(^|/)(ChengliuData|chengliu\.portable|chengliu\.setup)(/|$)|\.(msi|pfx|p12|key)$') {
        throw "Unexpected payload: $relative"
    }
    if (!$file.PSIsContainer) { $entries.Add("Chengliu/$relative", $file.FullName) }
}
$coreManifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../crates/core_dist/core-manifest.json') -Raw | ConvertFrom-Json
$coreZipRel = "bundled/$($coreManifest.amd64.zip_name)"
foreach ($required in 'chengliu.exe','chengliu-helper.exe','chengliu_bridge.dll','flutter_windows.dll',
        'data/app.so','data/icudtl.dat','data/flutter_assets/AssetManifest.bin',
        'msvcp140.dll','vcruntime140.dll','vcruntime140_1.dll',
        $coreZipRel,'bundled/THIRD_PARTY_SING_BOX_LICENSE.txt') {
    if (!$entries.ContainsKey("Chengliu/$required")) { throw "Missing payload: $required" }
}
& "$PSScriptRoot/Set-HelperDigest.ps1" -BundleDirectory $stage -VerifyOnly

$compiler = Get-ChengliuCompiler -InstallTools:$InstallTools
$setup = "Chengliu-$Version-x64-Setup"
& $compiler '/Q' "/DProductVersion=$Version" "/DProductIcon=$icon" "/DTargetDir=$out" "/DTargetName=$setup" "/DPayload=$stage" "$source/Chengliu.iss" | Out-Host
if ($LASTEXITCODE) { throw "Inno Setup failed ($LASTEXITCODE)" }
$exe = Get-Item -LiteralPath "$out/$setup.exe"
$info = $exe.VersionInfo
if ($exe.Length -lt 65536 -or "$($info.FileMajorPart).$($info.FileMinorPart).$($info.FileBuildPart)" -cne $Version) {
    throw 'Unexpected Setup executable or version'
}

$zipName = "Chengliu-$Version-x64-Portable.zip"
$path = Join-Path $out $zipName
$marker = 'Chengliu/chengliu.portable'
$stream = [IO.File]::Create($path)
try {
    $archive = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($name in ($entries.Keys | Sort-Object)) {
            [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $entries[$name], $name)
        }
        [void]$archive.CreateEntry($marker)
    } finally { $archive.Dispose() }
} finally { $stream.Dispose() }

# Reopen the finished archive and verify every decompressed byte against the staging tree.
$zip = [IO.Compression.ZipFile]::OpenRead($path)
try {
    if (!$zip.GetEntry($marker) -or $zip.Entries.Count -ne ($entries.Count + 1)) {
        throw 'Portable ZIP file list mismatch'
    }
    foreach ($name in $entries.Keys) {
        $entry = $zip.GetEntry($name)
        if (!$entry) { throw "Missing ZIP entry: $name" }
        $inputStream = $entry.Open()
        try { $hash = (Get-FileHash -InputStream $inputStream -Algorithm SHA256).Hash }
        finally { $inputStream.Dispose() }
        if ($hash -ne (Get-FileHash -LiteralPath $entries[$name] -Algorithm SHA256).Hash) {
            throw "Portable ZIP digest mismatch: $name"
        }
    }
} finally { $zip.Dispose() }
$exe.Name
$zipName
