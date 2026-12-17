[CmdletBinding(PositionalBinding = $false)]
param(
    [string]$Tag = '',
    [string]$RepoSlug = '',
    [string]$ApiEndpoint = '',
    [string]$Token = '',
    [string]$Title = '',
    [string]$Body = '',
    [string]$TargetCommitish = '',
    [string[]]$Files = @(),
    [switch]$Prerelease
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Get-CnbTokenFromGitCredential([string]$HostName = 'cnb.cool') {
    try {
        $psi = [System.Diagnostics.ProcessStartInfo]::new('git', 'credential fill')
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $proc = [System.Diagnostics.Process]::Start($psi)
        $proc.StandardInput.Write("protocol=https`nhost=$HostName`n`n")
        $proc.StandardInput.Close()
        $stdout = $proc.StandardOutput.ReadToEnd()
        $proc.WaitForExit(5000) | Out-Null
        if ($proc.ExitCode -eq 0) {
            foreach ($line in ($stdout -split "`r?`n")) {
                if ($line -match '^password=(.+)$') {
                    return $Matches[1].Trim()
                }
            }
        }
    } catch {
        # Fall back to explicit token error below.
    }
    return ''
}

if ([string]::IsNullOrWhiteSpace($Token)) { $Token = $env:CNB_TOKEN }
if ([string]::IsNullOrWhiteSpace($Token)) { $Token = Get-CnbTokenFromGitCredential }
if ([string]::IsNullOrWhiteSpace($Token)) {
    throw 'Missing CNB_TOKEN. Pass -Token, set $env:CNB_TOKEN, or store https://cnb.cool credentials in Git Credential Manager.'
}

if ([string]::IsNullOrWhiteSpace($ApiEndpoint)) {
    $ApiEndpoint = if ($env:CNB_API_ENDPOINT) { $env:CNB_API_ENDPOINT } else { 'https://api.cnb.cool' }
}
$ApiEndpoint = $ApiEndpoint.TrimEnd('/')

if ([string]::IsNullOrWhiteSpace($RepoSlug)) {
    $RepoSlug = if ($env:CNB_REPO_SLUG) { $env:CNB_REPO_SLUG } else { 'kakusun/sing-box-windows' }
}
$RepoSlug = $RepoSlug.Trim('/')

if ([string]::IsNullOrWhiteSpace($Tag)) {
    $Tag = if ($env:CNB_TAG) { $env:CNB_TAG } elseif ($env:CNB_BRANCH) { $env:CNB_BRANCH } else { '' }
}
if ([string]::IsNullOrWhiteSpace($Tag)) {
    throw 'Missing release tag. Pass -Tag (e.g. v0.2.0) or run from a CNB tag_push pipeline.'
}

if ([string]::IsNullOrWhiteSpace($TargetCommitish)) {
    $TargetCommitish = if ($env:CNB_COMMIT) { $env:CNB_COMMIT } else { 'main' }
}

if ([string]::IsNullOrWhiteSpace($Title)) {
    $Title = "澄流 $Tag"
}

if (!$Files) {
    . "$PSScriptRoot/InstallerFormats.ps1"
    $Files = @(Get-ChengliuReleaseFiles -Directory "$PSScriptRoot/../dist" -Version $Tag.TrimStart('v','V'))
}
$resolvedFiles = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
foreach ($rawPattern in $Files) {
    foreach ($pattern in ($rawPattern -split ',')) {
        $p = $pattern.Trim()
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        $matched = @(Get-Item -Path $p -ErrorAction SilentlyContinue)
        foreach ($item in $matched) {
            if (-not $item.PSIsContainer) {
                $resolvedFiles.Add($item)
            }
        }
    }
}
if ($resolvedFiles.Count -eq 0) {
    throw "No release files matched: $($Files -join ', ')"
}

if ([string]::IsNullOrWhiteSpace($Body)) {
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("## 澄流 Windows x64 安装包 ($Tag)")
    $lines.Add('')
    $lines.Add('### 交付文件与 SHA-256 校验')
    foreach ($f in $resolvedFiles) {
        $hash = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        $mb = [Math]::Round($f.Length / 1MB, 2)
        $lines.Add("- ``$($f.Name)`` ($mb MB) — SHA-256: ``$hash``")
    }
    $lines.Add('')
    $lines.Add('> 同一版本选择一种安装方式即可。桌面版通过 MSI 升级，MSIX 用户请沿用原安装源。')
    $Body = $lines -join "`n"
}

$headers = @{
    'Authorization' = "Bearer $Token"
    'Accept'        = 'application/vnd.cnb.api+json'
}
$jsonHeaders = @{
    'Authorization' = "Bearer $Token"
    'Accept'        = 'application/vnd.cnb.api+json'
    'Content-Type'  = 'application/json; charset=utf-8'
}

$encodedTag = [Uri]::EscapeDataString($Tag)
$release = $null

Write-Host "==> Checking existing CNB release for tag '$Tag' on $RepoSlug..." -ForegroundColor Cyan
try {
    $release = Invoke-RestMethod `
        -Method Get `
        -Uri "$ApiEndpoint/$RepoSlug/-/releases/tags/$encodedTag" `
        -Headers $headers
    Write-Host "==> Found existing release id=$($release.id)"
} catch {
    $statusCode = $null
    if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
        $statusCode = [int]$_.Exception.Response.StatusCode
    }
    if ($statusCode -ne 404) {
        throw "Failed to query CNB release for '$Tag': $($_.Exception.Message)"
    }
}

if (-not $release) {
    Write-Host "==> Creating CNB release '$Tag'..."
    $createPayload = @{
        tag_name         = $Tag
        target_commitish = $TargetCommitish
        name             = $Title
        body             = $Body
        draft            = $false
        prerelease       = [bool]$Prerelease
        make_latest      = if ($Prerelease) { 'false' } else { 'true' }
    } | ConvertTo-Json -Depth 4

    $createBytes = [Text.Encoding]::UTF8.GetBytes($createPayload)
    $release = Invoke-RestMethod `
        -Method Post `
        -Uri "$ApiEndpoint/$RepoSlug/-/releases" `
        -Headers $jsonHeaders `
        -Body $createBytes
    Write-Host "==> Created release id=$($release.id)"
}

$releaseId = [string]$release.id
if ([string]::IsNullOrWhiteSpace($releaseId)) {
    throw 'CNB release response did not contain a valid release id.'
}

foreach ($file in $resolvedFiles) {
    Write-Host "==> Uploading asset $($file.Name) ($($file.Length) bytes)..." -ForegroundColor Cyan
    $reqPayload = @{
        asset_name = $file.Name
        overwrite  = $true
        size       = [int64]$file.Length
        ttl        = 0
    } | ConvertTo-Json -Depth 4
    $reqBytes = [Text.Encoding]::UTF8.GetBytes($reqPayload)

    $uploadMeta = Invoke-RestMethod `
        -Method Post `
        -Uri "$ApiEndpoint/$RepoSlug/-/releases/$releaseId/asset-upload-url" `
        -Headers $jsonHeaders `
        -Body $reqBytes

    if (-not $uploadMeta.upload_url -or -not $uploadMeta.verify_url) {
        throw "CNB asset-upload-url response missing upload_url or verify_url for $($file.Name)."
    }

    # Step 2: Upload raw binary via PUT to pre-signed URL (no Authorization header).
    Invoke-RestMethod `
        -Method Put `
        -Uri $uploadMeta.upload_url `
        -InFile $file.FullName `
        -ContentType 'application/octet-stream' | Out-Null

    # Step 3: Confirm upload permanently (ttl=0) with Bearer token.
    $verifyUrl = [string]$uploadMeta.verify_url
    if ($verifyUrl -notmatch '[\?&]ttl=') {
        $sep = if ($verifyUrl.Contains('?')) { '&' } else { '?' }
        $verifyUrl = "${verifyUrl}${sep}ttl=0"
    }
    Invoke-RestMethod `
        -Method Post `
        -Uri $verifyUrl `
        -Headers $headers | Out-Null

    Write-Host "    Uploaded & verified: $($file.Name)" -ForegroundColor Green
}

Write-Host "==> Release published: https://cnb.cool/$RepoSlug/-/releases/tag/$Tag" -ForegroundColor Green
