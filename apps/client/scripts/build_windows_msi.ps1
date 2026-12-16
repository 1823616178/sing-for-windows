param(
    [string]$Version,
    [string]$FlutterSdk
)

$ErrorActionPreference = 'Stop'

function Invoke-BuildCommand {
    param([string]$Executable, [string[]]$Arguments)

    & $Executable @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Executable failed with exit code $LASTEXITCODE."
    }
}

function Assert-FileHash {
    param([string]$Path, [string]$ExpectedHash, [string]$Label)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Expected packaged artifact not found ($Label): $Path"
    }
    if ((Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -ne $ExpectedHash) {
        throw "Packaged $Label does not match the Release build: $Path"
    }
}

function Assert-MsiShortcuts {
    param([string]$DecompiledWxsPath)

    [xml]$doc = Get-Content -LiteralPath $DecompiledWxsPath -Raw
    $ns = New-Object System.Xml.XmlNamespaceManager($doc.NameTable)
    $ns.AddNamespace('w', $doc.DocumentElement.NamespaceURI)

    $expected = @(
        @{ Id = 'ChengliuStartMenu'; Directory = 'ProgramMenuFolder' },
        @{ Id = 'ChengliuDesktop'; Directory = 'DesktopFolder' }
    )
    foreach ($item in $expected) {
        $node = $doc.SelectSingleNode("//w:Shortcut[@Id='$($item.Id)']", $ns)
        if (-not $node) {
            throw "Expected MSI shortcut '$($item.Id)' was not found in $DecompiledWxsPath"
        }
        if ($node.GetAttribute('Directory') -ne $item.Directory) {
            throw "MSI shortcut '$($item.Id)' must target directory '$($item.Directory)'."
        }
        if ($node.GetAttribute('Advertise') -eq 'yes' -or $node.GetAttribute('Target') -ne '[#ChengliuExecutable]') {
            throw "MSI shortcut '$($item.Id)' must be non-advertised with Target='[#ChengliuExecutable]' for taskbar pinning."
        }
        $aumid = $node.SelectSingleNode("w:ShortcutProperty[@Key='System.AppUserModel.ID']", $ns)
        if (-not $aumid -or $aumid.GetAttribute('Value') -ne 'dev.chengliu.Chengliu') {
            throw "MSI shortcut '$($item.Id)' must declare System.AppUserModel.ID='dev.chengliu.Chengliu'."
        }
    }
}

function Test-IsWindowsX64 {
    if ($PSVersionTable.PSVersion.Major -ge 6 -and -not $IsWindows) {
        return $false
    }
    $runtimeInfo = [type]::GetType('System.Runtime.InteropServices.RuntimeInformation, mscorlib')
    if ($runtimeInfo -and $runtimeInfo.GetProperty('OSArchitecture')) {
        return "$($runtimeInfo::OSArchitecture)" -eq 'X64'
    }
    $osArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    return [Environment]::Is64BitOperatingSystem -and $osArch -eq 'AMD64'
}

if (-not (Test-IsWindowsX64)) {
    throw 'This script builds the Windows x64 installer and must run on x64 Windows.'
}

$appDir = Split-Path -Parent $PSScriptRoot
$repoRoot = Split-Path -Parent (Split-Path -Parent $appDir)
$buildDir = Join-Path $appDir 'build'
$outputDir = Join-Path $buildDir 'installers'
$target = 'x86_64-pc-windows-msvc'

if (-not $Version) {
    $versionEntry = Select-String -LiteralPath (Join-Path $appDir 'pubspec.yaml') -Pattern '^version:\s*(\d+\.\d+\.\d+)'
    if (-not $versionEntry) { throw 'Set version in pubspec.yaml or pass -Version major.minor.patch.' }
    $Version = $versionEntry.Matches[0].Groups[1].Value
}
if ($Version -notmatch '^\d{1,3}\.\d{1,3}\.\d{1,5}$') {
    throw 'MSI version must use three numeric parts, such as 0.1.0.'
}
$msiVersion = [version]$Version
if ($msiVersion.Major -gt 255 -or $msiVersion.Minor -gt 255 -or $msiVersion.Build -gt 65535) {
    throw 'MSI version fields must fit within 255.255.65535.'
}
$Version = $msiVersion.ToString(3)

$previousPath = $env:Path
New-Item -ItemType Directory -Path $outputDir -Force | Out-Null
$workDir = Join-Path (Resolve-Path -LiteralPath $buildDir).Path ".msi-$([System.IO.Path]::GetRandomFileName())"
$buildLock = [System.IO.File]::Open(
    (Join-Path $outputDir '.build.lock'),
    [System.IO.FileMode]::OpenOrCreate,
    [System.IO.FileAccess]::Write,
    [System.IO.FileShare]::None
)

Push-Location $appDir
try {
    $env:Path = "$env:USERPROFILE\.cargo\bin;$env:Path"
    $cargo = (Get-Command cargo.exe).Source
    $flutter = if ($FlutterSdk) {
        (Resolve-Path -LiteralPath (Join-Path $FlutterSdk 'bin\flutter.bat')).Path
    } else {
        (Get-Command flutter.bat).Source
    }

    $rustTargetDir = Join-Path $repoRoot 'target'
    $rustOutDir = Join-Path $rustTargetDir "$target\release"
    $bridgeDll = Join-Path $rustOutDir 'chengliu_bridge.dll'
    $helperExe = Join-Path $rustOutDir 'chengliu-helper.exe'

    Write-Host '[1/3] Building Rust Release binaries (chengliu_bridge.dll & chengliu-helper.exe)'
    Set-Location -LiteralPath $repoRoot
    Invoke-BuildCommand $cargo @(
        'build', '-p', 'chengliu-bridge', '-p', 'chengliu-windows-helper',
        '--release', '--target', $target,
        '--manifest-path', (Join-Path $repoRoot 'Cargo.toml'),
        '--target-dir', $rustTargetDir
    )
    $bridgeHash = (Get-FileHash -LiteralPath $bridgeDll -Algorithm SHA256).Hash
    $helperHash = (Get-FileHash -LiteralPath $helperExe -Algorithm SHA256).Hash

    Write-Host '[2/3] Building Flutter Windows Release and assembling MSI payload'
    Set-Location -LiteralPath $appDir
    Invoke-BuildCommand $flutter @(
        'build', 'windows', '--release',
        '--build-name', $Version,
        "--dart-define=CHENGLIU_APP_VERSION=$Version"
    )

    $flutterReleaseDir = Join-Path $appDir 'build\windows\x64\runner\Release'
    if (-not (Test-Path -LiteralPath (Join-Path $flutterReleaseDir 'chengliu.exe') -PathType Leaf)) {
        throw "Flutter Release output not found at $flutterReleaseDir"
    }

    $payload = Join-Path $workDir 'payload'
    New-Item -ItemType Directory -Path $payload -Force | Out-Null
    Copy-Item -Path (Join-Path $flutterReleaseDir '*') -Destination $payload -Recurse -Force

    # Pin the exact x64 Release Rust artifacts and tray icon into the staged payload.
    Copy-Item -LiteralPath $bridgeDll -Destination (Join-Path $payload 'chengliu_bridge.dll') -Force
    Copy-Item -LiteralPath $helperExe -Destination (Join-Path $payload 'chengliu-helper.exe') -Force
    Copy-Item -LiteralPath (Join-Path $appDir 'windows\runner\resources\chengliu.ico') -Destination (Join-Path $payload 'chengliu.ico') -Force

    Assert-FileHash (Join-Path $payload 'chengliu_bridge.dll') $bridgeHash 'chengliu_bridge.dll'
    Assert-FileHash (Join-Path $payload 'chengliu-helper.exe') $helperHash 'chengliu-helper.exe'

    # Flutter initially binds target/release. Rebind after replacing the helper
    # with the target-specific x64 binary, before WiX reads the payload.
    Invoke-BuildCommand 'pwsh.exe' @(
        '-NoProfile', '-File', (Join-Path $repoRoot 'packaging/Set-HelperDigest.ps1'),
        '-BundleDirectory', $payload
    )
    $runnerHash = (Get-FileHash -LiteralPath (Join-Path $payload 'chengliu.exe') -Algorithm SHA256).Hash

    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    $vs = & $vswhere -latest -products '*' `
        -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 Microsoft.VisualStudio.Component.VC.CMake.Project `
        -property installationPath
    if ($LASTEXITCODE -ne 0 -or -not $vs) {
        throw 'Visual Studio with the x64 C++ toolchain and CMake is required.'
    }
    # Keep the Visual C++ runtime beside the executable for app-local deployment.
    $redistVersion = (Get-Content -LiteralPath (Join-Path $vs 'VC\Auxiliary\Build\Microsoft.VCRedistVersion.default.txt') -Raw).Trim()
    $redistX64 = Join-Path $vs "VC\Redist\MSVC\$redistVersion\x64"
    $crt = Get-ChildItem -LiteralPath $redistX64 -Directory -Filter 'Microsoft.VC*.CRT' | Select-Object -First 1
    if (-not $crt) { throw "Visual C++ x64 redistributable files were not found in $redistX64." }
    Get-ChildItem -LiteralPath $crt.FullName -File -Filter '*.dll' | Copy-Item -Destination $payload -Force

    Write-Host '[3/3] Building and verifying the MSI package'
    $wixVersion = '5.0.2'
    $wixDir = Join-Path $buildDir "msi-tools\wix-$wixVersion"
    $wix = Join-Path $wixDir 'wix.exe'
    if (-not (Test-Path -LiteralPath $wix -PathType Leaf)) {
        $dotnet = (Get-Command dotnet.exe).Source
        Invoke-BuildCommand $dotnet @('tool', 'install', 'wix', '--version', $wixVersion, '--tool-path', $wixDir)
    }
    $uiExt = "WixToolset.UI.wixext/$wixVersion"
    $installedExts = & $wix extension list -g
    if ($LASTEXITCODE -ne 0 -or -not ($installedExts | Where-Object { $_ -match "^WixToolset\.UI\.wixext\s+$([regex]::Escape($wixVersion))$" })) {
        Invoke-BuildCommand $wix @('extension', 'add', '-g', $uiExt)
    }

    $installerDir = Join-Path $appDir 'windows\installer'
    $msiName = "Chengliu-$Version-x64.msi"
    $stageMsi = Join-Path $workDir $msiName
    Invoke-BuildCommand $wix @(
        'build', '-arch', 'x64', '-ext', $uiExt, '-culture', 'zh-cn',
        '-d', "ProductVersion=$Version",
        '-b', "payload=$payload", '-b', "installer=$installerDir",
        '-o', $stageMsi, (Join-Path $installerDir 'Chengliu.wxs')
    )

    # Decompile and audit the produced MSI contents and shortcuts.
    $extracted = Join-Path $workDir 'extracted'
    $verifyWxs = Join-Path $workDir 'verify.wxs'
    Invoke-BuildCommand $wix @(
        'msi', 'decompile', $stageMsi, '-x', $extracted, '-o', $verifyWxs
    )
    Assert-FileHash (Join-Path $extracted 'File\ChengliuExecutable') $runnerHash 'MSI ChengliuExecutable'
    Assert-FileHash (Join-Path $extracted 'File\ChengliuBridgeDll') $bridgeHash 'MSI ChengliuBridgeDll'
    Assert-FileHash (Join-Path $extracted 'File\ChengliuHelperExe') $helperHash 'MSI ChengliuHelperExe'
    Assert-MsiShortcuts $verifyWxs

    $outputMsi = Join-Path $outputDir $msiName
    Move-Item -LiteralPath $stageMsi -Destination $outputMsi -Force
    $msiSha256 = (Get-FileHash -LiteralPath $outputMsi -Algorithm SHA256).Hash.ToLowerInvariant()
    $outputSha256 = "$outputMsi.sha256"
    [System.IO.File]::WriteAllText($outputSha256, "$msiSha256  $msiName`n", [System.Text.UTF8Encoding]::new($false))

    Write-Host "MSI: $outputMsi"
    Write-Host "MSI SHA-256: $msiSha256"
    Write-Host "Checksum file: $outputSha256"
    Write-Host "Verified chengliu_bridge.dll SHA-256: $bridgeHash"
    Write-Host "Verified chengliu-helper.exe SHA-256: $helperHash"
} finally {
    $env:Path = $previousPath
    Pop-Location
    $buildLock.Dispose()
    if ((Test-Path -LiteralPath $workDir) -and (Resolve-Path -LiteralPath $workDir).Path -eq $workDir) {
        Remove-Item -LiteralPath $workDir -Recurse -Force
    }
}
