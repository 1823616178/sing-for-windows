#requires -Version 7.0
[CmdletBinding()]
param([switch]$Offline)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Push-Location (Split-Path -Parent $PSScriptRoot)
try {
    $flags = @('--locked')
    if ($Offline) { $flags += '--offline' }
    # Match the desktop build's unified Cargo features and helper digest.
    cargo build @flags -p chengliu-windows-helper -p chengliu-bridge
    if ($LASTEXITCODE -ne 0) { throw 'Helper build failed' }
    $artifacts = cargo test @flags --no-run --message-format=json --test real_recovery --test m0_real_singbox
    if ($LASTEXITCODE -ne 0) { throw 'Test compilation failed' }
    $dest = Join-Path $PWD 'target/windows10-tests'
    [void][IO.Directory]::CreateDirectory((Join-Path $dest 'deps'))
    $bins = $artifacts | ConvertFrom-Json | Where-Object { $_.reason -eq 'compiler-artifact' -and $_.executable }
    foreach ($name in 'real_recovery','m0_real_singbox') {
        $bin = @($bins | Where-Object { $_.target.name -eq $name })
        if ($bin.Count -ne 1) { throw "Missing test binary $name" }
        Copy-Item -LiteralPath $bin[0].executable -Destination "$dest/deps/$name.exe" -Force
    }
    Copy-Item -LiteralPath 'target/debug/chengliu-helper.exe' -Destination $dest -Force
    Copy-Item -LiteralPath "$PSScriptRoot/Test-Windows10Vm.ps1" -Destination $dest -Force
    & (Join-Path $PSScriptRoot 'Copy-VcRuntime.ps1') -Destination $dest -RustOnly
    Copy-Item -LiteralPath "$dest/vcruntime140.dll" -Destination "$dest/deps" -Force
    $files = @('chengliu-helper.exe','deps/real_recovery.exe','deps/m0_real_singbox.exe',
               'vcruntime140.dll','deps/vcruntime140.dll')
    $coreManifest = Get-Content -LiteralPath (Join-Path $PWD 'crates/core_dist/core-manifest.json') -Raw | ConvertFrom-Json
    $core = [string]$coreManifest.amd64.zip_name
    $coreSha = ([string]$coreManifest.amd64.zip_sha256).ToLowerInvariant()
    $source = @(
        (Join-Path $PWD "target/core-cache/$core"),
        (Join-Path $env:TEMP "chengliu-m0-official-cache/$core")
    ) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if ($source) {
        $hash = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($hash -cne $coreSha) {
            throw 'Unexpected cached core digest'
        }
        Copy-Item -LiteralPath $source -Destination $dest -Force
        $files += $core
    } elseif ($Offline) {
        throw "Missing verified core $core in target/core-cache or TEMP cache"
    }
    $hashes = [ordered]@{}
    foreach ($file in $files) {
        $hashes[$file] = (Get-FileHash -LiteralPath "$dest/$file" -Algorithm SHA256).Hash
    }
    $hashes | ConvertTo-Json | Set-Content -LiteralPath "$dest/hashes.json" -Encoding ascii
    Write-Host "Windows 10 test directory ready at $dest"
} finally {
    Pop-Location
}
