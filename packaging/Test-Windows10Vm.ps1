#requires -Version 5.1
[CmdletBinding()]
param([switch]$IsolatedVm, [switch]$SelfTest)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$testAdapters = @('ChengliuTun', 'ChengliuTest')
function Get-ChengliuTestAdapterNames([object[]]$Adapters) {
    foreach ($adapter in $Adapters) {
        if ($adapter.Name -in $testAdapters) { $adapter.Name }
    }
}
if ($SelfTest) {
    # Exercise detection with synthetic objects only, without touching networking.
    $normal = 'ChengliuTest'
    $fixturePath = "$PSScriptRoot/../tests/fixtures/valid_minimal.json"
    if (Test-Path -LiteralPath $fixturePath) {
        $fixture = Get-Content -LiteralPath $fixturePath -Raw -Encoding UTF8 | ConvertFrom-Json
        $normal = ($fixture.inbounds | Where-Object type -eq 'tun').interface_name
    }
    $sample = @('Ethernet', 'ChengliuTun2', 'ChengliuTun', $normal) |
        ForEach-Object { [pscustomobject]@{ Name = $_ } }
    $found = @(Get-ChengliuTestAdapterNames $sample)
    if ($normal -ne 'ChengliuTest' -or ($found -join ',') -cne "ChengliuTun,$normal") {
        throw 'VM adapter detection does not match the two real TUN tests.'
    }
    Write-Host 'Both VM test adapters detected. Unrelated names ignored.'
    return
}
if (!$IsolatedVm) { throw 'Use -IsolatedVm only in a disposable Windows 10 VM with a clean checkpoint. These tests change networking.' }
$os = Get-CimInstance Win32_OperatingSystem
$build = [int]$os.BuildNumber
if ($os.ProductType -ne 1 -or $build -lt 10240 -or $build -ge 22000 -or $env:PROCESSOR_ARCHITECTURE -ne 'AMD64') {
    throw "Windows 10 x64 desktop required. Detected build $build."
}
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run from an elevated PowerShell in the isolated VM.'
}
function Test-ChengliuProcesses {
    return [bool](Get-Process -Name chengliu,chengliu-helper,sing-box -ErrorAction SilentlyContinue)
}
if (Test-ChengliuProcesses) { throw 'Client, helper or kernel already running.' }
$report = [ordered]@{
    build = $build
    startedUtc = [DateTime]::UtcNow.ToString('o')
    helperSha256 = $null
    checkedAdapters = $testAdapters
    residualAdapters = @()
    tests = [ordered]@{}
    passed = $false
}
$previousTemp = $env:TEMP
$previousTmp = $env:TMP
$work = Join-Path $previousTemp ('chengliu-test-' + [guid]::NewGuid())
try {
    $report.residualAdapters = @(Get-ChengliuTestAdapterNames (Get-NetAdapter -IncludeHidden))
    if ($report.residualAdapters.Count) {
        throw "Test adapter already present: $($report.residualAdapters -join ', '). Restore the clean checkpoint."
    }
    $hashes = Get-Content -LiteralPath "$PSScriptRoot/hashes.json" -Raw | ConvertFrom-Json
    foreach ($file in 'chengliu-helper.exe','deps/real_recovery.exe','deps/m0_real_singbox.exe','vcruntime140.dll','deps/vcruntime140.dll') {
        if ((Get-FileHash -LiteralPath "$PSScriptRoot/$file" -Algorithm SHA256).Hash -ne $hashes.$file) {
            throw "Corrupted binary $file"
        }
    }
    $report.helperSha256 = $hashes.'chengliu-helper.exe'
    $cache = Join-Path $work 'chengliu-m0-official-cache'
    [void][IO.Directory]::CreateDirectory($cache)
    $env:TEMP = $work
    $env:TMP = $work
    $core = $hashes.PSObject.Properties.Name | Where-Object { $_ -like 'sing-box-*-windows-amd64.zip' } | Select-Object -First 1
    if ($core) {
        if ((Get-FileHash -LiteralPath "$PSScriptRoot/$core" -Algorithm SHA256).Hash -ne $hashes.$core) {
            throw 'Corrupted core archive'
        }
        Copy-Item -LiteralPath "$PSScriptRoot/$core" -Destination $cache
    }
    # The crash test prepares the verified core ZIP also used by real_recovery.
    $cases = [ordered]@{
        m0_real_singbox = 'real_wintun_crash_cleans_adapter_routes_dns_and_process'
        real_recovery = 'real_tun_start_probe_and_cleanup'
    }
    foreach ($case in $cases.GetEnumerator()) {
        $report.tests[$case.Value] = 'failed'
        $lines = & "$PSScriptRoot/deps/$($case.Key).exe" --ignored --exact $case.Value --color never
        $lines | Out-Host
        $testPassed = $LASTEXITCODE -eq 0 -and ($lines -match '^test result: ok\. 1 passed; 0 failed;')
        $deadline = [DateTime]::UtcNow.AddSeconds(15)
        do {
            $running = Test-ChengliuProcesses
            $report.residualAdapters = @(Get-ChengliuTestAdapterNames (Get-NetAdapter -IncludeHidden))
            if (!$running -and !$report.residualAdapters.Count) { break }
            Start-Sleep -Milliseconds 250
        } while ([DateTime]::UtcNow -lt $deadline)
        if ($report.residualAdapters.Count) {
            throw "Session adapter still present: $($report.residualAdapters -join ', ')"
        }
        if ($running) { throw 'Client, helper or kernel did not exit.' }
        if (!$testPassed) { throw "Test failed or skipped $($case.Value)" }
        $report.tests[$case.Value] = 'passed'
    }
    $report.passed = $true
} finally {
    $env:TEMP = $previousTemp
    $env:TMP = $previousTmp
    $report.finishedUtc = [DateTime]::UtcNow.ToString('o')
    $report | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath "$PSScriptRoot/windows10-tun.json" -Encoding utf8
    Write-Host "Report saved to $PSScriptRoot/windows10-tun.json"
}
