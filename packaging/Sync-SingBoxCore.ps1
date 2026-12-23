#requires -Version 7.0
[CmdletBinding(PositionalBinding = $false)]
param(
    [switch]$UpdateManifest,
    [switch]$SkipUpdateCheck,
    [switch]$CheckOnly,
    [string]$CacheDir = '',
    [string]$StageDirectory = '',
    [ValidateSet('amd64', '386')][string]$CoreArch = 'amd64',
    [switch]$PassThru
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

Add-Type -AssemblyName System.IO.Compression.FileSystem

$root = Split-Path -Parent $PSScriptRoot
$manifestPath = Join-Path $root 'crates/core_dist/core-manifest.json'
$sampleConfig = Join-Path $root 'docs/examples/structure-only.json'
if (-not (Test-Path -LiteralPath $manifestPath)) {
    throw "Missing core manifest: $manifestPath"
}
if ([string]::IsNullOrWhiteSpace($CacheDir)) {
    $CacheDir = Join-Path $root 'target/core-cache'
}

function Get-GitHubHeaders {
    $headers = @{
        Accept       = 'application/vnd.github+json'
        'User-Agent' = 'Chengliu-core-sync'
    }
    $token = $env:GH_TOKEN
    if ([string]::IsNullOrWhiteSpace($token)) { $token = $env:GITHUB_TOKEN }
    if ([string]::IsNullOrWhiteSpace($token)) {
        try {
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = 'git'
            $psi.Arguments = 'credential fill'
            $psi.UseShellExecute = $false
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.CreateNoWindow = $true
            $psi.Environment['GIT_TERMINAL_PROMPT'] = '0'
            $psi.Environment['GCM_INTERACTIVE'] = 'never'
            $proc = [System.Diagnostics.Process]::Start($psi)
            try {
                $proc.StandardInput.Write("protocol=https`nhost=github.com`nusername=1823616178`n`n")
                $proc.StandardInput.Close()
                if ($proc.WaitForExit(5000) -and $proc.ExitCode -eq 0) {
                    $stdout = $proc.StandardOutput.ReadToEnd()
                    $pw = ($stdout -split "`r?`n") | Where-Object { $_ -like 'password=*' } | Select-Object -First 1
                    if ($pw) { $token = $pw.Substring(9).Trim() }
                } elseif (-not $proc.HasExited) {
                    $proc.Kill($true)
                }
            } finally {
                $proc.Dispose()
            }
        } catch {
            # Unauthenticated public API fallback is fine.
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($token)) {
        $headers.Authorization = "Bearer $token"
    }
    return $headers
}

function Get-Sha256Lower([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Test-Sha256Hex([string]$Value) {
    return (-not [string]::IsNullOrWhiteSpace($Value)) -and ($Value -cmatch '^[0-9a-f]{64}$')
}

function Get-AssetSha256($Asset) {
    if ($null -eq $Asset) { return $null }
    $digestProp = $Asset.PSObject.Properties['digest']
    if ($null -eq $digestProp -or [string]::IsNullOrWhiteSpace([string]$digestProp.Value)) {
        return $null
    }
    $raw = ([string]$digestProp.Value).Trim().ToLowerInvariant()
    if ($raw.StartsWith('sha256:')) {
        $raw = $raw.Substring(7)
    }
    if (Test-Sha256Hex $raw) { return $raw }
    return $null
}

function Invoke-DownloadFile([string]$Url, [string]$Destination, [long]$ExpectedSize, [string]$ExpectedSha256) {
    if (-not $Url.StartsWith('https://')) {
        throw "Refusing non-HTTPS core download URL: $Url"
    }
    $parent = Split-Path -Parent $Destination
    if (-not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $part = "$Destination.part"
    if (Test-Path -LiteralPath $part) {
        Remove-Item -LiteralPath $part -Force
    }
    Write-Host "==> Downloading $(Split-Path -Leaf $Destination)..." -ForegroundColor Cyan
    try {
        Invoke-WebRequest -Uri $Url -OutFile $part -Headers @{ 'User-Agent' = 'Chengliu-core-sync' } -TimeoutSec 300
        $item = Get-Item -LiteralPath $part
        if ($ExpectedSize -gt 0 -and $item.Length -ne $ExpectedSize) {
            throw "Downloaded size mismatch for $($item.Name): expected $ExpectedSize bytes, got $($item.Length)"
        }
        $actualSha = Get-Sha256Lower $part
        if ($actualSha -cne $ExpectedSha256) {
            throw "Downloaded SHA-256 mismatch for $($item.Name): expected $ExpectedSha256, got $actualSha"
        }
        Move-Item -LiteralPath $part -Destination $Destination -Force
    } catch {
        if (Test-Path -LiteralPath $part) {
            Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
        }
        throw
    }
}

function Ensure-VerifiedCoreZip(
    [string]$ZipName,
    [string]$DownloadUrl,
    [long]$ExpectedSize,
    [string]$ExpectedSha256,
    [string]$CacheDirectory
) {
    $target = Join-Path $CacheDirectory $ZipName
    if (Test-Path -LiteralPath $target) {
        $item = Get-Item -LiteralPath $target
        if (($ExpectedSize -le 0 -or $item.Length -eq $ExpectedSize) -and (Get-Sha256Lower $target) -ceq $ExpectedSha256) {
            return (Get-Item -LiteralPath $target).FullName
        }
        Write-Warning "Cached core ZIP failed integrity check; re-downloading: $target"
        Remove-Item -LiteralPath $target -Force
    }

    # Reuse existing verified local copy if available on developer machine.
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA "Chengliu/staging/cores/$ZipName"),
        (Join-Path $env:TEMP "chengliu-m0-official-cache/$ZipName")
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) {
            $item = Get-Item -LiteralPath $candidate
            if (($ExpectedSize -le 0 -or $item.Length -eq $ExpectedSize) -and (Get-Sha256Lower $candidate) -ceq $ExpectedSha256) {
                New-Item -ItemType Directory -Path $CacheDirectory -Force | Out-Null
                Copy-Item -LiteralPath $candidate -Destination $target -Force
                return (Get-Item -LiteralPath $target).FullName
            }
        }
    }

    Invoke-DownloadFile -Url $DownloadUrl -Destination $target -ExpectedSize $ExpectedSize -ExpectedSha256 $ExpectedSha256
    return (Get-Item -LiteralPath $target).FullName
}

function Test-CoreZipArchive(
    [string]$ZipPath,
    [string]$ExpectedVersion,
    [string]$ExpectedArch,
    [string]$ExpectedZipSha256,
    [string]$ExpectedExeSha256,
    [string[]]$AllowedFiles,
    [string[]]$RequiredFiles,
    [string[]]$RequiredTags,
    [string]$SampleConfigPath
) {
    $actualZipSha = Get-Sha256Lower $ZipPath
    if ($actualZipSha -cne $ExpectedZipSha256) {
        throw "Core ZIP SHA-256 mismatch: expected $ExpectedZipSha256, got $actualZipSha"
    }

    $work = Join-Path ([IO.Path]::GetTempPath()) ('chengliu-core-verify-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    try {
        $expectedPrefix = "sing-box-$ExpectedVersion-windows-$ExpectedArch/"
        $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $totalBytes = [long]0
        $maxExtracted = [long](200 * 1024 * 1024)

        $archive = [IO.Compression.ZipFile]::OpenRead($ZipPath)
        try {
            foreach ($entry in $archive.Entries) {
                $norm = $entry.FullName.Replace('\', '/')
                if ($norm.EndsWith('/')) { continue }
                if ($norm.StartsWith('/') -or $norm.Contains('..') -or -not $norm.StartsWith($expectedPrefix, [StringComparison]::Ordinal)) {
                    throw "Unexpected ZIP entry path: $norm"
                }
                $leaf = $norm.Substring($expectedPrefix.Length)
                if ($leaf.Contains('/') -or ($AllowedFiles -cnotcontains $leaf)) {
                    throw "Non-whitelisted file inside sing-box ZIP: $leaf"
                }
                if (-not $seen.Add($leaf)) {
                    throw "Duplicate entry in sing-box ZIP: $leaf"
                }
                $totalBytes += $entry.Length
                if ($totalBytes -gt $maxExtracted) {
                    throw "Extracted sing-box payload exceeds safety limit ($totalBytes bytes)"
                }
                $dest = Join-Path $work $leaf
                [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $dest, $true)
            }
        } finally {
            $archive.Dispose()
        }

        foreach ($req in $RequiredFiles) {
            if (-not $seen.Contains($req)) {
                throw "sing-box ZIP is missing required file: $req"
            }
        }

        $exePath = Join-Path $work 'sing-box.exe'
        $exeSha = Get-Sha256Lower $exePath
        if (-not [string]::IsNullOrWhiteSpace($ExpectedExeSha256) -and $exeSha -cne $ExpectedExeSha256) {
            throw "Extracted sing-box.exe SHA-256 mismatch: expected $ExpectedExeSha256, got $exeSha"
        }

        $licenseText = Get-Content -LiteralPath (Join-Path $work 'LICENSE') -Raw

        $verOutput = (& $exePath version 2>&1 | Out-String)
        if ($LASTEXITCODE -ne 0) {
            throw "sing-box.exe version exited with code ${LASTEXITCODE}: $verOutput"
        }
        $lines = @($verOutput -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        $verLine = $lines | Where-Object { $_ -like 'sing-box version *' } | Select-Object -First 1
        if (-not $verLine -or $verLine.Substring('sing-box version '.Length).Trim() -cne $ExpectedVersion) {
            throw "sing-box.exe version mismatch (expected $ExpectedVersion): $verLine"
        }
        $envLine = $lines | Where-Object { $_ -like 'Environment:*' } | Select-Object -First 1
        if (-not $envLine -or $envLine -notmatch "windows/$ExpectedArch\b") {
            throw "sing-box.exe environment mismatch (expected windows/$ExpectedArch): $envLine"
        }
        $tagsLine = $lines | Where-Object { $_ -like 'Tags:*' } | Select-Object -First 1
        $tags = @()
        if ($tagsLine) {
            $tags = @($tagsLine.Substring('Tags:'.Length).Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
        foreach ($tag in $RequiredTags) {
            if ($tags -cnotcontains $tag) {
                throw "sing-box.exe is missing required build tag '$tag' (found: $($tags -join ', '))"
            }
        }

        if ($SampleConfigPath -and (Test-Path -LiteralPath $SampleConfigPath)) {
            $checkOutput = (& $exePath check -c $SampleConfigPath 2>&1 | Out-String)
            if ($LASTEXITCODE -ne 0) {
                throw "sing-box.exe v$ExpectedVersion failed compatibility check against $SampleConfigPath (exit $LASTEXITCODE):`n$checkOutput"
            }
        }

        return [pscustomobject]@{
            Version     = $ExpectedVersion
            Arch        = $ExpectedArch
            ZipSha256   = $actualZipSha
            ExeSha256   = $exeSha
            BuildTags   = $tags
            LicenseText = $licenseText
        }
    } finally {
        if (Test-Path -LiteralPath $work) {
            Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
$currentVer = [string]$manifest.version
$updated = $false
$verifiedInfo = $null

if (-not $SkipUpdateCheck) {
    Write-Host "==> Checking SagerNet/sing-box latest stable release (current: v$currentVer)..." -ForegroundColor Cyan
    $headers = Get-GitHubHeaders
    $latest = Invoke-RestMethod -Uri 'https://api.github.com/repos/SagerNet/sing-box/releases/latest' -Headers $headers -TimeoutSec 20
    if ($latest.draft -or $latest.prerelease) {
        throw "Unexpected non-stable response from SagerNet/sing-box latest endpoint: $($latest.tag_name)"
    }
    $latestTag = ([string]$latest.tag_name).Trim()
    if ($latestTag -notmatch '^v(\d+\.\d+\.\d+)$') {
        throw "Unsupported sing-box latest tag format: '$latestTag'"
    }
    $latestVer = $Matches[1]

    if ([version]$latestVer -gt [version]$currentVer) {
        Write-Host "==> Newer sing-box stable release found: v$currentVer -> v$latestVer" -ForegroundColor Yellow
        if ($CheckOnly) {
            if ($PassThru) {
                [pscustomobject]@{
                    CurrentVersion = $currentVer
                    LatestVersion  = $latestVer
                    UpdateAvailable = $true
                    Updated        = $false
                }
            }
            return
        }

        # Fetch pinned tag metadata so asset selection never depends on a moving latest pointer.
        $tagRelease = Invoke-RestMethod -Uri "https://api.github.com/repos/SagerNet/sing-box/releases/tags/$latestTag" -Headers $headers -TimeoutSec 20
        $amd64Name = "sing-box-$latestVer-windows-amd64.zip"
        $arm64Name = "sing-box-$latestVer-windows-arm64.zip"
        $win386Name = "sing-box-$latestVer-windows-386.zip"
        $linuxAmd64Name = "sing-box-$latestVer-linux-amd64.tar.gz"
        $linuxArm64Name = "sing-box-$latestVer-linux-arm64.tar.gz"
        $amd64Asset = @($tagRelease.assets | Where-Object { $_.name -ceq $amd64Name })
        $arm64Asset = @($tagRelease.assets | Where-Object { $_.name -ceq $arm64Name })
        $win386Asset = @($tagRelease.assets | Where-Object { $_.name -ceq $win386Name })
        $linuxAmd64Asset = @($tagRelease.assets | Where-Object { $_.name -ceq $linuxAmd64Name })
        $linuxArm64Asset = @($tagRelease.assets | Where-Object { $_.name -ceq $linuxArm64Name })
        if ($amd64Asset.Count -ne 1) {
            throw "Expected exactly one asset named '$amd64Name' in sing-box $latestTag"
        }
        $amd64 = $amd64Asset[0]
        $amd64Sha = Get-AssetSha256 $amd64
        if (-not $amd64Sha) {
            throw "GitHub release metadata for $amd64Name is missing a valid SHA-256 digest."
        }
        if ($arm64Asset.Count -ne 1) {
            throw "Expected exactly one asset named '$arm64Name' in sing-box $latestTag"
        }
        $arm64 = $arm64Asset[0]
        $arm64Sha = Get-AssetSha256 $arm64
        if (-not $arm64Sha) {
            throw "GitHub release metadata for $arm64Name is missing a valid SHA-256 digest."
        }
        if ($linuxAmd64Asset.Count -ne 1) {
            throw "Expected exactly one asset named '$linuxAmd64Name' in sing-box $latestTag"
        }
        $linuxAmd64 = $linuxAmd64Asset[0]
        $linuxAmd64Sha = Get-AssetSha256 $linuxAmd64
        if (-not $linuxAmd64Sha) {
            throw "GitHub release metadata for $linuxAmd64Name is missing a valid SHA-256 digest."
        }
        if ($linuxArm64Asset.Count -ne 1) {
            throw "Expected exactly one asset named '$linuxArm64Name' in sing-box $latestTag"
        }
        $linuxArm64 = $linuxArm64Asset[0]
        $linuxArm64Sha = Get-AssetSha256 $linuxArm64
        if (-not $linuxArm64Sha) {
            throw "GitHub release metadata for $linuxArm64Name is missing a valid SHA-256 digest."
        }
        if ($win386Asset.Count -ne 1) {
            throw "Expected exactly one asset named '$win386Name' in sing-box $latestTag"
        }
        $win386 = $win386Asset[0]
        $win386Sha = Get-AssetSha256 $win386
        if (-not $win386Sha) {
            throw "GitHub release metadata for $win386Name is missing a valid SHA-256 digest."
        }

        if ($UpdateManifest) {
            $newZipPath = Ensure-VerifiedCoreZip `
                -ZipName $amd64Name `
                -DownloadUrl ([string]$amd64.browser_download_url) `
                -ExpectedSize ([long]$amd64.size) `
                -ExpectedSha256 $amd64Sha `
                -CacheDirectory $CacheDir

            Write-Host "==> Verifying sing-box v$latestVer archive, binary version, tags and config compatibility..." -ForegroundColor Cyan
            $verifiedInfo = Test-CoreZipArchive `
                -ZipPath $newZipPath `
                -ExpectedVersion $latestVer `
                -ExpectedArch 'amd64' `
                -ExpectedZipSha256 $amd64Sha `
                -ExpectedExeSha256 '' `
                -AllowedFiles @($manifest.allowed_files) `
                -RequiredFiles @($manifest.required_files) `
                -RequiredTags @($manifest.required_build_tags) `
                -SampleConfigPath $sampleConfig

            $win386ZipPath = Ensure-VerifiedCoreZip `
                -ZipName $win386Name `
                -DownloadUrl ([string]$win386.browser_download_url) `
                -ExpectedSize ([long]$win386.size) `
                -ExpectedSha256 $win386Sha `
                -CacheDirectory $CacheDir
            $verified386Info = Test-CoreZipArchive `
                -ZipPath $win386ZipPath `
                -ExpectedVersion $latestVer `
                -ExpectedArch '386' `
                -ExpectedZipSha256 $win386Sha `
                -ExpectedExeSha256 '' `
                -AllowedFiles @($manifest.allowed_files) `
                -RequiredFiles @($manifest.required_files) `
                -RequiredTags @($manifest.required_build_tags) `
                -SampleConfigPath $sampleConfig

            $nextManifest = [ordered]@{
                version              = $latestVer
                source_repo          = [string]$manifest.source_repo
                license              = [string]$manifest.license
                allowed_files        = @($manifest.allowed_files)
                required_files       = @($manifest.required_files)
                linux_allowed_files  = @($manifest.linux_allowed_files)
                linux_required_files = @($manifest.linux_required_files)
                required_build_tags  = @($manifest.required_build_tags)
                amd64                = [ordered]@{
                    arch           = 'amd64'
                    zip_name       = $amd64Name
                    download_url   = [string]$amd64.browser_download_url
                    zip_size_bytes = [long]$amd64.size
                    zip_sha256     = $amd64Sha
                    exe_sha256     = $verifiedInfo.ExeSha256
                }
                arm64                = [ordered]@{
                    arch           = 'arm64'
                    zip_name       = $arm64Name
                    download_url   = [string]$arm64.browser_download_url
                    zip_size_bytes = [long]$arm64.size
                    zip_sha256     = $arm64Sha
                    exe_sha256     = $null
                }
                windows_386          = [ordered]@{
                    arch           = '386'
                    zip_name       = $win386Name
                    download_url   = [string]$win386.browser_download_url
                    zip_size_bytes = [long]$win386.size
                    zip_sha256     = $win386Sha
                    exe_sha256     = $verified386Info.ExeSha256
                }
                linux_amd64          = [ordered]@{
                    arch           = 'amd64'
                    zip_name       = $linuxAmd64Name
                    download_url   = [string]$linuxAmd64.browser_download_url
                    zip_size_bytes = [long]$linuxAmd64.size
                    zip_sha256     = $linuxAmd64Sha
                    exe_sha256     = $null
                }
                linux_arm64          = [ordered]@{
                    arch           = 'arm64'
                    zip_name       = $linuxArm64Name
                    download_url   = [string]$linuxArm64.browser_download_url
                    zip_size_bytes = [long]$linuxArm64.size
                    zip_sha256     = $linuxArm64Sha
                    exe_sha256     = $null
                }
            }
            $json = ($nextManifest | ConvertTo-Json -Depth 6) + "`n"
            $utf8NoBom = [Text.UTF8Encoding]::new($false)
            [IO.File]::WriteAllText($manifestPath, $json.Replace("`r`n", "`n"), $utf8NoBom)
            $manifest = $nextManifest | ConvertTo-Json -Depth 6 | ConvertFrom-Json
            $updated = $true
            Write-Host "==> Updated core-manifest.json to sing-box v$latestVer (exe sha256: $($verifiedInfo.ExeSha256.Substring(0, 12))...)" -ForegroundColor Green
        } else {
            Write-Warning "Newer sing-box v$latestVer is available (pinned: v$currentVer). Re-run with -UpdateManifest to upgrade."
        }
    } else {
        Write-Host "==> sing-box core is up to date (v$currentVer)" -ForegroundColor Green
        if ($CheckOnly) {
            if ($PassThru) {
                [pscustomobject]@{
                    CurrentVersion  = $currentVer
                    LatestVersion   = $latestVer
                    UpdateAvailable = $false
                    Updated         = $false
                }
            }
            return
        }
    }
}

$selectedEntry = if ($CoreArch -eq '386') { $manifest.windows_386 } else { $manifest.amd64 }
if ($null -eq $selectedEntry) {
    throw "core-manifest.json is missing the windows_386 entry"
}
$zipPath = Ensure-VerifiedCoreZip `
    -ZipName ([string]$selectedEntry.zip_name) `
    -DownloadUrl ([string]$selectedEntry.download_url) `
    -ExpectedSize ([long]$selectedEntry.zip_size_bytes) `
    -ExpectedSha256 ([string]$selectedEntry.zip_sha256) `
    -CacheDirectory $CacheDir

if ($null -eq $verifiedInfo -or $CoreArch -ne 'amd64') {
    $verifiedInfo = Test-CoreZipArchive `
        -ZipPath $zipPath `
        -ExpectedVersion ([string]$manifest.version) `
        -ExpectedArch $CoreArch `
        -ExpectedZipSha256 ([string]$selectedEntry.zip_sha256) `
        -ExpectedExeSha256 ([string]$selectedEntry.exe_sha256) `
        -AllowedFiles @($manifest.allowed_files) `
        -RequiredFiles @($manifest.required_files) `
        -RequiredTags @($manifest.required_build_tags) `
        -SampleConfigPath $sampleConfig
}

if (-not [string]::IsNullOrWhiteSpace($StageDirectory)) {
    $bundledDir = Join-Path $StageDirectory 'bundled'
    New-Item -ItemType Directory -Path $bundledDir -Force | Out-Null
    $stagedZip = Join-Path $bundledDir ([string]$selectedEntry.zip_name)
    Copy-Item -LiteralPath $zipPath -Destination $stagedZip -Force
    $stagedSha = Get-Sha256Lower $stagedZip
    if ($stagedSha -cne ([string]$selectedEntry.zip_sha256)) {
        throw "Staged core ZIP digest mismatch after copy: $stagedZip"
    }

    $noticePath = Join-Path $bundledDir 'THIRD_PARTY_SING_BOX_LICENSE.txt'
    $notice = @"
Third-Party Notice: sing-box

This distribution bundles the unmodified official release archive of sing-box:
- Project: SagerNet/sing-box
- Version: v$($manifest.version) (windows/$CoreArch)
- Archive: $($selectedEntry.zip_name)
- Archive SHA-256: $($selectedEntry.zip_sha256)
- Binary SHA-256 (sing-box.exe): $($verifiedInfo.ExeSha256)
- License: $($manifest.license)
- Corresponding Source Code: $($manifest.source_repo)/tree/v$($manifest.version)
- Official Release Page: $($manifest.source_repo)/releases/tag/v$($manifest.version)

Chengliu invokes sing-box as an independent child process and is not affiliated
with or endorsed by the sing-box authors.

--- Upstream LICENSE (sing-box v$($manifest.version)) ---

$($verifiedInfo.LicenseText.Trim())
"@
    $utf8NoBom = [Text.UTF8Encoding]::new($false)
    [IO.File]::WriteAllText($noticePath, $notice.Replace("`r`n", "`n") + "`n", $utf8NoBom)
    Write-Host "==> Staged bundled core: $stagedZip" -ForegroundColor Green
}

if ($PassThru) {
    [pscustomobject]@{
        Version    = [string]$manifest.version
        ZipName    = [string]$selectedEntry.zip_name
        ZipPath    = $zipPath
        ZipSha256  = [string]$selectedEntry.zip_sha256
        ExeSha256  = $verifiedInfo.ExeSha256
        Updated    = $updated
    }
}
