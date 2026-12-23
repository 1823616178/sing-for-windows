[CmdletBinding()]
param(
    [string]$Version = '',
    [ValidateSet('patch', 'minor', 'major')]
    [string]$Bump = 'patch',
    [string]$Remote = 'github',
    [string]$Notes = '',
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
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
    if ($branch -eq 'HEAD') { throw 'Check out a branch before releasing.' }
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

    if ($pubspecText -notmatch '(?m)^version:\s*(\d+\.\d+\.\d+)\+(\d+)\s*$' -or $Matches[1] -cne $currentVer) {
        throw "Flutter version must match $currentVer and have a build number."
    }
    $curBuild = [int]$Matches[2]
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
        Write-Host '本地只同步版本和推送分支、标签。GitHub Actions 负责测试、构建 Windows x64 三种格式、Linux TUI 和 Android，校验后统一发布。'
        return
    }
    $remoteUrl = git remote get-url --push $Remote
    if ($LASTEXITCODE -ne 0 -or $remoteUrl -notmatch '^(https://github\.com/|git@github\.com:)1823616178/sing-for-windows(?:\.git)?/?$') {
        throw 'Select the GitHub remote for 1823616178/sing-for-windows with -Remote.'
    }
    $remoteTag = git ls-remote --tags --refs $Remote "refs/tags/$tag"
    if ($LASTEXITCODE -ne 0) { throw "无法查询远端 $Remote 的版本标签。" }
    if ($remoteTag) { throw "远端已存在 $tag，请使用新版本号。" }

    $cargo = Get-Command cargo -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $cargoExe = if ($cargo) { $cargo.Source } else { Join-Path $HOME '.cargo/bin/cargo.exe' }
    if (!(Test-Path -LiteralPath $cargoExe -PathType Leaf)) { throw 'Install Cargo to synchronize Cargo.lock.' }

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

    & $cargoExe update --workspace --offline
    if ($LASTEXITCODE -ne 0) { throw 'Failed to synchronize Cargo.lock with new workspace version.' }

    & $cargoExe metadata --format-version 1 --no-deps --locked --offline | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Cargo.lock validation failed.' }

    git add -- Cargo.toml Cargo.lock apps/client/pubspec.yaml
    if ($LASTEXITCODE -ne 0) { throw 'git add failed.' }
    git commit -m "chore(release): $tag"
    if ($LASTEXITCODE -ne 0) { throw 'git commit failed.' }

    $tagArgs = @('tag', '-a', $tag, '-m', "Release $tag")
    if ($Notes.Trim()) { $tagArgs += @('-m', $Notes) }
    & git @tagArgs
    if ($LASTEXITCODE -ne 0) { throw 'git tag failed.' }

    git push --atomic $Remote "refs/heads/$branch" "refs/tags/$tag"
    if ($LASTEXITCODE -ne 0) { throw 'git push failed.' }
    Write-Host "已推送 $tag。构建、发布和 latest 核验进度见 GitHub Actions。"
    Write-Host "https://github.com/1823616178/sing-for-windows/actions/workflows/release.yml"
} finally {
    Pop-Location
}
