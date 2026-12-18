use chengliu_contract::{AppError, CoreInfo, ErrorCode, ErrorStage};
use chengliu_domain::redact_text;
use futures_util::StreamExt;
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};
use std::process::Command;
use std::time::Duration;

#[cfg(windows)]
use std::os::windows::process::CommandExt;

#[cfg(windows)]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

/// Maximum downloaded ZIP size (64 MiB).
pub const MAX_CORE_ZIP_BYTES: u64 = 64 * 1024 * 1024;
/// Maximum total extracted size (200 MiB) to defend against zip bombs.
pub const MAX_CORE_EXTRACTED_BYTES: u64 = 200 * 1024 * 1024;

#[derive(Debug, Clone)]
pub struct TrustedCoreRelease {
    pub version: &'static str,
    pub arch: &'static str,
    pub zip_name: &'static str,
    pub download_url: &'static str,
    pub zip_size_bytes: u64,
    pub zip_sha256: &'static str,
    pub exe_sha256: Option<&'static str>,
    pub allowed_files: &'static [&'static str],
    pub required_files: &'static [&'static str],
    pub required_build_tags: &'static [&'static str],
}

/// Subdirectory next to the packaged desktop executable containing the verified official core ZIP.
pub const BUNDLED_CORE_DIR_NAME: &str = "bundled";

include!(concat!(env!("OUT_DIR"), "/core_manifest.rs"));

pub fn current_manifest() -> &'static TrustedCoreRelease {
    if cfg!(target_arch = "aarch64") {
        &CURRENT_WINDOWS_ARM64
    } else {
        &CURRENT_WINDOWS_AMD64
    }
}

pub fn manifest_for(version: &str, arch: &str) -> Result<&'static TrustedCoreRelease, AppError> {
    match arch {
        "amd64" if version == CURRENT_WINDOWS_AMD64.version => Ok(&CURRENT_WINDOWS_AMD64),
        "arm64" if version == CURRENT_WINDOWS_ARM64.version => Ok(&CURRENT_WINDOWS_ARM64),
        "amd64" | "arm64" => Err(AppError::new(
            ErrorCode::CoreVersionMismatch,
            ErrorStage::Core,
            format!(
                "版本 {version} 不在受信清单中，当前版本仅允许 v{}",
                current_manifest().version
            ),
        )),
        a => Err(AppError::new(
            ErrorCode::CoreArchMismatch,
            ErrorStage::Core,
            format!("不支持的内核架构：{a}"),
        )),
    }
}

#[cfg(windows)]
fn is_reparse_point(path: &Path) -> bool {
    use std::os::windows::fs::MetadataExt;
    const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x0400;
    fs::symlink_metadata(path)
        .map(|m| (m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT) != 0)
        .unwrap_or(false)
}

#[cfg(not(windows))]
fn is_reparse_point(path: &Path) -> bool {
    fs::symlink_metadata(path)
        .map(|m| m.file_type().is_symlink())
        .unwrap_or(false)
}

/// Default bundled core directory next to the running executable (`<exe_dir>/bundled`).
pub fn default_bundled_core_dir() -> Option<PathBuf> {
    std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent().map(|dir| dir.join(BUNDLED_CORE_DIR_NAME)))
}

/// Locate the unmodified official core ZIP bundled alongside the application,
/// rejecting symlinks/reparse points and unexpected file sizes.
pub fn find_bundled_core_zip(manifest: &TrustedCoreRelease, bundled_dir: &Path) -> Option<PathBuf> {
    if bundled_dir.as_os_str().is_empty() || is_reparse_point(bundled_dir) {
        return None;
    }
    let zip_path = bundled_dir.join(manifest.zip_name);
    if is_reparse_point(&zip_path) {
        return None;
    }
    let meta = fs::metadata(&zip_path).ok()?;
    if !meta.is_file() {
        return None;
    }
    if manifest.zip_size_bytes > 0 && meta.len() != manifest.zip_size_bytes {
        return None;
    }
    Some(zip_path)
}

/// Best-effort removal of superseded `sing-box-*-windows-*` directories under `base_dir`.
pub fn cleanup_other_core_versions(base_dir: &Path, keep: &TrustedCoreRelease) {
    let keep_name = format!("sing-box-{}-windows-{}", keep.version, keep.arch);
    let Ok(entries) = fs::read_dir(base_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if name_str == keep_name
            || !(name_str.starts_with("sing-box-") && name_str.contains("-windows-"))
        {
            continue;
        }
        let path = entry.path();
        if is_reparse_point(&path) {
            continue;
        }
        if path.is_dir() {
            let _ = fs::remove_dir_all(&path);
        }
    }
}

/// Best-effort removal of superseded `sing-box-*-windows-*.zip` staging files.
pub fn cleanup_other_staged_zips(staging_dir: &Path, keep: &TrustedCoreRelease) {
    let Ok(entries) = fs::read_dir(staging_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if name_str == keep.zip_name {
            continue;
        }
        let is_core_archive = name_str.starts_with("sing-box-")
            && name_str.contains("-windows-")
            && (name_str.ends_with(".zip") || name_str.ends_with(".zip.part"));
        if !is_core_archive {
            continue;
        }
        let path = entry.path();
        if is_reparse_point(&path) {
            continue;
        }
        if path.is_file() {
            let _ = fs::remove_file(&path);
        }
    }
}

#[derive(Debug, Clone)]
pub struct VerifiedCoreInstall {
    pub version: String,
    pub arch: String,
    pub install_dir: PathBuf,
    pub exe_path: PathBuf,
    pub exe_sha256: String,
    pub zip_sha256: String,
    pub build_tags: Vec<String>,
}

/// Inspect an existing installation directory and build `CoreInfo`.
pub fn inspect_core(manifest: &TrustedCoreRelease, base_dir: &Path) -> CoreInfo {
    inspect_core_with_bundled(manifest, base_dir, None)
}

/// Inspect an existing installation directory together with optional bundled archive availability.
pub fn inspect_core_with_bundled(
    manifest: &TrustedCoreRelease,
    base_dir: &Path,
    bundled_dir: Option<&Path>,
) -> CoreInfo {
    let install_dir = version_install_dir(base_dir, manifest);
    let exe_path = install_dir.join("sing-box.exe");
    let installed = exe_path.is_file();
    let bundled = bundled_dir
        .and_then(|dir| find_bundled_core_zip(manifest, dir))
        .is_some();

    let verified_info = if installed {
        verify_installed_binary(manifest, &install_dir).ok()
    } else {
        None
    };

    CoreInfo {
        target_version: manifest.version.to_string(),
        target_arch: format!("windows/{}", manifest.arch),
        installed,
        verified: verified_info.is_some(),
        bundled,
        installed_version: verified_info.as_ref().map(|v| v.version.clone()),
        installed_arch: verified_info
            .as_ref()
            .map(|v| format!("windows/{}", v.arch)),
        exe_sha256: verified_info
            .as_ref()
            .map(|v| v.exe_sha256.clone())
            .or_else(|| manifest.exe_sha256.map(ToString::to_string))
            .unwrap_or_default(),
        zip_sha256: manifest.zip_sha256.to_string(),
        source_url: manifest.download_url.to_string(),
        download_size_bytes: manifest.zip_size_bytes,
        build_tags: verified_info
            .map(|v| v.build_tags)
            .unwrap_or_default(),
    }
}

pub fn version_install_dir(base_dir: &Path, manifest: &TrustedCoreRelease) -> PathBuf {
    base_dir.join(format!("sing-box-{}-windows-{}", manifest.version, manifest.arch))
}

/// Compute SHA-256 hex digest of a file in streaming chunks.
pub fn sha256_file(path: &Path) -> Result<(String, u64), AppError> {
    let mut f = File::open(path).map_err(|_| {
        AppError::new(
            ErrorCode::CoreIntegrityFailed,
            ErrorStage::Core,
            "无法读取目标文件进行摘要校验",
        )
    })?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        let n = f.read(&mut buf).map_err(|_| {
            AppError::new(
                ErrorCode::CoreIntegrityFailed,
                ErrorStage::Core,
                "读取文件计算摘要时发生错误",
            )
        })?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
        total += n as u64;
    }
    Ok((hex::encode(hasher.finalize()), total))
}

/// Download the official release ZIP via HTTPS to a `.part` file, verifying size and SHA-256.
pub async fn download_official_zip<F>(
    manifest: &TrustedCoreRelease,
    dest_zip: &Path,
    mut on_progress: F,
) -> Result<PathBuf, AppError>
where
    F: FnMut(u64, Option<u64>),
{
    if !manifest.download_url.starts_with("https://") {
        return Err(AppError::new(
            ErrorCode::UrlHttpsDowngrade,
            ErrorStage::Core,
            "官方内核仅允许通过 HTTPS 下载",
        ));
    }

    if let Some(parent) = dest_zip.parent() {
        fs::create_dir_all(parent).map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Core,
                "无法创建内核下载暂存目录",
            )
        })?;
    }

    let part_path = dest_zip.with_extension("zip.part");
    let _ = fs::remove_file(&part_path);

    let client = reqwest::Client::builder()
        .https_only(true)
        .redirect(reqwest::redirect::Policy::limited(5))
        .connect_timeout(Duration::from_secs(15))
        .timeout(Duration::from_secs(180))
        .user_agent("Chengliu/0.1")
        .build()
        .map_err(|_| {
            AppError::new(
                ErrorCode::Internal,
                ErrorStage::Core,
                "无法初始化 HTTPS 下载客户端",
            )
        })?;

    let resp = client
        .get(manifest.download_url)
        .send()
        .await
        .map_err(|_| {
            AppError::new(
                ErrorCode::CoreIntegrityFailed,
                ErrorStage::Core,
                "下载官方代理核心失败，请检查网络，或改用「离线导入压缩包」",
            )
            .retryable(true)
        })?;

    if !resp.status().is_success() {
        return Err(AppError::new(
            ErrorCode::CoreIntegrityFailed,
            ErrorStage::Core,
            format!("官方内核下载返回异常状态码 ({})", resp.status().as_u16()),
        )
        .retryable(true));
    }

    let total_hint = resp
        .content_length()
        .or_else(|| (manifest.zip_size_bytes > 0).then_some(manifest.zip_size_bytes));
    if let Some(len) = total_hint {
        if len > MAX_CORE_ZIP_BYTES {
            return Err(AppError::new(
                ErrorCode::InputTooLarge,
                ErrorStage::Core,
                "下载响应大小超过内核包安全上限",
            ));
        }
    }

    let mut file = File::create(&part_path).map_err(|_| {
        AppError::new(
            ErrorCode::Storage,
            ErrorStage::Core,
            "无法创建临时下载文件",
        )
    })?;
    let mut hasher = Sha256::new();
    let mut downloaded = 0u64;
    let mut stream = resp.bytes_stream();

    while let Some(chunk_res) = stream.next().await {
        let chunk = chunk_res.map_err(|_| {
            let _ = fs::remove_file(&part_path);
            AppError::new(
                ErrorCode::CoreIntegrityFailed,
                ErrorStage::Core,
                "内核下载中途断开，已清理未完成文件",
            )
            .retryable(true)
        })?;
        downloaded = downloaded.saturating_add(chunk.len() as u64);
        if downloaded > MAX_CORE_ZIP_BYTES {
            let _ = fs::remove_file(&part_path);
            return Err(AppError::new(
                ErrorCode::InputTooLarge,
                ErrorStage::Core,
                "下载数据超过内核包大小上限，已中止",
            ));
        }
        if file.write_all(&chunk).is_err() {
            let _ = fs::remove_file(&part_path);
            return Err(AppError::new(
                ErrorCode::Storage,
                ErrorStage::Core,
                "写入内核临时文件失败",
            ));
        }
        hasher.update(&chunk);
        on_progress(downloaded, total_hint);
    }

    let _ = file.flush();
    drop(file);

    let actual_sha = hex::encode(hasher.finalize());
    if actual_sha != manifest.zip_sha256 {
        let _ = fs::remove_file(&part_path);
        return Err(AppError::new(
            ErrorCode::CoreIntegrityFailed,
            ErrorStage::Core,
            "下载的代理核心文件校验未通过（可能被损坏或篡改），已自动放弃",
        ));
    }

    if dest_zip.exists() {
        let _ = fs::remove_file(dest_zip);
    }
    fs::rename(&part_path, dest_zip).map_err(|_| {
        let _ = fs::remove_file(&part_path);
        AppError::new(
            ErrorCode::Storage,
            ErrorStage::Core,
            "无法落盘已校验的内核压缩包",
        )
    })?;

    Ok(dest_zip.to_path_buf())
}

/// Strictly verify an official ZIP package against the trusted manifest and extract
/// only whitelisted files into `base_dir/sing-box-<ver>-windows-<arch>/`.
/// Works identically for online downloads and offline user-selected ZIPs.
pub fn verify_and_extract_zip(
    manifest: &TrustedCoreRelease,
    zip_path: &Path,
    base_dir: &Path,
) -> Result<VerifiedCoreInstall, AppError> {
    let (actual_zip_sha, actual_size) = sha256_file(zip_path)?;
    if actual_size > MAX_CORE_ZIP_BYTES {
        return Err(AppError::new(
            ErrorCode::InputTooLarge,
            ErrorStage::Core,
            "内核压缩包超过允许大小",
        ));
    }
    if actual_zip_sha != manifest.zip_sha256 {
        return Err(AppError::new(
            ErrorCode::CoreIntegrityFailed,
            ErrorStage::Core,
            "所选代理核心压缩包校验未通过（版本不对或文件已损坏）",
        ));
    }

    extract_whitelisted_entries(manifest, zip_path, base_dir, &actual_zip_sha)
}

/// Internal extraction helper separated so unit tests can also exercise archive security
/// rules directly with synthetic manifests.
pub fn extract_whitelisted_entries(
    manifest: &TrustedCoreRelease,
    zip_path: &Path,
    base_dir: &Path,
    verified_zip_sha: &str,
) -> Result<VerifiedCoreInstall, AppError> {
    let file = File::open(zip_path).map_err(|_| {
        AppError::new(
            ErrorCode::CoreIntegrityFailed,
            ErrorStage::Core,
            "无法打开内核压缩包",
        )
    })?;
    let mut archive = zip::ZipArchive::new(file).map_err(|_| {
        AppError::new(
            ErrorCode::CoreIntegrityFailed,
            ErrorStage::Core,
            "内核压缩包格式损坏或不是有效的 ZIP",
        )
    })?;

    let expected_prefix = format!(
        "sing-box-{}-windows-{}",
        manifest.version, manifest.arch
    );

    fs::create_dir_all(base_dir).map_err(|_| {
        AppError::new(
            ErrorCode::Storage,
            ErrorStage::Core,
            "无法创建内核安装目录",
        )
    })?;

    let staging_dir = base_dir.join(format!(
        ".staging-{}-{}-{}",
        manifest.version,
        manifest.arch,
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&staging_dir);
    fs::create_dir_all(&staging_dir).map_err(|_| {
        AppError::new(
            ErrorCode::Storage,
            ErrorStage::Core,
            "无法创建内核校验临时目录",
        )
    })?;

    let mut seen_names: HashSet<String> = HashSet::new();
    let mut total_extracted: u64 = 0;

    let result: Result<(), AppError> = (|| {
        for i in 0..archive.len() {
            let mut entry = archive.by_index(i).map_err(|_| {
                AppError::new(
                    ErrorCode::CoreIntegrityFailed,
                    ErrorStage::Core,
                    "读取压缩包条目失败",
                )
            })?;

            // Reject symbolic links (POSIX S_IFLNK = 0o120000).
            if let Some(mode) = entry.unix_mode() {
                if (mode & 0o170000) == 0o120000 {
                    return Err(AppError::new(
                        ErrorCode::CoreIntegrityFailed,
                        ErrorStage::Core,
                        "压缩包包含符号链接，已拒绝解压",
                    ));
                }
            }

            let raw_name = entry.name().to_string();
            if raw_name.contains('\\') || raw_name.starts_with('/') {
                return Err(AppError::new(
                    ErrorCode::CoreIntegrityFailed,
                    ErrorStage::Core,
                    "压缩包包含非法绝对路径或反斜杠路径，已拒绝",
                ));
            }

            let path = Path::new(&raw_name);
            let mut normal_parts: Vec<String> = Vec::new();
            for comp in path.components() {
                match comp {
                    Component::Normal(os) => normal_parts.push(os.to_string_lossy().into_owned()),
                    Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                        return Err(AppError::new(
                            ErrorCode::CoreIntegrityFailed,
                            ErrorStage::Core,
                            "检测到归档路径穿越，已拒绝解压",
                        ));
                    }
                    Component::CurDir => {}
                }
            }

            if entry.is_dir() {
                // Only allow the expected single top-level directory.
                if normal_parts.len() == 1 && normal_parts[0] == expected_prefix {
                    continue;
                }
                return Err(AppError::new(
                    ErrorCode::CoreIntegrityFailed,
                    ErrorStage::Core,
                    "压缩包包含清单以外的子目录，已拒绝",
                ));
            }

            // Entry must be either `<expected_prefix>/<file>` or `<file>`.
            let leaf_name = match normal_parts.as_slice() {
                [dir, file] if dir == &expected_prefix => file.clone(),
                [file] => file.clone(),
                _ => {
                    return Err(AppError::new(
                        ErrorCode::CoreIntegrityFailed,
                        ErrorStage::Core,
                        "压缩包层级结构与官方清单不一致，已拒绝",
                    ));
                }
            };

            if !manifest.allowed_files.contains(&leaf_name.as_str()) {
                return Err(AppError::new(
                    ErrorCode::CoreIntegrityFailed,
                    ErrorStage::Core,
                    format!("压缩包包含非清单允许文件 `{leaf_name}`，已拒绝"),
                ));
            }

            if !seen_names.insert(leaf_name.clone()) {
                return Err(AppError::new(
                    ErrorCode::CoreIntegrityFailed,
                    ErrorStage::Core,
                    format!("压缩包存在重复条目 `{leaf_name}`，已拒绝"),
                ));
            }

            let out_path = staging_dir.join(&leaf_name);
            let mut out_file = File::create(&out_path).map_err(|_| {
                AppError::new(
                    ErrorCode::Storage,
                    ErrorStage::Core,
                    "无法写入解压后的内核文件",
                )
            })?;

            let mut buf = [0u8; 64 * 1024];
            loop {
                let n = entry.read(&mut buf).map_err(|_| {
                    AppError::new(
                        ErrorCode::CoreIntegrityFailed,
                        ErrorStage::Core,
                        "解压内核文件时出错",
                    )
                })?;
                if n == 0 {
                    break;
                }
                total_extracted = total_extracted.saturating_add(n as u64);
                if total_extracted > MAX_CORE_EXTRACTED_BYTES {
                    return Err(AppError::new(
                        ErrorCode::InputTooLarge,
                        ErrorStage::Core,
                        "内核解压总量超过安全上限，已中止",
                    ));
                }
                out_file.write_all(&buf[..n]).map_err(|_| {
                    AppError::new(
                        ErrorCode::Storage,
                        ErrorStage::Core,
                        "写入内核解压数据时失败",
                    )
                })?;
            }
            out_file.flush().map_err(|_| {
                AppError::new(ErrorCode::Storage, ErrorStage::Core, "落盘内核文件失败")
            })?;
        }

        for req in manifest.required_files {
            if !seen_names.contains(*req) {
                return Err(AppError::new(
                    ErrorCode::CoreIntegrityFailed,
                    ErrorStage::Core,
                    format!("压缩包缺少必需文件 `{req}`"),
                ));
            }
        }
        Ok(())
    })();

    if let Err(e) = result {
        let _ = fs::remove_dir_all(&staging_dir);
        return Err(e);
    }

    // Verify sing-box.exe hash before finalizing.
    let staged_exe = staging_dir.join("sing-box.exe");
    let (exe_sha, _) = sha256_file(&staged_exe)?;
    if let Some(expected_exe_sha) = manifest.exe_sha256 {
        if exe_sha != expected_exe_sha {
            let _ = fs::remove_dir_all(&staging_dir);
            return Err(AppError::new(
                ErrorCode::CoreIntegrityFailed,
                ErrorStage::Core,
                "解压出的 sing-box.exe 摘要与受信清单不一致，已删除",
            ));
        }
    }

    let final_dir = version_install_dir(base_dir, manifest);
    if final_dir.exists() {
        fs::remove_dir_all(&final_dir).map_err(|_| {
            let _ = fs::remove_dir_all(&staging_dir);
            AppError::new(
                ErrorCode::Busy,
                ErrorStage::Core,
                "无法替换旧版本目录，请确认没有运行中的内核进程",
            )
        })?;
    }
    fs::rename(&staging_dir, &final_dir).map_err(|_| {
        let _ = fs::remove_dir_all(&staging_dir);
        AppError::new(
            ErrorCode::Storage,
            ErrorStage::Core,
            "无法激活已校验的内核版本目录",
        )
    })?;

    let verified = verify_installed_binary(manifest, &final_dir)?;
    Ok(VerifiedCoreInstall {
        version: verified.version,
        arch: verified.arch,
        install_dir: final_dir.clone(),
        exe_path: final_dir.join("sing-box.exe"),
        exe_sha256: verified.exe_sha256,
        zip_sha256: verified_zip_sha.to_string(),
        build_tags: verified.build_tags,
    })
}

#[derive(Debug, Clone)]
pub struct VerifiedBinaryInfo {
    pub version: String,
    pub arch: String,
    pub exe_sha256: String,
    pub build_tags: Vec<String>,
}

/// Verify an installed `sing-box.exe` by SHA-256 and by running `sing-box.exe version`.
pub fn verify_installed_binary(
    manifest: &TrustedCoreRelease,
    install_dir: &Path,
) -> Result<VerifiedBinaryInfo, AppError> {
    let exe_path = install_dir.join("sing-box.exe");
    if !exe_path.is_file() {
        return Err(AppError::new(
            ErrorCode::CoreMissing,
            ErrorStage::Core,
            "未找到 sing-box.exe",
        ));
    }

    let (exe_sha256, _) = sha256_file(&exe_path)?;
    if let Some(expected) = manifest.exe_sha256 {
        if exe_sha256 != expected {
            return Err(AppError::new(
                ErrorCode::CoreIntegrityFailed,
                ErrorStage::Core,
                "本地 sing-box.exe 摘要与清单不一致，可能已被修改",
            ));
        }
    }

    let mut cmd = Command::new(&exe_path);
    cmd.arg("version")
        .current_dir(install_dir)
        .env_clear();
    if let Ok(sr) = std::env::var("SYSTEMROOT") {
        cmd.env("SYSTEMROOT", sr);
    }
    if let Ok(wd) = std::env::var("WINDIR") {
        cmd.env("WINDIR", wd);
    }
    #[cfg(windows)]
    {
        cmd.creation_flags(CREATE_NO_WINDOW);
    }

    let output = cmd.output().map_err(|_| {
        AppError::new(
            ErrorCode::CoreIntegrityFailed,
            ErrorStage::Core,
            "无法运行 sing-box.exe version 进行版本核验",
        )
    })?;

    if !output.status.success() {
        return Err(AppError::new(
            ErrorCode::CoreIntegrityFailed,
            ErrorStage::Core,
            "sing-box.exe version 返回非零退出码",
        ));
    }

    let stdout = String::from_utf8_lossy(&output.stdout);
    parse_and_verify_version_output(manifest, &stdout, exe_sha256)
}

fn parse_and_verify_version_output(
    manifest: &TrustedCoreRelease,
    stdout: &str,
    exe_sha256: String,
) -> Result<VerifiedBinaryInfo, AppError> {
    // Expected format:
    // sing-box version 1.14.9
    // Environment: go1.x windows/amd64
    // Tags: with_gvisor,with_quic,with_dhcp,with_wireguard,with_utls,with_acme,with_clash_api,...
    let mut found_version: Option<String> = None;
    let mut found_arch: Option<String> = None;
    let mut build_tags: Vec<String> = Vec::new();

    for line in stdout.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("sing-box version ") {
            found_version = Some(rest.trim().to_string());
        } else if let Some(rest) = trimmed.strip_prefix("Environment:") {
            for tok in rest.split_whitespace() {
                if let Some(arch) = tok.strip_prefix("windows/") {
                    found_arch = Some(arch.to_string());
                }
            }
        } else if let Some(rest) = trimmed.strip_prefix("Tags:") {
            build_tags = rest
                .split(',')
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect();
        }
    }

    let version = found_version.ok_or_else(|| {
        AppError::new(
            ErrorCode::CoreVersionMismatch,
            ErrorStage::Core,
            "无法解析 sing-box 版本输出",
        )
    })?;
    if version != manifest.version {
        return Err(AppError::new(
            ErrorCode::CoreVersionMismatch,
            ErrorStage::Core,
            format!("内核版本不匹配：期望 {}，实际 {}", manifest.version, version),
        ));
    }

    let arch = found_arch.ok_or_else(|| {
        AppError::new(
            ErrorCode::CoreArchMismatch,
            ErrorStage::Core,
            "无法确认 sing-box 平台架构",
        )
    })?;
    if arch != manifest.arch {
        return Err(AppError::new(
            ErrorCode::CoreArchMismatch,
            ErrorStage::Core,
            format!("内核架构不匹配：期望 windows/{}，实际 windows/{}", manifest.arch, arch),
        ));
    }

    for req_tag in manifest.required_build_tags {
        if !build_tags.iter().any(|t| t == req_tag) {
            return Err(AppError::new(
                ErrorCode::CoreIntegrityFailed,
                ErrorStage::Core,
                format!("内核缺少必需构建标签 `{req_tag}`"),
            ));
        }
    }

    Ok(VerifiedBinaryInfo {
        version,
        arch,
        exe_sha256,
        build_tags,
    })
}

/// Run `sing-box.exe check -c <config_path>` in a restricted subprocess and return sanitized error on failure.
pub fn run_kernel_check(exe_path: &Path, config_path: &Path) -> Result<(), AppError> {
    let work_dir = exe_path.parent().unwrap_or_else(|| Path::new("."));
    let mut cmd = Command::new(exe_path);
    cmd.arg("check")
        .arg("-c")
        .arg(config_path)
        .current_dir(work_dir)
        .env_clear();
    if let Ok(sr) = std::env::var("SYSTEMROOT") {
        cmd.env("SYSTEMROOT", sr);
    }
    if let Ok(wd) = std::env::var("WINDIR") {
        cmd.env("WINDIR", wd);
    }
    #[cfg(windows)]
    {
        cmd.creation_flags(CREATE_NO_WINDOW);
    }

    let output = cmd.output().map_err(|_| {
        AppError::new(
            ErrorCode::KernelCheckFailed,
            ErrorStage::Check,
            "无法启动 sing-box.exe 执行配置检查",
        )
    })?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        let stdout = String::from_utf8_lossy(&output.stdout);
        let combined = if !stderr.trim().is_empty() {
            stderr.trim()
        } else {
            stdout.trim()
        };
        let clean = redact_text(combined);
        let short: String = clean.chars().take(280).collect();
        return Err(AppError::new(
            ErrorCode::KernelCheckFailed,
            ErrorStage::Check,
            if short.is_empty() {
                "配置检查未通过，请确认配置文件内容无误".to_string()
            } else {
                format!("配置检查未通过：{short}")
            },
        ));
    }

    Ok(())
}

/// Helper to create a test-only zip file (used in unit tests).
#[cfg(test)]
fn make_zip(path: &Path, entries: &[(&str, &[u8])]) -> std::io::Result<()> {
    let f = File::create(path)?;
    let mut zw = zip::ZipWriter::new(f);
    let opts = zip::write::SimpleFileOptions::default();
    for (name, data) in entries {
        zw.start_file(*name, opts)?;
        zw.write_all(data)?;
    }
    zw.finish()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn k01_rejects_wrong_hash_traversal_and_unlisted_files() {
        let dir = tempfile::tempdir().unwrap();
        let manifest = &CURRENT_WINDOWS_AMD64;
        let prefix = format!("sing-box-{}-windows-{}", manifest.version, manifest.arch);

        // 1. Wrong hash rejected by verify_and_extract_zip
        let fake_zip = dir.path().join("fake.zip");
        make_zip(&fake_zip, &[("sing-box.exe", b"not real")]).unwrap();
        let err = verify_and_extract_zip(manifest, &fake_zip, dir.path()).unwrap_err();
        assert_eq!(err.code, ErrorCode::CoreIntegrityFailed);

        // 2. Zip-slip traversal rejected even with matching zip hash
        let slip_zip = dir.path().join("slip.zip");
        make_zip(&slip_zip, &[("../evil.exe", b"boom")]).unwrap();
        let (sha, _) = sha256_file(&slip_zip).unwrap();
        let err = extract_whitelisted_entries(manifest, &slip_zip, dir.path(), &sha).unwrap_err();
        assert_eq!(err.code, ErrorCode::CoreIntegrityFailed);

        // 3. Unlisted DLL rejected
        let extra_zip = dir.path().join("extra.zip");
        let exe_entry = format!("{prefix}/sing-box.exe");
        let evil_entry = format!("{prefix}/evil.dll");
        let lic_entry = format!("{prefix}/LICENSE");
        make_zip(
            &extra_zip,
            &[
                (&exe_entry, b"a"),
                (&evil_entry, b"b"),
                (&lic_entry, b"c"),
            ],
        )
        .unwrap();
        let (sha, _) = sha256_file(&extra_zip).unwrap();
        let err = extract_whitelisted_entries(manifest, &extra_zip, dir.path(), &sha).unwrap_err();
        assert_eq!(err.code, ErrorCode::CoreIntegrityFailed);
    }

    #[test]
    fn parses_official_version_output() {
        let manifest = &CURRENT_WINDOWS_AMD64;
        let sample = format!(
            "sing-box version {}\n\nEnvironment: go1.24.0 windows/amd64\nTags: with_gvisor,with_quic,with_clash_api,with_utls\n",
            manifest.version
        );
        let info = parse_and_verify_version_output(manifest, &sample, "abc".to_string()).unwrap();
        assert_eq!(info.version, manifest.version);
        assert_eq!(info.arch, "amd64");
        assert!(info.build_tags.iter().any(|t| t == "with_clash_api"));
    }

    #[test]
    fn bundled_core_discovery_and_cleanup_work() {
        let dir = tempfile::tempdir().unwrap();
        let manifest = TrustedCoreRelease {
            version: "1.14.99",
            arch: "amd64",
            zip_name: "sing-box-1.14.99-windows-amd64.zip",
            download_url: "https://example.invalid/sing-box-1.14.99-windows-amd64.zip",
            zip_size_bytes: 5,
            zip_sha256: "0000000000000000000000000000000000000000000000000000000000000000",
            exe_sha256: None,
            allowed_files: &["sing-box.exe", "LICENSE"],
            required_files: &["sing-box.exe", "LICENSE"],
            required_build_tags: &[],
        };

        let bundled = dir.path().join("bundled");
        fs::create_dir_all(&bundled).unwrap();
        let zip_path = bundled.join(manifest.zip_name);
        fs::write(&zip_path, b"1234").unwrap(); // wrong size
        assert!(find_bundled_core_zip(&manifest, &bundled).is_none());

        fs::write(&zip_path, b"12345").unwrap(); // exact size
        assert_eq!(
            find_bundled_core_zip(&manifest, &bundled).as_deref(),
            Some(zip_path.as_path())
        );

        let cores = dir.path().join("cores");
        let old_dir = cores.join("sing-box-1.14.9-windows-amd64");
        let keep_dir = version_install_dir(&cores, &manifest);
        let unrelated = cores.join("custom-dir");
        fs::create_dir_all(&old_dir).unwrap();
        fs::create_dir_all(&keep_dir).unwrap();
        fs::create_dir_all(&unrelated).unwrap();
        cleanup_other_core_versions(&cores, &manifest);
        assert!(!old_dir.exists());
        assert!(keep_dir.exists());
        assert!(unrelated.exists());

        let staging = dir.path().join("staging");
        fs::create_dir_all(&staging).unwrap();
        let old_zip = staging.join("sing-box-1.14.9-windows-amd64.zip");
        let keep_zip = staging.join(manifest.zip_name);
        let other_file = staging.join("keep.txt");
        fs::write(&old_zip, b"old").unwrap();
        fs::write(&keep_zip, b"new").unwrap();
        fs::write(&other_file, b"keep").unwrap();
        cleanup_other_staged_zips(&staging, &manifest);
        assert!(!old_zip.exists());
        assert!(keep_zip.exists());
        assert!(other_file.exists());
    }
}
