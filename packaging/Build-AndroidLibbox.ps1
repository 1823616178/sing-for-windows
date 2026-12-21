#requires -Version 7.0
[CmdletBinding(PositionalBinding = $false)]
param(
    [string]$Version = '',
    [string]$SourceDir = '',
    [string]$GoRoot = '',
    [string]$JavaHome = '',
    [string]$NdkHome = '',
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = Split-Path -Parent $PSScriptRoot
$manifestPath = Join-Path $root 'crates/core_dist/core-manifest.json'
$outputDir = Join-Path $root 'apps/client/android/app/libs'
$cacheRoot = Join-Path $root 'target/android-libbox-cache'

if ([string]::IsNullOrWhiteSpace($Version)) {
    $Version = [string]((Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json).version)
}
if ([string]::IsNullOrWhiteSpace($SourceDir)) {
    $SourceDir = Join-Path $root 'target/sing-box-src'
}

function Resolve-Directory([string]$candidate, [string]$label) {
    if ([string]::IsNullOrWhiteSpace($candidate)) {
        throw "$label is not configured."
    }
    $resolved = Resolve-Path -LiteralPath $candidate -ErrorAction Stop
    return $resolved.Path
}

function Resolve-Tool([string]$candidate, [string]$name) {
    if (-not [string]::IsNullOrWhiteSpace($candidate)) {
        if (-not (Test-Path -LiteralPath $candidate)) {
            throw "$name was not found at $candidate."
        }
        return (Resolve-Path -LiteralPath $candidate).Path
    }
    $command = Get-Command $name -ErrorAction SilentlyContinue
    if ($null -eq $command) {
        throw "$name is not available in PATH."
    }
    return $command.Source
}

if (-not (Test-Path -LiteralPath $SourceDir)) {
    New-Item -ItemType Directory -Path (Split-Path -Parent $SourceDir) -Force | Out-Null
    & git clone --depth 1 --branch "v$Version" 'https://github.com/SagerNet/sing-box.git' $SourceDir
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to clone sing-box v$Version."
    }
}
$SourceDir = Resolve-Directory $SourceDir 'sing-box source directory'

if ([string]::IsNullOrWhiteSpace($GoRoot)) {
    $localGoRoot = Join-Path $root 'target/tools/go'
    $GoRoot = if (Test-Path -LiteralPath $localGoRoot) { $localGoRoot } else { $env:GOROOT }
}
if (-not [string]::IsNullOrWhiteSpace($GoRoot)) {
    $GoRoot = Resolve-Directory $GoRoot 'Go root'
    $goExe = Join-Path $GoRoot 'bin/go.exe'
} else {
    $goExe = Resolve-Tool '' 'go.exe'
    $GoRoot = Split-Path -Parent (Split-Path -Parent $goExe)
}
if (-not (Test-Path -LiteralPath $goExe)) {
    throw "Go executable was not found at $goExe."
}

if ([string]::IsNullOrWhiteSpace($JavaHome)) {
    $localJavaHome = Join-Path $root 'target/tools/jdk17/current'
    $JavaHome = if (Test-Path -LiteralPath $localJavaHome) { $localJavaHome } else { $env:JAVA_HOME }
}
if ([string]::IsNullOrWhiteSpace($JavaHome)) {
    throw 'JAVA_HOME must point to JDK 17 when building libbox.aar.'
}
$JavaHome = Resolve-Directory $JavaHome 'Java home'
$javaPath = Join-Path $JavaHome 'bin/java.exe'
$javacPath = Join-Path $JavaHome 'bin/javac.exe'
if (-not (Test-Path -LiteralPath $javaPath) -or -not (Test-Path -LiteralPath $javacPath)) {
    throw "JDK 17 was not found under $JavaHome."
}
$javaVersion = (& $javaPath -version 2>&1 | Out-String)
if ($javaVersion -notmatch 'version "17\.') {
    $localJavaHome = Join-Path $root 'target/tools/jdk17/current'
    $localJavaPath = Join-Path $localJavaHome 'bin/java.exe'
    if ($JavaHome -ne $localJavaHome -and (Test-Path -LiteralPath $localJavaPath)) {
        $JavaHome = Resolve-Directory $localJavaHome 'Java 17 home'
        $javaPath = Join-Path $JavaHome 'bin/java.exe'
        $javacPath = Join-Path $JavaHome 'bin/javac.exe'
        $javaVersion = (& $javaPath -version 2>&1 | Out-String)
    }
    if ($javaVersion -notmatch 'version "17\.') {
        throw "libbox generation requires JDK 17. Found: $javaVersion"
    }
}

if ([string]::IsNullOrWhiteSpace($NdkHome)) {
    $NdkHome = $env:ANDROID_NDK_HOME
}
if ([string]::IsNullOrWhiteSpace($NdkHome)) {
    $sdkRoot = $env:ANDROID_SDK_ROOT
    if ([string]::IsNullOrWhiteSpace($sdkRoot)) { $sdkRoot = $env:ANDROID_HOME }
    if ([string]::IsNullOrWhiteSpace($sdkRoot)) {
        $sdkRoot = Join-Path $env:LOCALAPPDATA 'Android/sdk'
    }
    if (-not [string]::IsNullOrWhiteSpace($sdkRoot)) {
        $ndkHome = Get-ChildItem -LiteralPath (Join-Path $sdkRoot 'ndk') -Directory -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending | Select-Object -First 1 -ExpandProperty FullName
        $NdkHome = $ndkHome
    }
}
$NdkHome = Resolve-Directory $NdkHome 'Android NDK'

$architectures = @('arm64', 'arm', 'amd64', '386')
$versionCache = Join-Path $cacheRoot "v$Version"
$goWorkspace = Join-Path $root 'target/android-libbox-gopath'
New-Item -ItemType Directory -Path $versionCache, $goWorkspace, $outputDir -Force | Out-Null

$oldGoRoot = $env:GOROOT
$oldGoPath = $env:GOPATH
$oldJavaHome = $env:JAVA_HOME
$oldNdkHome = $env:ANDROID_NDK_HOME
$oldAndroidHome = $env:ANDROID_HOME
$oldAndroidSdkRoot = $env:ANDROID_SDK_ROOT
$oldPath = $env:PATH
try {
    $env:GOROOT = $GoRoot
    $env:GOPATH = $goWorkspace
    $env:JAVA_HOME = $JavaHome
    $env:ANDROID_NDK_HOME = $NdkHome
    $androidSdkRoot = Split-Path -Parent (Split-Path -Parent $NdkHome)
    $env:ANDROID_HOME = $androidSdkRoot
    $env:ANDROID_SDK_ROOT = $androidSdkRoot
    $env:PATH = "$(Join-Path $GoRoot 'bin');$(Join-Path $goWorkspace 'bin');$(Join-Path $JavaHome 'bin');$oldPath"

    $gomobileExe = Join-Path $goWorkspace 'bin/gomobile.exe'
    $gobindExe = Join-Path $goWorkspace 'bin/gobind.exe'
    if ($Force -or -not (Test-Path -LiteralPath $gomobileExe) -or -not (Test-Path -LiteralPath $gobindExe)) {
        Write-Host 'Installing gomobile tools' -ForegroundColor Cyan
        & $goExe install github.com/sagernet/gomobile/cmd/gomobile@v0.1.12
        if ($LASTEXITCODE -ne 0) { throw 'Unable to install gomobile.' }
        & $goExe install github.com/sagernet/gomobile/cmd/gobind@v0.1.12
        if ($LASTEXITCODE -ne 0) { throw 'Unable to install gobind.' }
    }

    foreach ($architecture in $architectures) {
        $archDir = Join-Path $versionCache $architecture
        $mainAar = Join-Path $archDir 'libbox.aar'
        $legacyAar = Join-Path $archDir 'libbox-legacy.aar'
        if (-not $Force -and (Test-Path -LiteralPath $mainAar) -and (Test-Path -LiteralPath $legacyAar)) {
            Write-Host "Using cached libbox for Android $architecture" -ForegroundColor DarkGray
            continue
        }

        New-Item -ItemType Directory -Path $archDir -Force | Out-Null
        Push-Location $SourceDir
        try {
            foreach ($generated in @('libbox.aar', 'libbox-legacy.aar')) {
                if (Test-Path -LiteralPath $generated) {
                    Remove-Item -LiteralPath $generated -Force
                }
            }
            Write-Host "Building libbox for Android $architecture" -ForegroundColor Cyan
            & $goExe run ./cmd/internal/build_libbox -target android -platform "android/$architecture"
            if ($LASTEXITCODE -ne 0) {
                throw "libbox build failed for Android $architecture."
            }
            Copy-Item -LiteralPath (Join-Path $SourceDir 'libbox.aar') -Destination $mainAar -Force
            Copy-Item -LiteralPath (Join-Path $SourceDir 'libbox-legacy.aar') -Destination $legacyAar -Force
        } finally {
            Pop-Location
        }
    }

    Push-Location $SourceDir
    try {
        $mainInputs = $architectures | ForEach-Object { Join-Path $versionCache "$_/libbox.aar" }
        $legacyInputs = $architectures | ForEach-Object { Join-Path $versionCache "$_/libbox-legacy.aar" }
        $mainOutput = Join-Path $outputDir 'libbox.aar'
        $legacyOutput = Join-Path $outputDir 'libbox-legacy.aar'
        Write-Host 'Merging Android ABI slices' -ForegroundColor Cyan
        & $goExe run ./cmd/internal/merge_aar -output $mainOutput @mainInputs
        if ($LASTEXITCODE -ne 0) { throw 'Unable to merge libbox.aar.' }
        & $goExe run ./cmd/internal/merge_aar -output $legacyOutput @legacyInputs
        if ($LASTEXITCODE -ne 0) { throw 'Unable to merge libbox-legacy.aar.' }
    } finally {
        Pop-Location
    }
} finally {
    $env:GOROOT = $oldGoRoot
    $env:GOPATH = $oldGoPath
    $env:JAVA_HOME = $oldJavaHome
    $env:ANDROID_NDK_HOME = $oldNdkHome
    $env:ANDROID_HOME = $oldAndroidHome
    $env:ANDROID_SDK_ROOT = $oldAndroidSdkRoot
    $env:PATH = $oldPath
}

$metadata = [ordered]@{
    source = 'https://github.com/SagerNet/sing-box'
    version = $Version
    generatedAt = [DateTime]::UtcNow.ToString('o')
    architectures = $architectures
    libboxSha256 = (Get-FileHash -LiteralPath (Join-Path $outputDir 'libbox.aar') -Algorithm SHA256).Hash.ToLowerInvariant()
    legacySha256 = (Get-FileHash -LiteralPath (Join-Path $outputDir 'libbox-legacy.aar') -Algorithm SHA256).Hash.ToLowerInvariant()
}
$metadata | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $outputDir 'libbox-manifest.json') -Encoding utf8
Write-Host "Android libbox v$Version is ready under $outputDir" -ForegroundColor Green
