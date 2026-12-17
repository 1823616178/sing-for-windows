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
    Write-Host '==> Enabled automatic Windows release Git hook (core.hooksPath = .githooks).' -ForegroundColor Green
    Write-Host '    Pushing a version tag builds Windows installers and uploads them to GitHub Releases.'
} finally {
    Pop-Location
}
