[CmdletBinding()]
param([switch]$Uninstall)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot

Push-Location $root
try {
    if ($Uninstall) {
        git config --unset core.hooksPath 2>$null
        Write-Host '==> Uninstalled repository Git hooks (.githooks).' -ForegroundColor Yellow
        return
    }
    git config core.hooksPath .githooks
    Write-Host '==> Enabled automatic MSI release Git hook (core.hooksPath = .githooks).' -ForegroundColor Green
    Write-Host '    Normal `git push` is unaffected; pushing any `v*` tag will auto-build MSI & upload to CNB Releases.'
} finally {
    Pop-Location
}
