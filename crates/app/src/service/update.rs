use super::*;
use chengliu_contract::{AppUpdateInfo, UpdateCheckStatus, DEFAULT_RELEASE_PAGE_URL};
use chengliu_domain::validate_url_syntax;
use futures_util::StreamExt;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::cmp::Ordering;
use std::fs::File;
use std::io::{Read, Write};
use std::path::Path;
use std::time::Duration;
use url::Url;

pub const DEFAULT_UPDATE_REPO_URL: &str = "https://api.github.com/repos/1823616178/sing-for-windows";
const UPDATE_CHECK_TIMEOUT: Duration = Duration::from_secs(15);
const UPDATE_DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(300);
const MAX_RELEASE_JSON_BYTES: usize = 2 * 1024 * 1024;
const MAX_CHECKSUMS_BYTES: usize = 256 * 1024;
const MAX_INSTALLER_BYTES: u64 = 256 * 1024 * 1024;
const MAX_RELEASE_NOTES_CHARS: usize = 4000;
const MSI_OLE_MAGIC: [u8; 8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1];
const PROGRESS_EMIT_STEP_BYTES: u64 = 128 * 1024;

#[derive(Debug, Clone, Deserialize)]
struct ReleasePayload {
    #[serde(default)]
    tag_name: String,
    #[serde(default)]
    name: String,
    #[serde(default)]
    body: String,
    #[serde(default)]
    draft: bool,
    #[serde(default)]
    prerelease: bool,
    #[serde(default)]
    published_at: String,
    #[serde(default)]
    html_url: Option<String>,
    #[serde(default)]
    assets: Vec<ReleaseAssetPayload>,
}

#[derive(Debug, Clone, Deserialize)]
struct ReleaseAssetPayload {
    #[serde(default)]
    name: String,
    #[serde(default)]
    path: Option<String>,
    #[serde(default)]
    size: u64,
    #[serde(default)]
    digest: Option<String>,
    #[serde(default)]
    browser_download_url: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct AppVersion {
    pub numbers: Vec<u64>,
    pub prerelease: Option<String>,
}

impl AppVersion {
    pub(crate) fn parse(raw: &str) -> Option<Self> {
        let trimmed = raw.trim();
        let without_v = trimmed
            .strip_prefix('v')
            .or_else(|| trimmed.strip_prefix('V'))
            .unwrap_or(trimmed);
        // Strip build metadata (`+2`) if present.
        let without_build = without_v.split('+').next().unwrap_or(without_v);
        let (core, prerelease) = match without_build.split_once('-') {
            Some((c, pre)) if !pre.trim().is_empty() => (c, Some(pre.trim().to_ascii_lowercase())),
            Some((c, _)) => (c, None),
            None => (without_build, None),
        };
        if core.is_empty() {
            return None;
        }
        let mut numbers = Vec::new();
        for part in core.split('.') {
            if part.is_empty() || !part.chars().all(|c| c.is_ascii_digit()) {
                return None;
            }
            numbers.push(part.parse::<u64>().ok()?);
        }
        if numbers.is_empty() {
            return None;
        }
        Some(Self {
            numbers,
            prerelease,
        })
    }

    pub(crate) fn canonical(&self) -> String {
        let base = self
            .numbers
            .iter()
            .map(ToString::to_string)
            .collect::<Vec<_>>()
            .join(".");
        match &self.prerelease {
            Some(pre) => format!("{base}-{pre}"),
            None => base,
        }
    }
}

impl Ord for AppVersion {
    fn cmp(&self, other: &Self) -> Ordering {
        let max_len = self.numbers.len().max(other.numbers.len());
        for i in 0..max_len {
            let a = *self.numbers.get(i).unwrap_or(&0);
            let b = *other.numbers.get(i).unwrap_or(&0);
            match a.cmp(&b) {
                Ordering::Equal => continue,
                ord => return ord,
            }
        }
        match (&self.prerelease, &other.prerelease) {
            (None, None) => Ordering::Equal,
            (None, Some(_)) => Ordering::Greater,
            (Some(_), None) => Ordering::Less,
            (Some(a), Some(b)) => compare_prerelease(a, b),
        }
    }
}

impl PartialOrd for AppVersion {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

fn compare_prerelease(a: &str, b: &str) -> Ordering {
    let mut ai = a.split('.');
    let mut bi = b.split('.');
    loop {
        match (ai.next(), bi.next()) {
            (None, None) => return Ordering::Equal,
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(pa), Some(pb)) => {
                let ord = match (pa.parse::<u64>(), pb.parse::<u64>()) {
                    (Ok(na), Ok(nb)) => na.cmp(&nb),
                    (Ok(_), Err(_)) => Ordering::Less,
                    (Err(_), Ok(_)) => Ordering::Greater,
                    (Err(_), Err(_)) => pa.cmp(pb),
                };
                if ord != Ordering::Equal {
                    return ord;
                }
            }
        }
    }
}

fn arch_key_for(target_arch: &str) -> &'static str {
    match target_arch {
        "aarch64" | "arm64" => "arm64",
        "x86" | "i686" => "x86",
        _ => "x64",
    }
}

fn filename_arch_tokens(name: &str) -> Vec<String> {
    name.to_ascii_lowercase()
        .replace("x86_64", "x64")
        .replace("amd64", "x64")
        .replace("aarch64", "arm64")
        .replace("i686", "x86")
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
        .collect()
}

fn is_valid_sha256_hex(raw: &str) -> bool {
    raw.len() == 64 && raw.bytes().all(|b| b.is_ascii_hexdigit())
}

fn sanitize_asset_filename(name: &str) -> Option<String> {
    let trimmed = name.trim();
    if trimmed.is_empty()
        || trimmed.contains('/')
        || trimmed.contains('\\')
        || trimmed.contains("..")
        || !trimmed.to_ascii_lowercase().ends_with(".msi")
    {
        return None;
    }
    let clean: String = trimmed
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_'))
        .collect();
    if clean == trimmed && clean.len() > 4 {
        Some(clean)
    } else {
        None
    }
}

fn resolve_asset_download_url(repo_base: &str, asset: &ReleaseAssetPayload) -> Option<String> {
    if let Some(url) = asset
        .browser_download_url
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return Some(url.to_string());
    }
    let path = asset.path.as_deref()?.trim();
    if path.is_empty() {
        return None;
    }
    let parsed = Url::parse(repo_base).ok()?;
    let origin = parsed.origin().ascii_serialization();
    if path.starts_with('/') {
        Some(format!("{origin}{path}"))
    } else {
        Some(format!("{origin}/{path}"))
    }
}

fn select_msi_asset(assets: &[ReleaseAssetPayload]) -> Option<&ReleaseAssetPayload> {
    select_msi_asset_for_arch(assets, std::env::consts::ARCH)
}

fn select_msi_asset_for_arch<'a>(
    assets: &'a [ReleaseAssetPayload],
    target_arch: &str,
) -> Option<&'a ReleaseAssetPayload> {
    let msis: Vec<(&ReleaseAssetPayload, Vec<String>)> = assets
        .iter()
        .filter(|a| a.name.to_ascii_lowercase().ends_with(".msi"))
        .map(|a| (a, filename_arch_tokens(&a.name)))
        .collect();
    if msis.is_empty() {
        return None;
    }
    let key = arch_key_for(target_arch);
    // 1. Exact architecture token match (preferring Chengliu-* prefix).
    if let Some((best, _)) = msis
        .iter()
        .filter(|(_, tokens)| tokens.iter().any(|t| t == key))
        .min_by_key(|(a, _)| {
            let lower = a.name.to_ascii_lowercase();
            (usize::from(!lower.starts_with("chengliu")), lower.len())
        })
    {
        return Some(*best);
    }
    // 2. Neutral .msi without any conflicting architecture token.
    msis.into_iter()
        .find(|(_, tokens)| {
            !tokens
                .iter()
                .any(|t| matches!(t.as_str(), "x64" | "arm64" | "x86"))
        })
        .map(|(a, _)| a)
}

fn find_checksums_asset(assets: &[ReleaseAssetPayload]) -> Option<&ReleaseAssetPayload> {
    assets.iter().find(|a| {
        let lower = a.name.to_ascii_lowercase();
        lower == "sha256sums.txt" || lower == "sha256sums" || lower.ends_with(".sha256")
    })
}

fn parse_sha256_for_asset(content: &str, asset_name: &str) -> Option<String> {
    let target = asset_name.trim().to_ascii_lowercase();
    for line in content.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let mut parts = trimmed.split_whitespace();
        let hash = parts.next()?;
        let rest = parts.next().unwrap_or("");
        let fname = rest
            .trim_start_matches('*')
            .rsplit(['/', '\\'])
            .next()
            .unwrap_or("")
            .to_ascii_lowercase();
        if is_valid_sha256_hex(hash) && (fname == target || (fname.is_empty() && content.lines().count() == 1)) {
            return Some(hash.to_ascii_lowercase());
        }
    }
    None
}

fn pick_best_release(releases: Vec<ReleasePayload>) -> Option<ReleasePayload> {
    let mut best: Option<(AppVersion, ReleasePayload)> = None;
    for rel in releases {
        if rel.draft || rel.prerelease {
            continue;
        }
        let Some(ver) = AppVersion::parse(&rel.tag_name) else {
            continue;
        };
        if best
            .as_ref()
            .is_none_or(|(best_ver, _)| ver > *best_ver)
        {
            best = Some((ver, rel));
        }
    }
    best.map(|(_, rel)| rel)
}

fn sanitize_release_notes(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let clean: String = trimmed
        .chars()
        .filter(|c| !c.is_control() || matches!(c, '\n' | '\r' | '\t'))
        .take(MAX_RELEASE_NOTES_CHARS)
        .collect();
    if trimmed.chars().count() > MAX_RELEASE_NOTES_CHARS {
        Some(format!("{clean}\n…"))
    } else {
        Some(clean)
    }
}

fn supports_msi_update_channel() -> bool {
    #[cfg(windows)]
    {
        chengliu_windows_runtime::supports_msi_update()
    }
    #[cfg(not(windows))]
    {
        false
    }
}

fn require_msi_channel(allowed: bool) -> Result<(), AppError> {
    if allowed {
        Ok(())
    } else {
        Err(AppError::new(
            ErrorCode::UpdateLaunchFailed,
            ErrorStage::Update,
            "当前安装方式不支持 MSI 升级，请通过原安装源更新",
        ))
    }
}

fn verify_file_is_msi(path: &Path) -> Result<(), AppError> {
    let mut f = File::open(path).map_err(|_| {
        AppError::new(
            ErrorCode::UpdateIntegrityFailed,
            ErrorStage::Update,
            "无法读取已下载的安装包文件",
        )
    })?;
    let mut header = [0u8; 8];
    let n = f.read(&mut header).map_err(|_| {
        AppError::new(
            ErrorCode::UpdateIntegrityFailed,
            ErrorStage::Update,
            "读取安装包文件头失败",
        )
    })?;
    if n < 8 || header != MSI_OLE_MAGIC {
        return Err(AppError::new(
            ErrorCode::UpdateIntegrityFailed,
            ErrorStage::Update,
            "下载的文件不是有效的 Windows MSI 安装包，已拒绝",
        ));
    }
    Ok(())
}

fn require_release_sha256(info: &AppUpdateInfo) -> Result<String, AppError> {
    info.asset_sha256
        .as_deref()
        .filter(|hash| is_valid_sha256_hex(hash))
        .map(str::to_ascii_lowercase)
        .ok_or_else(|| {
            AppError::new(
                ErrorCode::UpdateIntegrityFailed,
                ErrorStage::Update,
                "发布元数据缺少有效的 SHA-256，已拒绝下载或安装更新",
            )
        })
}

fn compute_sha256_file(path: &Path) -> Result<String, AppError> {
    let mut f = File::open(path).map_err(|_| {
        AppError::new(
            ErrorCode::UpdateIntegrityFailed,
            ErrorStage::Update,
            "无法打开安装包进行摘要复核",
        )
    })?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = f.read(&mut buf).map_err(|_| {
            AppError::new(
                ErrorCode::UpdateIntegrityFailed,
                ErrorStage::Update,
                "计算安装包摘要时读取失败",
            )
        })?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hex::encode(hasher.finalize()))
}

impl AppService {
    pub(super) fn current_app_version(&self) -> String {
        self.cfg
            .current_app_version_override
            .clone()
            .unwrap_or_else(|| env!("CARGO_PKG_VERSION").to_string())
    }

    pub(super) fn update_repo_base_url(&self) -> String {
        self.cfg
            .update_repo_url
            .as_deref()
            .unwrap_or(DEFAULT_UPDATE_REPO_URL)
            .trim_end_matches('/')
            .to_string()
    }

    pub(super) fn default_release_page_url(&self) -> String {
        DEFAULT_RELEASE_PAGE_URL.to_string()
    }

    fn build_update_client(&self, timeout: Duration) -> Result<reqwest::Client, AppError> {
        let mut builder = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::limited(5))
            .connect_timeout(UPDATE_CHECK_TIMEOUT)
            .timeout(timeout)
            .user_agent(format!("Chengliu/{}", self.current_app_version()));
        if !self.cfg.allow_loopback_urls_for_tests {
            builder = builder.https_only(true);
        }
        builder.build().map_err(|_| {
            AppError::new(
                ErrorCode::Internal,
                ErrorStage::Update,
                "无法初始化更新检查客户端",
            )
        })
    }

    fn validate_update_url(&self, raw_url: &str) -> Result<String, AppError> {
        let validated = validate_url_syntax(
            raw_url,
            ErrorStage::Update,
            None,
            self.cfg.allow_loopback_urls_for_tests,
        )?;
        if validated.is_http && !self.cfg.allow_loopback_urls_for_tests {
            return Err(AppError::new(
                ErrorCode::UrlHttpsDowngrade,
                ErrorStage::Update,
                "应用更新仅允许通过 HTTPS 地址访问",
            ));
        }
        Ok(validated.normalized)
    }

    /// Query GitHub Releases (`/releases/latest`, falling back to `/releases` when empty)
    /// and update `AppSnapshot.app_update`.
    pub async fn check_app_update(&self) -> Result<AppUpdateInfo, AppError> {
        let current_raw = self.current_app_version();
        let current_ver = AppVersion::parse(&current_raw).ok_or_else(|| {
            AppError::new(
                ErrorCode::Internal,
                ErrorStage::Update,
                "当前客户端版本号格式无效",
            )
        })?;
        let repo_base = self.update_repo_base_url();
        let releases_page = self.default_release_page_url();
        let latest_url = self.validate_update_url(&format!("{repo_base}/releases/latest"))?;
        let list_url = self.validate_update_url(&format!("{repo_base}/releases"))?;

        let client = self.build_update_client(UPDATE_CHECK_TIMEOUT)?;
        let checked_at_ms = Utc::now().timestamp_millis();

        let fetched = self.fetch_latest_release(&client, &latest_url, &list_url).await;
        let release_opt = match fetched {
            Ok(opt) => opt,
            Err(err) => {
                let info = AppUpdateInfo {
                    current_version: current_raw,
                    status: UpdateCheckStatus::Error,
                    checked_at_ms: Some(checked_at_ms),
                    latest_version: None,
                    release_tag: None,
                    release_name: None,
                    release_notes: None,
                    published_at: None,
                    release_page_url: releases_page,
                    asset_name: None,
                    asset_download_url: None,
                    asset_size_bytes: None,
                    asset_sha256: None,
                    downloaded_path: None,
                    message: Some(err.user_message.clone()),
                };
                self.store_update_info(info);
                self.push_log(LogLevel::Warn, Diagnostic::UpdateCheckFailed(err.code));
                return Err(err);
            }
        };

        let Some(release) = release_opt else {
            let info = AppUpdateInfo {
                current_version: current_raw,
                status: UpdateCheckStatus::UpToDate,
                checked_at_ms: Some(checked_at_ms),
                latest_version: None,
                release_tag: None,
                release_name: None,
                release_notes: None,
                published_at: None,
                release_page_url: releases_page,
                asset_name: None,
                asset_download_url: None,
                asset_size_bytes: None,
                asset_sha256: None,
                downloaded_path: None,
                message: Some("当前已是最新版本（仓库尚无公开发布包）".to_string()),
            };
            self.store_update_info(info.clone());
            self.push_log(LogLevel::Info, "检查更新完成，当前已是最新版本");
            return Ok(info);
        };

        let Some(latest_ver) = AppVersion::parse(&release.tag_name) else {
            let err = AppError::new(
                ErrorCode::UpdateCheckFailed,
                ErrorStage::Update,
                "远端发布标签不是可识别的版本号",
            )
            .retryable(true);
            let info = AppUpdateInfo {
                current_version: current_raw,
                status: UpdateCheckStatus::Error,
                checked_at_ms: Some(checked_at_ms),
                latest_version: None,
                release_tag: Some(release.tag_name),
                release_name: None,
                release_notes: None,
                published_at: None,
                release_page_url: releases_page,
                asset_name: None,
                asset_download_url: None,
                asset_size_bytes: None,
                asset_sha256: None,
                downloaded_path: None,
                message: Some(err.user_message.clone()),
            };
            self.store_update_info(info);
            return Err(err);
        };

        let tag_page_url = release
            .html_url
            .filter(|u| !u.trim().is_empty())
            .unwrap_or_else(|| format!("{releases_page}/tag/{}", release.tag_name));
        let release_page_url = self
            .validate_update_url(&tag_page_url)
            .unwrap_or(releases_page);

        let latest_canonical = latest_ver.canonical();
        let has_update = latest_ver > current_ver;

        let allow_msi = supports_msi_update_channel();
        let selected_msi = if allow_msi { select_msi_asset(&release.assets) } else { None };
        let asset_name = selected_msi.and_then(|a| sanitize_asset_filename(&a.name));
        let asset_download_url = selected_msi
            .and_then(|a| resolve_asset_download_url(&repo_base, a))
            .and_then(|u| self.validate_update_url(&u).ok());
        let asset_size_bytes = selected_msi.and_then(|a| (a.size > 0).then_some(a.size));

        let mut asset_sha256 = selected_msi
            .and_then(|asset| asset.digest.as_deref())
            .and_then(|digest| digest.strip_prefix("sha256:"))
            .filter(|hash| is_valid_sha256_hex(hash))
            .map(str::to_ascii_lowercase);

        // Older GitHub releases may only provide a SHA256SUMS.txt asset.
        if has_update && asset_sha256.is_none() {
            if let (Some(target_name), Some(sum_asset)) =
                (asset_name.as_deref(), find_checksums_asset(&release.assets))
            {
                if let Some(sum_url) = resolve_asset_download_url(&repo_base, sum_asset)
                    .and_then(|u| self.validate_update_url(&u).ok())
                {
                    if let Ok(text) = self.fetch_small_text(&client, &sum_url, MAX_CHECKSUMS_BYTES).await {
                        asset_sha256 = parse_sha256_for_asset(&text, target_name);
                    }
                }
            }
        }

        // Preserve already-downloaded & still-valid installer for this exact version if present.
        let mut status = if has_update {
            UpdateCheckStatus::UpdateAvailable
        } else {
            UpdateCheckStatus::UpToDate
        };
        let mut downloaded_path = None;
        if has_update {
            if let Some(ref fname) = asset_name {
                let candidate = self.store.updates_dir().join(fname);
                if candidate.is_file() && verify_file_is_msi(&candidate).is_ok() {
                    let hash_ok = match asset_sha256.as_deref() {
                        Some(expected) => compute_sha256_file(&candidate)
                            .map(|actual| actual.eq_ignore_ascii_case(expected))
                            .unwrap_or(false),
                        None => false,
                    };
                    if hash_ok {
                        status = UpdateCheckStatus::Downloaded;
                        downloaded_path = Some(candidate.to_string_lossy().into_owned());
                    }
                }
            }
        }

        let message = match status {
            UpdateCheckStatus::Downloaded => {
                Some(format!("新版本 v{latest_canonical} 安装包已下载完成，点击即可安装"))
            }
            UpdateCheckStatus::UpdateAvailable => {
                if !allow_msi {
                    Some(format!("发现新版本 v{latest_canonical}。请点击「手动更新」，下载与当前版本相同格式的文件"))
                } else if asset_sha256.is_none() {
                    Some(format!(
                        "发现新版本 v{latest_canonical}，但缺少安全校验信息（SHA-256），已暂停自动下载"
                    ))
                } else if asset_download_url.is_some() {
                    Some(format!("发现新版本 v{latest_canonical}，可一键下载安装包升级"))
                } else {
                    Some(format!("发现新版本 v{latest_canonical}，请前往发布页手动下载"))
                }
            }
            UpdateCheckStatus::UpToDate => Some(format!("当前 v{current_raw} 已是最新版本")),
            _ => None,
        };

        let info = AppUpdateInfo {
            current_version: current_raw,
            status,
            checked_at_ms: Some(checked_at_ms),
            latest_version: Some(latest_canonical),
            release_tag: Some(release.tag_name),
            release_name: (!release.name.trim().is_empty()).then_some(release.name),
            release_notes: sanitize_release_notes(&release.body),
            published_at: (!release.published_at.trim().is_empty()).then_some(release.published_at),
            release_page_url,
            asset_name,
            asset_download_url,
            asset_size_bytes,
            asset_sha256,
            downloaded_path,
            message,
        };

        self.store_update_info(info.clone());
        if has_update {
            self.push_log(LogLevel::Info, Diagnostic::UpdateAvailable);
        } else {
            self.push_log(LogLevel::Info, "检查更新完成，当前已是最新版本");
        }
        Ok(info)
    }

    async fn fetch_latest_release(
        &self,
        client: &reqwest::Client,
        latest_url: &str,
        list_url: &str,
    ) -> Result<Option<ReleasePayload>, AppError> {
        let resp = client
            .get(latest_url)
            .header(reqwest::header::ACCEPT, "application/json")
            .send()
            .await
            .map_err(|_| {
                AppError::new(
                    ErrorCode::UpdateCheckFailed,
                    ErrorStage::Update,
                    "无法连接 GitHub 更新服务器，请检查网络连接",
                )
                .retryable(true)
            })?;

        if resp.status() == reqwest::StatusCode::NOT_FOUND {
            // Repository might not have any release yet (or no release marked `latest`).
            let list_resp = client
                .get(list_url)
                .header(reqwest::header::ACCEPT, "application/json")
                .send()
                .await
                .map_err(|_| {
                    AppError::new(
                        ErrorCode::UpdateCheckFailed,
                        ErrorStage::Update,
                        "无法查询 GitHub 发布列表，请稍后重试",
                    )
                    .retryable(true)
                })?;

            if list_resp.status() == reqwest::StatusCode::NOT_FOUND {
                return Ok(None);
            }
            if !list_resp.status().is_success() {
                return Err(AppError::new(
                    ErrorCode::UpdateCheckFailed,
                    ErrorStage::Update,
                    format!("更新服务器返回异常状态码 ({})", list_resp.status().as_u16()),
                )
                .retryable(true));
            }
            let bytes = read_bounded_bytes(list_resp, MAX_RELEASE_JSON_BYTES).await?;
            let list: Vec<ReleasePayload> = serde_json::from_slice(&bytes).map_err(|_| {
                AppError::new(
                    ErrorCode::UpdateCheckFailed,
                    ErrorStage::Update,
                    "无法解析更新服务器的发布列表数据",
                )
                .retryable(true)
            })?;
            return Ok(pick_best_release(list));
        }

        if !resp.status().is_success() {
            return Err(AppError::new(
                ErrorCode::UpdateCheckFailed,
                ErrorStage::Update,
                format!("更新服务器返回异常状态码 ({})", resp.status().as_u16()),
            )
            .retryable(true));
        }

        let bytes = read_bounded_bytes(resp, MAX_RELEASE_JSON_BYTES).await?;
        let single: ReleasePayload = serde_json::from_slice(&bytes).map_err(|_| {
            AppError::new(
                ErrorCode::UpdateCheckFailed,
                ErrorStage::Update,
                "无法解析最新发布元数据",
            )
            .retryable(true)
        })?;
        if single.draft || single.prerelease {
            return Ok(None);
        }
        Ok(Some(single))
    }

    async fn fetch_small_text(
        &self,
        client: &reqwest::Client,
        url: &str,
        max_bytes: usize,
    ) -> Result<String, AppError> {
        let resp = client.get(url).send().await.map_err(|_| {
            AppError::new(
                ErrorCode::UpdateCheckFailed,
                ErrorStage::Update,
                "下载校验文件失败",
            )
        })?;
        if !resp.status().is_success() {
            return Err(AppError::new(
                ErrorCode::UpdateCheckFailed,
                ErrorStage::Update,
                "校验文件不可用",
            ));
        }
        let bytes = read_bounded_bytes(resp, max_bytes).await?;
        String::from_utf8(bytes).map_err(|_| {
            AppError::new(
                ErrorCode::UpdateCheckFailed,
                ErrorStage::Update,
                "校验文件不是有效的 UTF-8 文本",
            )
        })
    }

    /// Download the MSI installer for the latest checked release, verify OLE magic & SHA-256,
    /// and save it in `%LOCALAPPDATA%\Chengliu\staging\updates\`.
    pub async fn download_app_update(&self) -> Result<AppUpdateInfo, AppError> {
        require_msi_channel(supports_msi_update_channel())?;
        let snapshot_info = self.inner.lock().unwrap().app_update.clone();
        if !matches!(
            snapshot_info.status,
            UpdateCheckStatus::UpdateAvailable | UpdateCheckStatus::Downloaded
        ) {
            return Err(AppError::new(
                ErrorCode::UpdateCheckFailed,
                ErrorStage::Update,
                "当前没有可下载的新版本，请先检查更新",
            ));
        }
        let expected_sha = require_release_sha256(&snapshot_info)?;
        let download_url = snapshot_info.asset_download_url.clone().ok_or_else(|| {
            AppError::new(
                ErrorCode::UpdateCheckFailed,
                ErrorStage::Update,
                "该版本未附带适用于当前架构的 MSI 安装包，请前往发布页手动下载",
            )
        })?;
        let asset_name = snapshot_info
            .asset_name
            .as_deref()
            .and_then(sanitize_asset_filename)
            .ok_or_else(|| {
                AppError::new(
                    ErrorCode::UpdateIntegrityFailed,
                    ErrorStage::Update,
                    "远端安装包文件名不合法，已拒绝下载",
                )
            })?;
        let validated_url = self.validate_update_url(&download_url)?;

        let updates_dir = self.store.updates_dir();
        fs::create_dir_all(&updates_dir).map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Update,
                "无法创建更新安装包缓存目录",
            )
        })?;
        let final_path = updates_dir.join(&asset_name);
        let part_path = updates_dir.join(format!("{asset_name}.part"));
        let _ = fs::remove_file(&part_path);

        self.push_log(LogLevel::Info, "开始下载新版本 MSI 安装包");

        let client = self.build_update_client(UPDATE_DOWNLOAD_TIMEOUT)?;
        let resp = client.get(&validated_url).send().await.map_err(|_| {
            AppError::new(
                ErrorCode::UpdateCheckFailed,
                ErrorStage::Update,
                "下载更新安装包失败，请检查网络连接或稍后重试",
            )
            .retryable(true)
        })?;

        if !resp.status().is_success() {
            return Err(AppError::new(
                ErrorCode::UpdateCheckFailed,
                ErrorStage::Update,
                format!("安装包下载返回异常状态码 ({})", resp.status().as_u16()),
            )
            .retryable(true));
        }

        let total_hint = resp.content_length().or(snapshot_info.asset_size_bytes);
        if let Some(len) = total_hint {
            if len > MAX_INSTALLER_BYTES {
                return Err(AppError::new(
                    ErrorCode::InputTooLarge,
                    ErrorStage::Update,
                    "安装包体积超过安全上限，已中止下载",
                ));
            }
        }

        let mut file = File::create(&part_path).map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Update,
                "无法创建安装包临时文件",
            )
        })?;
        let mut hasher = Sha256::new();
        let mut downloaded = 0u64;
        let mut last_emitted = 0u64;
        let mut stream = resp.bytes_stream();

        while let Some(chunk_res) = stream.next().await {
            let chunk = chunk_res.map_err(|_| {
                let _ = fs::remove_file(&part_path);
                AppError::new(
                    ErrorCode::UpdateCheckFailed,
                    ErrorStage::Update,
                    "下载安装包中途断开，已清理未完成文件",
                )
                .retryable(true)
            })?;
            downloaded = downloaded.saturating_add(chunk.len() as u64);
            if downloaded > MAX_INSTALLER_BYTES {
                let _ = fs::remove_file(&part_path);
                return Err(AppError::new(
                    ErrorCode::InputTooLarge,
                    ErrorStage::Update,
                    "下载数据超过安装包大小上限，已中止",
                ));
            }
            if file.write_all(&chunk).is_err() {
                let _ = fs::remove_file(&part_path);
                return Err(AppError::new(
                    ErrorCode::Storage,
                    ErrorStage::Update,
                    "写入安装包临时文件失败",
                ));
            }
            hasher.update(&chunk);

            if downloaded.saturating_sub(last_emitted) >= PROGRESS_EMIT_STEP_BYTES
                || total_hint.is_some_and(|t| downloaded >= t)
            {
                last_emitted = downloaded;
                self.emit_update_progress("downloading", downloaded, total_hint);
            }
        }

        let _ = file.flush();
        drop(file);

        if let Err(err) = verify_file_is_msi(&part_path) {
            let _ = fs::remove_file(&part_path);
            return Err(err);
        }

        let actual_sha = hex::encode(hasher.finalize());
        if actual_sha != expected_sha {
            let _ = fs::remove_file(&part_path);
            return Err(AppError::new(
                ErrorCode::UpdateIntegrityFailed,
                ErrorStage::Update,
                "下载的安装包安全校验未通过（文件可能损坏），已自动删除",
            ));
        }

        if final_path.exists() {
            let _ = fs::remove_file(&final_path);
        }
        fs::rename(&part_path, &final_path).map_err(|_| {
            let _ = fs::remove_file(&part_path);
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Update,
                "无法保存已校验的 MSI 安装包",
            )
        })?;

        let mut updated = snapshot_info;
        updated.status = UpdateCheckStatus::Downloaded;
        updated.asset_sha256 = Some(actual_sha);
        updated.asset_size_bytes = Some(downloaded);
        updated.downloaded_path = Some(final_path.to_string_lossy().into_owned());
        updated.message = Some(format!(
            "新版本 v{} 安装包已下载完成，点击即可安装",
            updated.latest_version.as_deref().unwrap_or("")
        ));

        self.store_update_info(updated.clone());
        self.push_log(LogLevel::Info, "新版本安装包已下载完成并通过安全校验");
        Ok(updated)
    }

    /// Re-verify the downloaded MSI inside `store.updates_dir()` and launch `msiexec.exe /i`.
    pub fn launch_app_update_installer(&self) -> Result<String, AppError> {
        require_msi_channel(supports_msi_update_channel())?;
        let _permit = self.lifecycle.try_lock().map_err(|_| lifecycle_busy())?;
        let info = {
            let inner = self.inner.lock().unwrap();
            let state = inner.coordinator.state();
            if state.active_session_id.is_some()
                || state.active_operation_id.is_some()
                || state.cleanup_required
                || state.phase == ConnectionPhase::RecoveryPending
                || inner.running.is_some()
                || inner.system_proxy_active
                || !inner.recovery_items.is_empty()
            {
                return Err(lifecycle_busy());
            }
            inner.app_update.clone()
        };
        if info.status != UpdateCheckStatus::Downloaded {
            return Err(AppError::new(
                ErrorCode::UpdateLaunchFailed,
                ErrorStage::Update,
                "请先下载并校验新版本 MSI 安装包",
            ));
        }
        let raw_path = info.downloaded_path.as_deref().ok_or_else(|| {
            AppError::new(
                ErrorCode::UpdateLaunchFailed,
                ErrorStage::Update,
                "未找到已下载的安装包路径",
            )
        })?;
        let msi_path = PathBuf::from(raw_path);
        let canonical_dir = fs::canonicalize(self.store.updates_dir()).map_err(|_| {
            AppError::new(
                ErrorCode::UpdateIntegrityFailed,
                ErrorStage::Update,
                "无法确认安装包缓存目录",
            )
        })?;
        let meta = fs::symlink_metadata(&msi_path).map_err(|_| {
            AppError::new(
                ErrorCode::UpdateLaunchFailed,
                ErrorStage::Update,
                "安装包文件不存在，请重新下载",
            )
        })?;
        if meta.file_type().is_symlink() || !meta.is_file() {
            return Err(AppError::new(
                ErrorCode::UpdateIntegrityFailed,
                ErrorStage::Update,
                "拒绝启动非常规文件或符号链接安装包",
            ));
        }
        let canonical_msi = fs::canonicalize(&msi_path).map_err(|_| {
            AppError::new(
                ErrorCode::UpdateIntegrityFailed,
                ErrorStage::Update,
                "无法规范化安装包路径",
            )
        })?;
        if !canonical_msi.starts_with(&canonical_dir)
            || !canonical_msi
                .extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("msi"))
        {
            return Err(AppError::new(
                ErrorCode::UpdateIntegrityFailed,
                ErrorStage::Update,
                "安装包路径超出受控目录或扩展名不符，已拒绝启动",
            ));
        }

        verify_file_is_msi(&canonical_msi)?;
        let expected_sha = require_release_sha256(&info)?;
        let actual_sha = compute_sha256_file(&canonical_msi)?;
        if actual_sha != expected_sha {
            return Err(AppError::new(
                ErrorCode::UpdateIntegrityFailed,
                ErrorStage::Update,
                "启动前复核安装包 SHA-256 失败，请重新下载",
            ));
        }

        let msiexec = std::env::var_os("SYSTEMROOT")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(r"C:\Windows"))
            .join("System32")
            .join("msiexec.exe");

        // Strip extended-length `\\?\` prefix if `canonicalize` added it so msiexec displays cleanly.
        let clean_path = strip_verbatim_prefix(&canonical_msi);
        std::process::Command::new(&msiexec)
            .arg("/i")
            .arg(&clean_path)
            .spawn()
            .map_err(|_| {
                AppError::new(
                    ErrorCode::UpdateLaunchFailed,
                    ErrorStage::Update,
                    "无法启动 Windows 安装程序 (msiexec.exe)",
                )
            })?;

        self.push_log(LogLevel::Info, "已打开新版本安装向导，请按提示完成升级");
        Ok(clean_path)
    }

    /// Open the verified GitHub release page in the user's default browser.
    pub fn open_update_release_page(&self) -> Result<String, AppError> {
        let url = {
            let inner = self.inner.lock().unwrap();
            let candidate = inner.app_update.release_page_url.trim();
            if candidate.is_empty() {
                DEFAULT_RELEASE_PAGE_URL.to_string()
            } else {
                candidate.to_string()
            }
        };
        let normalized = self.validate_update_url(&url)?;
        if normalized.chars().any(|c| c.is_whitespace() || c.is_control()) {
            return Err(AppError::new(
                ErrorCode::UrlInvalid,
                ErrorStage::Update,
                "发布页地址包含非法字符",
            ));
        }

        #[cfg(windows)]
        {
            let rundll32 = std::env::var_os("SYSTEMROOT")
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from(r"C:\Windows"))
                .join("System32")
                .join("rundll32.exe");
            std::process::Command::new(rundll32)
                .arg("url.dll,FileProtocolHandler")
                .arg(&normalized)
                .spawn()
                .map_err(|_| {
                    AppError::new(
                        ErrorCode::UpdateLaunchFailed,
                        ErrorStage::Update,
                        "无法调用系统默认浏览器打开发布页",
                    )
                })?;
        }
        Ok(normalized)
    }

    fn store_update_info(&self, info: AppUpdateInfo) {
        {
            let mut inner = self.inner.lock().unwrap();
            inner.app_update = info;
        }
        self.emit_snapshot();
    }

    fn emit_update_progress(&self, stage: &str, bytes_done: u64, bytes_total: Option<u64>) {
        let seq = {
            let mut inner = self.inner.lock().unwrap();
            inner.seq += 1;
            inner.seq
        };
        let _ = self.events.send(AppEvent::UpdateProgress {
            seq,
            observed_at_ms: Utc::now().timestamp_millis(),
            stage: stage.to_string(),
            bytes_done,
            bytes_total,
        });
    }
}

fn strip_verbatim_prefix(path: &Path) -> String {
    let raw = path.to_string_lossy();
    raw.strip_prefix(r"\\?\").unwrap_or(&raw).to_string()
}

async fn read_bounded_bytes(resp: reqwest::Response, max_bytes: usize) -> Result<Vec<u8>, AppError> {
    if let Some(cl) = resp.content_length() {
        if cl as usize > max_bytes {
            return Err(AppError::new(
                ErrorCode::InputTooLarge,
                ErrorStage::Update,
                "更新元数据响应超过大小上限",
            ));
        }
    }
    let mut buf = Vec::new();
    let mut stream = resp.bytes_stream();
    while let Some(chunk_res) = stream.next().await {
        let chunk = chunk_res.map_err(|_| {
            AppError::new(
                ErrorCode::UpdateCheckFailed,
                ErrorStage::Update,
                "读取更新元数据时连接中断",
            )
            .retryable(true)
        })?;
        if buf.len().saturating_add(chunk.len()) > max_bytes {
            return Err(AppError::new(
                ErrorCode::InputTooLarge,
                ErrorStage::Update,
                "更新元数据体积超过安全上限",
            ));
        }
        buf.extend_from_slice(&chunk);
    }
    Ok(buf)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compares_semver_and_prerelease_versions_accurately() {
        let v020 = AppVersion::parse("v0.2.0").unwrap();
        let v020_build = AppVersion::parse("0.2.0+2").unwrap();
        let v021_beta1 = AppVersion::parse("v0.2.1-beta.1").unwrap();
        let v021_beta10 = AppVersion::parse("v0.2.1-beta.10").unwrap();
        let v021 = AppVersion::parse("0.2.1").unwrap();
        let v0100 = AppVersion::parse("v0.10.0").unwrap();

        assert_eq!(v020, v020_build);
        assert!(v021_beta1 > v020);
        assert!(v021_beta10 > v021_beta1);
        assert!(v021 > v021_beta10);
        assert!(v0100 > v021);
        assert!(AppVersion::parse("invalid-tag").is_none());
    }

    #[test]
    fn packaged_client_rejects_msi_even_if_cached() {
        assert!(require_msi_channel(false).is_err());
        assert!(require_msi_channel(true).is_ok());
    }

    #[test]
    fn picks_matching_arch_msi_and_parses_checksums() {
        let assets = vec![
            ReleaseAssetPayload {
                name: "Chengliu-0.3.0-arm64.msi".into(),
                path: None,
                size: 1000,
                digest: None,
                browser_download_url: Some("https://github.com/a/b/arm64.msi".into()),
            },
            ReleaseAssetPayload {
                name: "Chengliu-0.3.0-x64.msi".into(),
                path: None,
                size: 2000,
                digest: Some(format!("sha256:{}", "a".repeat(64))),
                browser_download_url: Some("https://github.com/1823616178/sing-for-windows/releases/download/v0.3.0/Chengliu-0.3.0-x64.msi".into()),
            },
            ReleaseAssetPayload {
                name: "Chengliu-0.3.0-x86.msi".into(),
                path: None,
                size: 1800,
                digest: None,
                browser_download_url: Some("https://github.com/1823616178/sing-for-windows/releases/download/v0.3.0/Chengliu-0.3.0-x86.msi".into()),
            },
            ReleaseAssetPayload {
                name: "SHA256SUMS.txt".into(),
                path: None,
                size: 128,
                digest: None,
                browser_download_url: Some("https://github.com/a/b/SHA256SUMS.txt".into()),
            },
        ];

        let selected = select_msi_asset(&assets).unwrap();
        if cfg!(target_arch = "aarch64") {
            assert_eq!(selected.name, "Chengliu-0.3.0-arm64.msi");
        } else if cfg!(target_arch = "x86") {
            assert_eq!(selected.name, "Chengliu-0.3.0-x86.msi");
        } else {
            assert_eq!(selected.name, "Chengliu-0.3.0-x64.msi");
            assert_eq!(
                resolve_asset_download_url(DEFAULT_UPDATE_REPO_URL, selected).as_deref(),
                Some("https://github.com/1823616178/sing-for-windows/releases/download/v0.3.0/Chengliu-0.3.0-x64.msi")
            );
        }

        let sha = "0123456789abcdef".repeat(4);
        let sums = format!("{sha}  dist/Chengliu-0.3.0-x64.msi\n");
        assert_eq!(
            parse_sha256_for_asset(&sums, "Chengliu-0.3.0-x64.msi").as_deref(),
            Some(sha.as_str())
        );
    }

    #[test]
    fn msi_asset_selection_distinguishes_x86_x64_and_arm64() {
        let make = |name: &str| ReleaseAssetPayload {
            name: name.into(),
            path: None,
            size: 1000,
            digest: None,
            browser_download_url: Some(format!("https://github.com/a/b/{name}")),
        };
        let assets = vec![
            make("Chengliu-1.0.0-arm64.msi"),
            make("Chengliu-1.0.0-x64.msi"),
            make("Chengliu-1.0.0-x86.msi"),
        ];
        assert_eq!(
            select_msi_asset_for_arch(&assets, "x86").map(|a| a.name.as_str()),
            Some("Chengliu-1.0.0-x86.msi")
        );
        assert_eq!(
            select_msi_asset_for_arch(&assets, "x86_64").map(|a| a.name.as_str()),
            Some("Chengliu-1.0.0-x64.msi")
        );
        assert_eq!(
            select_msi_asset_for_arch(&assets, "aarch64").map(|a| a.name.as_str()),
            Some("Chengliu-1.0.0-arm64.msi")
        );

        let x64_only = vec![make("Chengliu-1.0.0-x64.msi")];
        assert!(select_msi_asset_for_arch(&x64_only, "x86").is_none());
        let x86_64_only = vec![make("Chengliu-1.0.0-x86_64.msi")];
        assert!(select_msi_asset_for_arch(&x86_64_only, "x86").is_none());
        assert_eq!(
            select_msi_asset_for_arch(&x86_64_only, "x86_64").map(|a| a.name.as_str()),
            Some("Chengliu-1.0.0-x86_64.msi")
        );

        let neutral = vec![make("Chengliu-1.0.0.msi"), make("Chengliu-1.0.0-x64.msi")];
        assert_eq!(
            select_msi_asset_for_arch(&neutral, "x86").map(|a| a.name.as_str()),
            Some("Chengliu-1.0.0.msi")
        );
    }

    #[test]
    fn release_sha256_is_required_before_launch() {
        let info = AppUpdateInfo {
            asset_sha256: None,
            ..Default::default()
        };
        assert_eq!(
            require_release_sha256(&info).unwrap_err().code,
            ErrorCode::UpdateIntegrityFailed
        );
    }

    #[test]
    fn sanitizes_msi_filenames() {
        assert_eq!(
            sanitize_asset_filename("Chengliu-0.3.0-x64.msi").as_deref(),
            Some("Chengliu-0.3.0-x64.msi")
        );
        assert!(sanitize_asset_filename("../evil.msi").is_none());
        assert!(sanitize_asset_filename("payload.exe").is_none());
    }
}
