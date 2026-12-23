#[cfg(windows)]
pub mod dpapi;

#[cfg(windows)]
pub use dpapi::{protect_current_user, unprotect_current_user};

use chengliu_contract::{
    AppError, ErrorCode, ErrorStage, ProfileSourceKind, RuleHashEntry, StartupFailure,
    UserPreferences, MAX_STARTUP_FAILURES,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

#[cfg(windows)]
use std::os::windows::fs::OpenOptionsExt;

#[cfg(unix)]
use std::os::unix::fs::{OpenOptionsExt as UnixOpenOptionsExt, PermissionsExt};

#[cfg(unix)]
use std::os::unix::io::AsRawFd;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProfileRevisionRecord {
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub portal_nodes: std::collections::BTreeMap<String, chengliu_contract::PortalNodeInfo>,
    pub revision: u64,
    pub raw_sha256: String,
    pub core_version: String,
    pub rules_ready: bool,
    pub check_passed: bool,
    pub rule_hashes: Vec<RuleHashEntry>,
    pub created_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StoredProfileRecord {
    pub id: String,
    pub name: String,
    pub source_kind: ProfileSourceKind,
    pub source_host: Option<String>,
    pub source_is_http: bool,
    pub current_revision: u64,
    pub last_good_revision: Option<u64>,
    pub preferred_node: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preferred_profile_id: Option<String>,
    pub revisions: Vec<ProfileRevisionRecord>,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct StoredIndex {
    pub active_profile_id: Option<String>,
    pub profiles: Vec<StoredProfileRecord>,
}

/// Local user storage with atomic index persistence, platform-appropriate
/// secret protection (Windows DPAPI / Unix 0700+0600), and content-addressed rule snapshots.
#[derive(Debug, Clone)]
pub struct ProfileStore {
    root: PathBuf,
}

pub struct EphemeralHandoffFile {
    path: PathBuf,
    _file: Option<fs::File>,
}

impl EphemeralHandoffFile {
    pub fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for EphemeralHandoffFile {
    fn drop(&mut self) {
        self._file.take();
        let _ = fs::remove_file(&self.path);
    }
}

// The marker lives beside the executable, independent of the working directory.
pub fn portable_data_dir(directory: &Path) -> Option<PathBuf> {
    directory
        .join("chengliu.portable")
        .is_file()
        .then(|| directory.join("ChengliuData"))
}

pub fn reject_symlinks_or_reparse_points(path: &Path) -> Result<(), AppError> {
    #[cfg(windows)]
    {
        use std::ffi::OsStr;
        use std::os::windows::ffi::OsStrExt;
        use windows::core::PCWSTR;
        use windows::Win32::Storage::FileSystem::{
            GetFileAttributesW, FILE_ATTRIBUTE_REPARSE_POINT, INVALID_FILE_ATTRIBUTES,
        };
        let mut cur = Some(path);
        while let Some(p) = cur {
            let wide: Vec<u16> = OsStr::new(p.as_os_str())
                .encode_wide()
                .chain(std::iter::once(0))
                .collect();
            let attrs = unsafe { GetFileAttributesW(PCWSTR(wide.as_ptr())) };
            if attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_REPARSE_POINT.0) != 0 {
                return Err(AppError::new(
                    ErrorCode::CoreIntegrityFailed,
                    ErrorStage::Privilege,
                    "拒绝访问符号链接或重解析点路径",
                ));
            }
            cur = p.parent().filter(|parent| !parent.as_os_str().is_empty());
        }
        Ok(())
    }
    #[cfg(not(windows))]
    {
        let mut cur = Some(path);
        while let Some(p) = cur {
            if let Ok(meta) = fs::symlink_metadata(p) {
                if meta.file_type().is_symlink() {
                    return Err(AppError::new(
                        ErrorCode::CoreIntegrityFailed,
                        ErrorStage::Privilege,
                        "拒绝访问符号链接路径",
                    ));
                }
            }
            cur = p.parent().filter(|parent| !parent.as_os_str().is_empty());
        }
        Ok(())
    }
}

fn ensure_private_dir(path: &Path) -> Result<(), AppError> {
    fs::create_dir_all(path).map_err(|_| {
        AppError::new(
            ErrorCode::Storage,
            ErrorStage::Storage,
            "无法创建本地配置存储目录",
        )
    })?;
    #[cfg(unix)]
    {
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o700));
    }
    Ok(())
}

fn handoff_storage_error() -> AppError {
    AppError::new(
        ErrorCode::Storage,
        ErrorStage::Launch,
        "无法安全清理或创建临时交接文件",
    )
}

fn expected_handoff_name(name: &str) -> bool {
    name.len() <= 128
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.'))
        && (name.starts_with("raw-") && name.ends_with(".json")
            || name.starts_with("nonce-") && name.ends_with(".txt"))
}

fn cleanup_stale_handoff_files(root: &Path) -> Result<(), AppError> {
    let dir = root.join("staging").join("handoff");
    if !dir.exists() {
        return Ok(());
    }
    reject_symlinks_or_reparse_points(&dir).map_err(|_| handoff_storage_error())?;
    let entries = fs::read_dir(&dir).map_err(|_| handoff_storage_error())?;
    for entry in entries {
        let entry = entry.map_err(|_| handoff_storage_error())?;
        let name = entry.file_name().to_string_lossy().into_owned();
        if !expected_handoff_name(&name)
            || !entry
                .file_type()
                .map(|kind| kind.is_file())
                .unwrap_or(false)
        {
            continue;
        }
        let path = entry.path();
        #[cfg(windows)]
        {
            let Ok(lock) = fs::OpenOptions::new()
                .write(true)
                .share_mode(0)
                .open(&path)
            else {
                continue;
            };
            drop(lock);
        }
        #[cfg(unix)]
        {
            let Ok(file) = fs::OpenOptions::new()
                .read(true)
                .write(true)
                .custom_flags(libc::O_NOFOLLOW)
                .open(&path)
            else {
                continue;
            };
            let locked = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
            if locked != 0 {
                continue;
            }
            drop(file);
        }
        fs::remove_file(path).map_err(|_| handoff_storage_error())?;
    }
    Ok(())
}

fn portal_storage_error() -> AppError {
    AppError::new(
        ErrorCode::Storage,
        ErrorStage::Storage,
        "无法读取或保存账号登录状态，请重新登录",
    )
}

impl ProfileStore {
    /// Access paths for an offline status snapshot without provisioning or cleaning files.
    pub fn for_inspection(root: PathBuf) -> Result<Self, AppError> {
        reject_symlinks_or_reparse_points(&root)?;
        Ok(Self { root })
    }

    pub fn new(root: PathBuf) -> Result<Self, AppError> {
        ensure_private_dir(&root)?;
        cleanup_stale_handoff_files(&root)?;
        Ok(Self { root })
    }

    pub fn default_root() -> PathBuf {
        if let Some(root) = std::env::current_exe()
            .ok()
            .and_then(|exe| exe.parent().and_then(portable_data_dir))
        {
            return root;
        }
        #[cfg(windows)]
        {
            if let Ok(local) = std::env::var("LOCALAPPDATA") {
                return PathBuf::from(local).join("Chengliu");
            }
            PathBuf::from(".").join(".chengliu-data")
        }
        #[cfg(not(windows))]
        {
            if let Ok(xdg) = std::env::var("XDG_DATA_HOME") {
                if !xdg.trim().is_empty() {
                    return PathBuf::from(xdg).join("chengliu");
                }
            }
            if let Ok(home) = std::env::var("HOME") {
                if !home.trim().is_empty() {
                    return PathBuf::from(home)
                        .join(".local")
                        .join("share")
                        .join("chengliu");
                }
            }
            PathBuf::from(".").join(".chengliu-data")
        }
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    pub fn cores_dir(&self) -> PathBuf {
        self.root.join("cores")
    }

    pub fn staging_dir(&self) -> PathBuf {
        self.root.join("staging")
    }

    pub fn staged_rule_path(&self, sha256: &str) -> PathBuf {
        self.staging_dir()
            .join("rules")
            .join(format!("{sha256}.bin"))
    }

    pub fn core_zip_staging_path(&self, archive_name: &str) -> PathBuf {
        self.staging_dir().join("cores").join(archive_name)
    }

    pub fn updates_dir(&self) -> PathBuf {
        self.staging_dir().join("updates")
    }

    fn index_path(&self) -> PathBuf {
        self.root.join("index.json")
    }

    fn prefs_path(&self) -> PathBuf {
        self.root.join("preferences.json")
    }

    #[cfg(not(windows))]
    fn ip_routing_path(&self) -> PathBuf {
        self.root.join("ip_routing.secret.json")
    }

    #[cfg(not(windows))]
    fn app_routing_path(&self) -> PathBuf {
        self.root.join("app_routing.secret.json")
    }

    fn profile_dir(&self, profile_id: &str) -> PathBuf {
        self.root.join("profiles").join(profile_id)
    }

    fn raw_blob_path(&self, profile_id: &str, revision: u64) -> PathBuf {
        #[cfg(windows)]
        let name = format!("rev-{revision}.raw.dpapi");
        #[cfg(not(windows))]
        let name = format!("rev-{revision}.raw.secret");
        self.profile_dir(profile_id).join(name)
    }

    fn url_blob_path(&self, profile_id: &str) -> PathBuf {
        #[cfg(windows)]
        let name = "source_url.dpapi";
        #[cfg(not(windows))]
        let name = "source_url.secret";
        self.profile_dir(profile_id).join(name)
    }

    fn portal_blob_path(&self, profile_id: &str) -> PathBuf {
        #[cfg(windows)]
        let name = "portal.dpapi";
        #[cfg(not(windows))]
        let name = "portal.secret";
        self.profile_dir(profile_id).join(name)
    }

    pub fn load_index(&self) -> Result<StoredIndex, AppError> {
        let path = self.index_path();
        if !path.is_file() {
            return Ok(StoredIndex::default());
        }
        let bytes = fs::read(&path).map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Storage,
                "无法读取配置索引文件",
            )
        })?;
        serde_json::from_slice(&bytes).map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Storage,
                "配置索引文件格式损坏",
            )
        })
    }

    pub fn save_index(&self, index: &StoredIndex) -> Result<(), AppError> {
        let bytes = serde_json::to_vec_pretty(index).map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Storage,
                "无法序列化配置索引",
            )
        })?;
        atomic_write(&self.index_path(), &bytes)
    }

    /// Only typed startup failures are persisted. Kernel output and arbitrary
    /// AppError messages cannot be supplied to this writer.
    pub fn load_startup_failures(&self) -> Vec<StartupFailure> {
        use std::io::Read;
        let Ok(file) = fs::File::open(self.root().join("startup-failures.json")) else {
            return Vec::new();
        };
        let mut failures: Vec<StartupFailure> =
            serde_json::from_reader(file.take(64 * 1024)).unwrap_or_default();
        failures.truncate(MAX_STARTUP_FAILURES);
        failures.retain(|failure| (0..=253402300799999).contains(&failure.timestamp_ms));
        failures
    }

    pub fn save_startup_failures(&self, failures: &[StartupFailure]) -> Result<(), AppError> {
        let path = self.root().join("startup-failures.json");
        if failures.is_empty() {
            return match fs::remove_file(path) {
                Ok(()) => Ok(()),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
                Err(_) => Err(AppError::new(
                    ErrorCode::Storage,
                    ErrorStage::Storage,
                    "无法删除启动诊断记录",
                )),
            };
        }
        let bytes =
            serde_json::to_vec_pretty(&failures[..failures.len().min(MAX_STARTUP_FAILURES)])
                .map_err(|_| {
                    AppError::new(
                        ErrorCode::Storage,
                        ErrorStage::Storage,
                        "无法保存启动诊断记录",
                    )
                })?;
        atomic_write(&path, &bytes)
    }

    pub fn load_preferences(&self) -> UserPreferences {
        let Some(mut prefs) = fs::read(self.prefs_path())
            .ok()
            .and_then(|b| serde_json::from_slice::<serde_json::Value>(&b).ok())
        else {
            return UserPreferences::default();
        };
        #[cfg(windows)]
        let (ip_routing, app_routing) = {
            let ip = prefs
                .as_object_mut()
                .and_then(|obj| obj.remove("ip_routing_dpapi"))
                .and_then(|value| hex::decode(value.as_str()?).ok())
                .and_then(|data| unprotect_current_user(&data).ok())
                .and_then(|data| serde_json::from_slice(&data).ok());
            let app = prefs
                .as_object_mut()
                .and_then(|obj| obj.remove("app_routing_dpapi"))
                .and_then(|value| hex::decode(value.as_str()?).ok())
                .and_then(|data| unprotect_current_user(&data).ok())
                .and_then(|data| serde_json::from_slice(&data).ok());
            (ip, app)
        };
        #[cfg(not(windows))]
        let (ip_routing, app_routing) = {
            if let Some(obj) = prefs.as_object_mut() {
                obj.remove("ip_routing_dpapi");
                obj.remove("app_routing_dpapi");
            }
            let ip = fs::read(self.ip_routing_path())
                .ok()
                .and_then(|data| serde_json::from_slice(&data).ok());
            let app = fs::read(self.app_routing_path())
                .ok()
                .and_then(|data| serde_json::from_slice(&data).ok());
            (ip, app)
        };
        let mut settings: UserPreferences = serde_json::from_value(prefs).unwrap_or_default();
        settings.ip_routing = ip_routing.unwrap_or_default();
        settings.app_routing = app_routing.unwrap_or_default();
        settings
    }

    pub fn save_preferences(&self, prefs: &UserPreferences) -> Result<(), AppError> {
        let invalid = |_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Storage,
                "无法序列化界面偏好设置",
            )
        };
        // Keep IPs and local app paths out of plaintext preferences and commit atomically.
        let mut stored = serde_json::to_value(prefs).map_err(invalid)?;
        let obj = stored.as_object_mut().expect("preferences are an object");
        obj.remove("ip_routing");
        obj.remove("app_routing");
        #[cfg(windows)]
        {
            if !prefs.ip_routing.rules.is_empty() {
                let bytes = serde_json::to_vec(&prefs.ip_routing).map_err(invalid)?;
                let encrypted = protect_current_user(&bytes)?;
                obj.insert("ip_routing_dpapi".into(), hex::encode(encrypted).into());
            }
            if !prefs.app_routing.rules.is_empty() {
                let bytes = serde_json::to_vec(&prefs.app_routing).map_err(invalid)?;
                let encrypted = protect_current_user(&bytes)?;
                obj.insert("app_routing_dpapi".into(), hex::encode(encrypted).into());
            }
        }
        #[cfg(not(windows))]
        {
            if !prefs.ip_routing.rules.is_empty() {
                let bytes = serde_json::to_vec(&prefs.ip_routing).map_err(invalid)?;
                atomic_write(&self.ip_routing_path(), &bytes)?;
            } else {
                let _ = fs::remove_file(self.ip_routing_path());
            }
            if !prefs.app_routing.rules.is_empty() {
                let bytes = serde_json::to_vec(&prefs.app_routing).map_err(invalid)?;
                atomic_write(&self.app_routing_path(), &bytes)?;
            } else {
                let _ = fs::remove_file(self.app_routing_path());
            }
        }
        let bytes = serde_json::to_vec_pretty(&stored).map_err(invalid)?;
        atomic_write(&self.prefs_path(), &bytes)
    }

    /// Persist raw config bytes protected for `(profile_id, revision)`.
    pub fn write_raw_config(
        &self,
        profile_id: &str,
        revision: u64,
        raw_bytes: &[u8],
    ) -> Result<(), AppError> {
        let dir = self.profile_dir(profile_id);
        ensure_private_dir(&dir)?;
        #[cfg(windows)]
        let payload = protect_current_user(raw_bytes)?;
        #[cfg(not(windows))]
        let payload = raw_bytes.to_vec();
        atomic_write(&self.raw_blob_path(profile_id, revision), &payload)
    }

    pub fn read_raw_config(&self, profile_id: &str, revision: u64) -> Result<Vec<u8>, AppError> {
        let path = self.raw_blob_path(profile_id, revision);
        reject_symlinks_or_reparse_points(&path)?;
        let stored = fs::read(path).map_err(|_| {
            AppError::new(
                ErrorCode::ProfileNotFound,
                ErrorStage::Storage,
                "未找到该配置修订版本的加密原文",
            )
        })?;
        #[cfg(windows)]
        {
            unprotect_current_user(&stored)
        }
        #[cfg(not(windows))]
        {
            Ok(stored)
        }
    }

    pub fn write_portal_session<T: Serialize>(
        &self,
        profile_id: &str,
        session: &T,
    ) -> Result<(), AppError> {
        let dir = self.profile_dir(profile_id);
        ensure_private_dir(&dir)?;
        let bytes = serde_json::to_vec(session).map_err(|_| portal_storage_error())?;
        #[cfg(windows)]
        let payload = protect_current_user(&bytes)?;
        #[cfg(not(windows))]
        let payload = bytes;
        atomic_write(&self.portal_blob_path(profile_id), &payload)
    }

    pub fn read_portal_session<T: serde::de::DeserializeOwned>(
        &self,
        profile_id: &str,
    ) -> Result<T, AppError> {
        let path = self.portal_blob_path(profile_id);
        reject_symlinks_or_reparse_points(&path).map_err(|_| portal_storage_error())?;
        let bytes = fs::read(path).map_err(|_| portal_storage_error())?;
        #[cfg(windows)]
        let plain = unprotect_current_user(&bytes)?;
        #[cfg(not(windows))]
        let plain = bytes;
        serde_json::from_slice(&plain).map_err(|_| portal_storage_error())
    }

    pub fn write_source_url(&self, profile_id: &str, raw_url: &str) -> Result<(), AppError> {
        let dir = self.profile_dir(profile_id);
        ensure_private_dir(&dir)?;
        #[cfg(windows)]
        let payload = protect_current_user(raw_url.as_bytes())?;
        #[cfg(not(windows))]
        let payload = raw_url.as_bytes().to_vec();
        atomic_write(&self.url_blob_path(profile_id), &payload)
    }

    pub fn read_source_url(&self, profile_id: &str) -> Result<Option<String>, AppError> {
        let path = self.url_blob_path(profile_id);
        if !path.is_file() {
            return Ok(None);
        }
        reject_symlinks_or_reparse_points(&path)?;
        let stored = fs::read(&path).map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Storage,
                "无法读取加密的远程配置地址",
            )
        })?;
        #[cfg(windows)]
        let plain = unprotect_current_user(&stored)?;
        #[cfg(not(windows))]
        let plain = stored;
        let s = String::from_utf8(plain).map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Storage,
                "解密后的来源地址不是有效 UTF-8",
            )
        })?;
        Ok(Some(s))
    }

    /// Store a verified rule-set binary in the content-addressed staging directory.
    pub fn store_staged_rule(&self, bytes: &[u8]) -> Result<(String, PathBuf), AppError> {
        let sha = hex::encode(Sha256::digest(bytes));
        let path = self.staged_rule_path(&sha);
        if !path.is_file() {
            if let Some(parent) = path.parent() {
                ensure_private_dir(parent).map_err(|_| {
                    AppError::new(
                        ErrorCode::Storage,
                        ErrorStage::RuleStage,
                        "无法创建规则快照缓存目录",
                    )
                })?;
            }
            atomic_write(&path, bytes)?;
        }
        Ok((sha, path))
    }

    /// Write a short-lived decrypted raw config copy inside the user staging dir so the runtime
    /// can read, verify SHA-256, and copy it into the session directory. Caller must delete promptly.
    pub fn write_ephemeral_handoff_file(
        &self,
        name: &str,
        bytes: &[u8],
    ) -> Result<EphemeralHandoffFile, AppError> {
        if !expected_handoff_name(name) {
            return Err(handoff_storage_error());
        }
        let dir = self.staging_dir().join("handoff");
        ensure_private_dir(&dir).map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Launch,
                "无法创建临时交接目录",
            )
        })?;
        reject_symlinks_or_reparse_points(&dir).map_err(|_| handoff_storage_error())?;
        let path = dir.join(name);
        let mut opts = fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(windows)]
        {
            opts.share_mode(1);
        }
        #[cfg(unix)]
        {
            opts.mode(0o600).custom_flags(libc::O_NOFOLLOW);
        }
        let mut file = opts.open(&path).map_err(|_| handoff_storage_error())?;
        #[cfg(unix)]
        {
            let locked = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_SH | libc::LOCK_NB) };
            if locked != 0 {
                drop(file);
                let _ = fs::remove_file(&path);
                return Err(handoff_storage_error());
            }
        }
        if let Err(_error) = file.write_all(bytes).and_then(|_| file.flush()) {
            drop(file);
            let _ = fs::remove_file(path);
            return Err(handoff_storage_error());
        }
        Ok(EphemeralHandoffFile {
            path,
            _file: Some(file),
        })
    }

    // Older local-proxy helpers persisted a separate database for each revision,
    // including revisions already pruned from the profile index.
    fn purge_legacy_caches(&self, ids: &[String]) -> Result<(), ()> {
        let root = self.root.join("caches");
        reject_symlinks_or_reparse_points(&root).map_err(|_| ())?;
        let entries = match fs::read_dir(root) {
            Ok(entries) => entries,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(_) => return Err(()),
        };
        for entry in entries {
            let entry = entry.map_err(|_| ())?;
            let name = entry.file_name();
            let Some((id, revision)) = name.to_str().and_then(|s| s.rsplit_once("-r")) else {
                continue;
            };
            if !ids.iter().any(|s| s == id) || revision.parse::<u64>().is_err() {
                continue;
            }
            let path = entry.path();
            reject_symlinks_or_reparse_points(&path).map_err(|_| ())?;
            fs::remove_dir_all(path).map_err(|_| ())?;
        }
        Ok(())
    }

    /// Remove only generated account paths, never a path supplied by an imported config.
    pub fn purge_portal_files(
        &self,
        profile_ids: &[String],
        rule_hashes: &std::collections::HashSet<String>,
    ) -> Result<(), AppError> {
        let mut failed = self.purge_legacy_caches(profile_ids).is_err();
        for id in profile_ids {
            if !id.strip_prefix("prf-").is_some_and(|suffix| {
                suffix.len() == 32 && suffix.bytes().all(|b| b.is_ascii_hexdigit())
            }) {
                failed = true;
                continue;
            }
            let dir = self.profile_dir(id);
            failed |= reject_symlinks_or_reparse_points(&dir).is_err()
                || fs::remove_dir_all(dir)
                    .is_err_and(|e| e.kind() != std::io::ErrorKind::NotFound);
        }
        for hash in rule_hashes {
            if hash.len() != 64 || !hash.bytes().all(|b| b.is_ascii_hexdigit()) {
                failed = true;
                continue;
            }
            let path = self.staged_rule_path(hash);
            failed |= reject_symlinks_or_reparse_points(&path).is_err()
                || fs::remove_file(path).is_err_and(|e| e.kind() != std::io::ErrorKind::NotFound);
        }
        if failed {
            return Err(AppError::new(
                ErrorCode::Storage,
                ErrorStage::Storage,
                "已退出账号，但部分旧缓存文件被占用未能删除，请关闭相关程序后重试",
            ));
        }
        Ok(())
    }

    pub fn has_local_recovery_ledger(&self) -> bool {
        !matches!(self.root.join("recovery.json").try_exists(), Ok(false))
    }

    /// Clear all local user data (profiles, encrypted tokens/URLs, caches, staged rules/updates,
    /// startup diagnostics, and preferences). Optionally removes the installed sing-box core as well.
    /// Never removes an active `recovery.json` ledger or its referenced session directory.
    pub fn purge_all_data(
        &self,
        clear_core: bool,
        keep_recovery_sessions: bool,
    ) -> Result<(), AppError> {
        let mut failed = false;

        if !remove_file_safe(&self.index_path()) {
            failed = true;
            let _ = self.save_index(&StoredIndex::default());
        }
        if !remove_file_safe(&self.prefs_path()) {
            failed = true;
            let _ = self.save_preferences(&UserPreferences::default());
        }
        #[cfg(not(windows))]
        {
            failed |= !remove_file_safe(&self.ip_routing_path());
            failed |= !remove_file_safe(&self.app_routing_path());
        }
        failed |= !remove_file_safe(&self.root.join("startup-failures.json"));

        failed |= !remove_dir_safe(&self.root.join("profiles"));
        failed |= !remove_dir_safe(&self.root.join("caches"));

        let staging = self.staging_dir();
        failed |= !remove_dir_safe(&staging.join("rules"));
        failed |= !remove_dir_safe(&staging.join("check"));
        failed |= !remove_dir_safe(&staging.join("updates"));
        failed |= !remove_dir_safe(&staging.join("handoff"));

        if !keep_recovery_sessions {
            failed |= !remove_dir_safe(&self.root.join("sessions"));
            let _ = remove_file_safe(&self.root.join("session.lock"));
        }

        if clear_core {
            failed |= !remove_dir_safe(&self.cores_dir());
            failed |= !remove_dir_safe(&staging.join("cores"));
            failed |= !remove_dir_safe(&staging);
        } else if reject_symlinks_or_reparse_points(&staging).is_ok() {
            let _ = fs::remove_dir(&staging);
        }

        if failed {
            return Err(AppError::new(
                ErrorCode::Storage,
                ErrorStage::Storage,
                "已清空登录状态、配置与设置，但仍有部分缓存文件被占用未能删除，请稍后重试",
            ));
        }
        Ok(())
    }

    pub fn delete_profile_files(&self, profile_id: &str) {
        let _ = fs::remove_dir_all(self.profile_dir(profile_id));
    }

    pub fn prune_old_revisions(
        &self,
        profile_id: &str,
        keep_current: u64,
        keep_last_good: Option<u64>,
    ) {
        let dir = self.profile_dir(profile_id);
        let Ok(entries) = fs::read_dir(&dir) else {
            return;
        };
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if let Some(rest) = name.strip_prefix("rev-") {
                let num_str = rest
                    .strip_suffix(".raw.dpapi")
                    .or_else(|| rest.strip_suffix(".raw.secret"));
                if let Some(num_str) = num_str {
                    if let Ok(rev) = num_str.parse::<u64>() {
                        if rev != keep_current && keep_last_good != Some(rev) {
                            let _ = fs::remove_file(entry.path());
                        }
                    }
                }
            }
        }
    }
}

fn clear_readonly_bit(path: &Path) {
    if let Ok(meta) = fs::metadata(path) {
        let mut perms = meta.permissions();
        if perms.readonly() {
            #[allow(clippy::permissions_set_readonly_false)]
            perms.set_readonly(false);
            let _ = fs::set_permissions(path, perms);
        }
    }
}

fn remove_file_safe(path: &Path) -> bool {
    if reject_symlinks_or_reparse_points(path).is_err() {
        return false;
    }
    match fs::remove_file(path) {
        Ok(()) => true,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => true,
        Err(_) => {
            clear_readonly_bit(path);
            match fs::remove_file(path) {
                Ok(()) => true,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => true,
                Err(_) => false,
            }
        }
    }
}

fn remove_dir_safe(dir: &Path) -> bool {
    if reject_symlinks_or_reparse_points(dir).is_err() {
        return false;
    }
    let entries = match fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return true,
        Err(_) => return false,
    };
    let mut ok = true;
    for entry in entries {
        let Ok(entry) = entry else {
            ok = false;
            continue;
        };
        let path = entry.path();
        if reject_symlinks_or_reparse_points(&path).is_err() {
            ok = false;
            continue;
        }
        let Ok(kind) = entry.file_type() else {
            ok = false;
            continue;
        };
        if kind.is_dir() {
            ok &= remove_dir_safe(&path);
        } else {
            ok &= remove_file_safe(&path);
        }
    }
    if ok {
        match fs::remove_dir(dir) {
            Ok(()) => true,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => true,
            Err(_) => {
                clear_readonly_bit(dir);
                match fs::remove_dir(dir) {
                    Ok(()) => true,
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => true,
                    Err(_) => false,
                }
            }
        }
    } else {
        false
    }
}

fn atomic_write(path: &Path, bytes: &[u8]) -> Result<(), AppError> {
    if path.is_file() && fs::read(path).ok().as_deref() == Some(bytes) {
        return Ok(());
    }
    if let Some(parent) = path.parent() {
        ensure_private_dir(parent).map_err(|_| {
            AppError::new(ErrorCode::Storage, ErrorStage::Storage, "无法创建父目录")
        })?;
    }
    let persist = || -> std::io::Result<()> {
        let mut tmp = tempfile::NamedTempFile::new_in(path.parent().unwrap_or(Path::new(".")))?;
        #[cfg(unix)]
        {
            fs::set_permissions(tmp.path(), fs::Permissions::from_mode(0o600))?;
        }
        tmp.write_all(bytes)?;
        tmp.as_file().sync_all()?;
        tmp.persist(path)?;
        Ok(())
    };
    persist().map_err(|_| {
        AppError::new(
            ErrorCode::Storage,
            ErrorStage::Storage,
            "无法原子保存本地数据，原文件已保留",
        )
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn handoff_files_are_guarded_while_live_and_swept_when_stale() {
        let dir = tempfile::tempdir().unwrap();
        let store = ProfileStore::new(dir.path().to_path_buf()).unwrap();
        let live = store
            .write_ephemeral_handoff_file("raw-live.json", b"secret")
            .unwrap();
        let live_path = dir.path().join("staging/handoff/raw-live.json");
        let second = ProfileStore::new(dir.path().to_path_buf()).unwrap();
        assert!(live_path.exists());
        drop(live);
        assert!(!live_path.exists());
        let stale_path = dir.path().join("staging/handoff/raw-stale.json");
        std::fs::write(&stale_path, b"secret").unwrap();
        std::fs::write(dir.path().join("staging/handoff/nonce-stale.txt"), b"nonce").unwrap();
        drop(ProfileStore::new(dir.path().to_path_buf()).unwrap());
        drop(second);
        assert!(!stale_path.exists());
        assert!(!dir.path().join("staging/handoff/nonce-stale.txt").exists());
    }

    #[cfg(windows)]
    #[test]
    fn replacement_failure_preserves_previous_index() {
        use std::os::windows::fs::OpenOptionsExt;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("index.json");
        atomic_write(&path, b"old").unwrap();
        let locked = fs::OpenOptions::new()
            .read(true)
            .share_mode(1)
            .open(&path)
            .unwrap();
        assert!(atomic_write(&path, b"new").is_err());
        drop(locked);
        assert_eq!(fs::read(&path).unwrap(), b"old");
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
        atomic_write(&path, b"new").unwrap();
        assert_eq!(fs::read(&path).unwrap(), b"new");
        let locked_same = fs::OpenOptions::new()
            .read(true)
            .share_mode(1)
            .open(&path)
            .unwrap();
        atomic_write(&path, b"new").unwrap();
        drop(locked_same);
    }

    #[cfg(unix)]
    #[test]
    fn unix_storage_enforces_private_permissions_and_rejects_symlinks() {
        use std::os::unix::fs::symlink;
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("chengliu-data");
        let store = ProfileStore::new(root.clone()).unwrap();
        assert_eq!(fs::metadata(&root).unwrap().permissions().mode() & 0o777, 0o700);
        let pid = "prf-0123456789abcdef0123456789abcdef";
        store.write_raw_config(pid, 1, b"{\"secret\":1}").unwrap();
        let blob = store.raw_blob_path(pid, 1);
        assert_eq!(fs::metadata(&blob).unwrap().permissions().mode() & 0o777, 0o600);
        assert_eq!(store.read_raw_config(pid, 1).unwrap(), b"{\"secret\":1}");

        let link = root.join("link-target");
        symlink(&blob, &link).unwrap();
        assert!(reject_symlinks_or_reparse_points(&link).is_err());
    }

    #[test]
    fn local_ip_rules_survive_restart_without_plaintext_addresses() {
        let dir = tempfile::tempdir().unwrap();
        let store = ProfileStore::new(dir.path().to_path_buf()).unwrap();
        let mut prefs = UserPreferences::default();
        prefs.ip_routing.rules.push(chengliu_contract::IpRule {
            cidr: "203.0.113.10/32".into(),
            target: chengliu_contract::IpTarget::Proxy,
        });
        store.save_preferences(&prefs).unwrap();
        assert!(!fs::read_to_string(store.prefs_path())
            .unwrap()
            .contains("203.0.113.10"));
        assert_eq!(store.load_preferences(), prefs);
        store.save_preferences(&UserPreferences::default()).unwrap();
        assert_eq!(store.load_preferences(), UserPreferences::default());
    }

    #[test]
    fn local_app_rules_survive_restart_without_plaintext_paths() {
        let dir = tempfile::tempdir().unwrap();
        let store = ProfileStore::new(dir.path().to_path_buf()).unwrap();
        let mut prefs = UserPreferences::default();
        prefs.app_routing.rules.push(chengliu_contract::AppRule {
            value: r"C:\Program Files\SecretApp\secret.exe".into(),
            match_kind: chengliu_contract::AppMatchKind::ProcessPath,
            target: chengliu_contract::AppRuleTarget::Proxy,
            label: Some("SecretApp".into()),
        });
        prefs.app_routing.fallback = Some(chengliu_contract::IpTarget::Direct);
        store.save_preferences(&prefs).unwrap();
        let raw = fs::read_to_string(store.prefs_path()).unwrap();
        assert!(!raw.contains("SecretApp"));
        assert!(!raw.contains("secret.exe"));
        assert_eq!(store.load_preferences(), prefs);
        store.save_preferences(&UserPreferences::default()).unwrap();
        assert_eq!(store.load_preferences(), UserPreferences::default());
    }

    #[test]
    fn purge_all_data_clears_user_data_and_respects_core_and_recovery_flags() {
        let dir = tempfile::tempdir().unwrap();
        let store = ProfileStore::new(dir.path().to_path_buf()).unwrap();

        let pid = "prf-0123456789abcdef0123456789abcdef";
        store.write_raw_config(pid, 1, b"{}").unwrap();
        store
            .write_source_url(pid, "https://example.invalid/sub")
            .unwrap();
        store.save_index(&StoredIndex::default()).unwrap();
        store
            .save_preferences(&UserPreferences {
                high_contrast: true,
                ..UserPreferences::default()
            })
            .unwrap();
        std::fs::write(dir.path().join("startup-failures.json"), b"[]").unwrap();
        let (_, staged_rule) = store.store_staged_rule(b"rule-bytes").unwrap();
        let check_file = store.staging_dir().join("check").join("c.json");
        std::fs::create_dir_all(check_file.parent().unwrap()).unwrap();
        std::fs::write(&check_file, b"{}").unwrap();
        let update_file = store.updates_dir().join("Chengliu-0.3.7-x64.msi");
        std::fs::create_dir_all(update_file.parent().unwrap()).unwrap();
        std::fs::write(&update_file, b"msi").unwrap();
        let cache_file = dir
            .path()
            .join("caches")
            .join(format!("{pid}-r1"))
            .join("cache.db");
        std::fs::create_dir_all(cache_file.parent().unwrap()).unwrap();
        std::fs::write(&cache_file, b"db").unwrap();

        let session_rule = dir
            .path()
            .join("sessions")
            .join("ses-1")
            .join("rules")
            .join("a.srs");
        std::fs::create_dir_all(session_rule.parent().unwrap()).unwrap();
        std::fs::write(&session_rule, b"srs").unwrap();
        let mut perms = fs::metadata(&session_rule).unwrap().permissions();
        perms.set_readonly(true);
        fs::set_permissions(&session_rule, perms).unwrap();

        let core_exe = store
            .cores_dir()
            .join("sing-box-1.14.9-windows-amd64")
            .join("sing-box.exe");
        std::fs::create_dir_all(core_exe.parent().unwrap()).unwrap();
        std::fs::write(&core_exe, b"exe").unwrap();
        let core_zip = store.core_zip_staging_path("sing-box.zip");
        std::fs::create_dir_all(core_zip.parent().unwrap()).unwrap();
        std::fs::write(&core_zip, b"zip").unwrap();
        let ledger = dir.path().join("recovery.json");
        std::fs::write(&ledger, b"{}").unwrap();

        assert!(store.has_local_recovery_ledger());
        store.purge_all_data(false, true).unwrap();

        assert!(!dir.path().join("index.json").exists());
        assert!(!dir.path().join("preferences.json").exists());
        assert!(!dir.path().join("startup-failures.json").exists());
        assert!(!dir.path().join("profiles").exists());
        assert!(!dir.path().join("caches").exists());
        assert!(!staged_rule.exists());
        assert!(!check_file.exists());
        assert!(!update_file.exists());
        assert!(core_exe.exists());
        assert!(core_zip.exists());
        assert!(ledger.exists());
        assert!(session_rule.exists());

        std::fs::remove_file(&ledger).unwrap();
        assert!(!store.has_local_recovery_ledger());
        store.purge_all_data(true, false).unwrap();

        assert!(!dir.path().join("sessions").exists());
        assert!(!store.cores_dir().exists());
        assert!(!store.staging_dir().exists());
    }
}
