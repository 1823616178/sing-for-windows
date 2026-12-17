[CmdletBinding()]
param(
    [string]$Version = '',
    [ValidateSet('patch', 'minor', 'major')]
    [string]$Bump = 'patch',
    [string]$Remote = 'github',
    [string]$Notes = '',
    [string]$Formats = 'Desktop',
    [uri]$FeedRoot,
    [switch]$SkipTests,
    [switch]$DryRun,
    [ValidatePattern('^$|^[A-Fa-f0-9]{40}$')]
    [string]$CertificateThumbprint = '',
    [ValidateSet('CurrentUser', 'LocalMachine')]
    [string]$CertificateStore = 'CurrentUser'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/InstallerFormats.ps1"
$selected = @(Get-ChengliuFormats $Formats)
if ($FeedRoot -and 'MSIX' -notin $selected) { throw 'FeedRoot requires MSIX.' }

function Add-PathIfExists([string]$Dir) {
    if ($Dir -and (Test-Path -LiteralPath $Dir)) {
        $parts = $env:PATH -split ';'
        if ($parts -notcontains $Dir) {
            $env:PATH = "$Dir;$env:PATH"
        }
    }
}

Add-PathIfExists (Join-Path $env:USERPROFILE '.cargo\bin')
Add-PathIfExists (Join-Path $env:USERPROFILE '.dotnet\tools')

$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
    $status = (git status --porcelain | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw '无法读取 Git 工作区状态。' }
    if (-not [string]::IsNullOrWhiteSpace($status)) {
        if (!$DryRun) {
            throw "请先提交需要发布的改动并保持工作区干净，再运行打包脚本。`n$status"
        }
        Write-Warning '存在未提交的改动。本次仅预览，正式发布前请先提交。'
    }

    $branch = (git rev-parse --abbrev-ref HEAD).Trim()
    if ($branch -ne 'main') {
        Write-Warning "Releasing from branch '$branch' (not 'main')."
    }

    $cargoPath = Join-Path $root 'Cargo.toml'
    $pubspecPath = Join-Path $root 'apps/client/pubspec.yaml'
    $cargoText = Get-Content -LiteralPath $cargoPath -Raw
    $pubspecText = Get-Content -LiteralPath $pubspecPath -Raw

    if ($cargoText -notmatch '(?ms)(\[workspace\.package\].*?version\s*=\s*")(\d+)\.(\d+)\.(\d+)(")') {
        throw 'Cannot locate [workspace.package] version in Cargo.toml.'
    }
    $curMajor = [int]$Matches[2]
    $curMinor = [int]$Matches[3]
    $curPatch = [int]$Matches[4]
    $currentVer = "$curMajor.$curMinor.$curPatch"

    $curBuild = 1
    if ($pubspecText -match '(?m)^version:\s*\d+\.\d+\.\d+\+(\d+)\s*$') {
        $curBuild = [int]$Matches[1]
    }
    $nextBuild = $curBuild + 1

    if ([string]::IsNullOrWhiteSpace($Version)) {
        switch ($Bump) {
            'major' { $nextVer = "$($curMajor + 1).0.0" }
            'minor' { $nextVer = "$curMajor.$($curMinor + 1).0" }
            default { $nextVer = "$curMajor.$curMinor.$($curPatch + 1)" }
        }
    } else {
        $nextVer = $Version.Trim().TrimStart('v', 'V')
        if ($nextVer -notmatch '^\d+\.\d+\.\d+$') {
            throw "Invalid semantic version '$Version'. Expected X.Y.Z (e.g. 0.2.1)."
        }
    }

    if ([version]$nextVer -le [version]$currentVer -or ([version]$nextVer).ToString(3) -cne $nextVer) {
        throw "请输入高于 $currentVer 的新版本号，格式为 X.Y.Z。"
    }
    $tag = "v$nextVer"
    $existingTag = (git tag -l $tag | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw '无法查询本地 Git 标签。' }
    if ($existingTag -eq $tag) {
        throw "Git tag '$tag' already exists."
    }

    Write-Host "==> Preparing release $tag (current: v$currentVer, pubspec build: +$nextBuild)" -ForegroundColor Cyan
    if ($DryRun) {
        Write-Host "[DryRun] $currentVer -> $nextVer (+$nextBuild) | $branch -> $Remote | $tag"
        Write-Host "计划执行版本同步、测试、所选格式打包与助手校验、提交、推送、发布和 GitHub latest 核验。"
        Write-Host "预计生成 $($selected -join '、') 和 SHA256SUMS.txt。本次未修改或发布任何文件。"
        return
    }

    if ('MSIX' -in $selected) {
        Test-ChengliuMsixSigning $CertificateThumbprint $CertificateStore $FeedRoot
    }
    $remoteUrl = git remote get-url --push $Remote
    if ($LASTEXITCODE -ne 0 -or $remoteUrl -notmatch '^(https://github\.com/|git@github\.com:)1823616178/sing-for-windows(?:\.git)?/?$') {
        throw 'Select the GitHub remote for 1823616178/sing-for-windows with -Remote.'
    }
    $remoteTag = git ls-remote --tags --refs $Remote "refs/tags/$tag"
    if ($LASTEXITCODE -ne 0) { throw "无法查询远端 $Remote 的版本标签。" }
    if ($remoteTag) { throw "远端已存在 $tag，请使用新版本号。" }

    # 1. Bump Cargo.toml and pubspec.yaml, and sync Cargo.lock workspace version.
    $utf8NoBom = [Text.UTF8Encoding]::new($false)
    $updatedCargo = [regex]::Replace(
        $cargoText,
        '(?ms)(\[workspace\.package\].*?version\s*=\s*")\d+\.\d+\.\d+(")',
        { param($m) "$($m.Groups[1].Value)$nextVer$($m.Groups[2].Value)" },
        1
    )
    [IO.File]::WriteAllText($cargoPath, $updatedCargo, $utf8NoBom)

    $updatedPubspec = [regex]::Replace(
        $pubspecText,
        '(?m)^(version:\s*)\d+\.\d+\.\d+(\+\d+)?(\r?)$',
        { param($m) "$($m.Groups[1].Value)$nextVer+$nextBuild$($m.Groups[3].Value)" },
        1
    )
    [IO.File]::WriteAllText($pubspecPath, $updatedPubspec, $utf8NoBom)

    & cargo update --workspace --offline
    if ($LASTEXITCODE -ne 0) { throw 'Failed to synchronize Cargo.lock with new workspace version.' }

    # 2. Run full verification suite before committing.
    if (-not $SkipTests) {
        Write-Host '==> Running Rust clippy and tests...' -ForegroundColor Cyan
        & cargo clippy --workspace --locked --all-targets -- -D warnings
        if ($LASTEXITCODE -ne 0) { throw 'cargo clippy failed.' }
        & cargo test --workspace --lib --locked
        if ($LASTEXITCODE -ne 0) { throw 'cargo lib tests failed.' }
        & cargo test --locked --test update --test m1_acceptance --test session_regression --test portal --test proxy_modes
        if ($LASTEXITCODE -ne 0) { throw 'cargo integration tests failed.' }

        Write-Host '==> Running Flutter analyze and tests...' -ForegroundColor Cyan
        Push-Location (Join-Path $root 'apps/client')
        try {
            & flutter analyze --no-pub
            if ($LASTEXITCODE -ne 0) { throw 'flutter analyze failed.' }
            & flutter test --no-pub
            if ($LASTEXITCODE -ne 0) { throw 'flutter test failed.' }
        } finally {
            Pop-Location
        }
    }

    # 3. Build Release & MSI installer BEFORE creating commit/tag so build failures never pollute git history.
    Write-Host "==> Building Windows installers for $tag..." -ForegroundColor Cyan
    $buildArgs = @('-NoProfile', '-File', (Join-Path $PSScriptRoot 'Build-MsiInstaller.ps1'), '-Version', $nextVer, '-InstallWix')
    $buildArgs += @('-Formats', ($selected -join ','), '-InstallTools')
    if ($FeedRoot) { $buildArgs += @('-FeedRoot', $FeedRoot.AbsoluteUri) }
    $buildArgs += @('-CertificateStore', $CertificateStore)
    if ($CertificateThumbprint) {
        $buildArgs += @('-CertificateThumbprint', $CertificateThumbprint)
    }
    & pwsh @buildArgs
    if ($LASTEXITCODE -ne 0) { throw 'Windows installer build failed.' }

    $releaseFiles = @(Get-ChengliuReleaseFiles -Directory "$root/dist" -Version $nextVer)

    # 4. Commit version bump & create tag.
    git add Cargo.toml Cargo.lock apps/client/pubspec.yaml
    if ($LASTEXITCODE -ne 0) { throw 'git add failed.' }
    git commit -m "chore(release): $tag"
    if ($LASTEXITCODE -ne 0) { throw 'git commit failed.' }

    git tag -a $tag -m "Release $tag"
    if ($LASTEXITCODE -ne 0) { throw 'git tag failed.' }

    # 5. Push branch and tag (--no-verify avoids double MSI build by pre-push hook).
    Write-Host "==> Pushing $branch and $tag to $Remote..." -ForegroundColor Cyan
    git push --atomic --no-verify $Remote $branch $tag
    if ($LASTEXITCODE -ne 0) { throw 'git push failed.' }

    # 6. Publish every verified installer and the checksum list.
    & "$PSScriptRoot/Publish-GitHubRelease.ps1" -Tag $tag -Body $Notes

    Write-Host "==> Release $tag completed successfully!" -ForegroundColor Green
    $releaseFiles | ForEach-Object { Write-Host "    $_" }
} finally {
    Pop-Location
}
