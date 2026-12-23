[CmdletBinding()]
param(
    [ValidateSet('amd64', 'arm64')]
    [string]$Arch = 'amd64',
    [string]$Target = '',
    [switch]$NoBundleCore,
    [switch]$SkipTests,
    [string]$WslDistro = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = (Split-Path -Parent $PSScriptRoot)
$wslCheck = Get-Command wsl -ErrorAction SilentlyContinue
if (-not $wslCheck) {
    throw 'WSL is required to build the Linux TUI package from Windows. Run packaging/Build-LinuxTui.sh directly on Linux.'
}

$wslPrefix = @()
if (-not [string]::IsNullOrWhiteSpace($WslDistro)) {
    $wslPrefix += @('-d', $WslDistro)
}

$rootForWsl = $root.Replace('\', '/')
$wslRootRaw = (& wsl @wslPrefix -- wslpath -a $rootForWsl) | Out-String
$wslRoot = $wslRootRaw.Trim()
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($wslRoot)) {
    throw "Unable to convert repository path '$root' via wslpath."
}

$argsList = @('--arch', $Arch)
if (-not [string]::IsNullOrWhiteSpace($Target)) {
    $argsList += @('--target', $Target)
}
if ($NoBundleCore) {
    $argsList += '--no-bundle-core'
}
if ($SkipTests) {
    $argsList += '--skip-tests'
}

$escaped = ($argsList | ForEach-Object { "'$($_.Replace("'", "'\''"))'" }) -join ' '
$cmd = "cd '$wslRoot' && bash packaging/Build-LinuxTui.sh $escaped"

Write-Host "==> Invoking WSL Linux TUI packaging ($Arch)..." -ForegroundColor Cyan
& wsl @wslPrefix -- bash -lc $cmd
if ($LASTEXITCODE -ne 0) {
    throw "Linux TUI packaging failed with exit code $LASTEXITCODE"
}
