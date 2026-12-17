@echo off
setlocal
title Chengliu - Windows x64 Installers and GitHub Release
where.exe pwsh.exe >nul 2>&1
if errorlevel 1 (
    echo PowerShell 7 is required. Install it with: winget install Microsoft.PowerShell
    if "%~1"=="" pause
    exit /b 1
)
pwsh.exe -NoProfile -File "%~dp0packaging\Release-Version.ps1" %*
set "result=%errorlevel%"
if not "%result%"=="0" echo Release stopped. See the error above.
if "%~1"=="" pause
exit /b %result%
