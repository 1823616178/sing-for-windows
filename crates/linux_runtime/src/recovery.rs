use crate::net_probe::tun_interface_exists;
use chengliu_contract::{AppError, ErrorCode, ErrorStage, ProxyMode, RecoveryItem};
use chengliu_storage::reject_symlinks_or_reparse_points;
use serde::{Deserialize, Serialize};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LinuxRecoveryLedger {
    pub session_id: String,
    pub profile_id: String,
    pub revision: u64,
    pub kernel_pid: u32,
    pub proxy_mode: ProxyMode,
    pub tun_interface: Option<String>,
    pub session_dir: String,
    pub started_at_ms: i64,
}

pub fn ledger_path(root: &Path) -> PathBuf {
    root.join("recovery.json")
}

pub fn persist_ledger(root: &Path, ledger: &LinuxRecoveryLedger) -> Result<(), AppError> {
    let path = ledger_path(root);
    reject_symlinks_or_reparse_points(&path)?;
    let bytes = serde_json::to_vec_pretty(ledger).map_err(|_| {
        AppError::new(
            ErrorCode::Storage,
            ErrorStage::Launch,
            "无法序列化 Linux 会话恢复账本",
        )
    })?;
    let mut tmp = tempfile::NamedTempFile::new_in(root).map_err(|_| {
        AppError::new(
            ErrorCode::Storage,
            ErrorStage::Launch,
            "无法创建恢复账本临时文件",
        )
    })?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(tmp.path(), fs::Permissions::from_mode(0o600));
    }
    tmp.write_all(&bytes)
        .and_then(|_| tmp.as_file().sync_all())
        .map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Launch,
                "无法写入恢复账本文件",
            )
        })?;
    tmp.persist(&path).map_err(|_| {
        AppError::new(
            ErrorCode::Storage,
            ErrorStage::Launch,
            "无法原子落盘恢复账本文件",
        )
    })?;
    Ok(())
}

pub fn remove_ledger(root: &Path) -> Result<(), AppError> {
    let path = ledger_path(root);
    match fs::remove_file(&path) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(_) => Err(AppError::new(
            ErrorCode::Storage,
            ErrorStage::Recovery,
            "无法移除恢复账本文件",
        )),
    }
}

/// Inspect and best-effort clean up any residual session recorded in `recovery.json`.
/// Never kills unrelated processes or removes unrelated network interfaces.
pub fn inspect_and_recover(root: &Path) -> Result<Vec<RecoveryItem>, AppError> {
    let path = ledger_path(root);
    if matches!(path.try_exists(), Ok(false)) {
        return Ok(Vec::new());
    }
    reject_symlinks_or_reparse_points(&path)?;
    let Ok(bytes) = fs::read(&path) else {
        return Ok(vec![RecoveryItem {
            category: "ledger".into(),
            identifier: "recovery.json".into(),
            description: "发现无法读取的恢复账本文件，请手动检查残留会话".into(),
            owned_by_session: true,
            modified_externally: false,
        }]);
    };
    let Ok(ledger) = serde_json::from_slice::<LinuxRecoveryLedger>(&bytes) else {
        return Ok(vec![RecoveryItem {
            category: "ledger".into(),
            identifier: "recovery.json".into(),
            description: "恢复账本格式损坏，请核查是否存在残留内核或网卡".into(),
            owned_by_session: true,
            modified_externally: false,
        }]);
    };

    let mut residuals = Vec::new();

    #[cfg(target_os = "linux")]
    {
        if is_owned_session_process(ledger.kernel_pid, &ledger.session_dir) {
            let pid = ledger.kernel_pid as libc::pid_t;
            unsafe {
                let _ = libc::kill(-pid, libc::SIGTERM);
                let _ = libc::kill(pid, libc::SIGTERM);
            }
            for _ in 0..30 {
                if !is_owned_session_process(ledger.kernel_pid, &ledger.session_dir) {
                    break;
                }
                std::thread::sleep(std::time::Duration::from_millis(100));
            }
            if is_owned_session_process(ledger.kernel_pid, &ledger.session_dir) {
                unsafe {
                    let _ = libc::kill(-pid, libc::SIGKILL);
                    let _ = libc::kill(pid, libc::SIGKILL);
                }
                std::thread::sleep(std::time::Duration::from_millis(200));
            }
            if is_owned_session_process(ledger.kernel_pid, &ledger.session_dir) {
                residuals.push(RecoveryItem {
                    category: "process".into(),
                    identifier: format!("pid:{}", ledger.kernel_pid),
                    description: format!(
                        "上次会话的内核进程（PID {}）仍在运行且未能自动终止",
                        ledger.kernel_pid
                    ),
                    owned_by_session: true,
                    modified_externally: false,
                });
            }
        }
    }

    // Remove temporary session directory only if it resides inside `<root>/sessions/`.
    let sessions_root = root.join("sessions");
    let sess_path = PathBuf::from(&ledger.session_dir);
    if sess_path.starts_with(&sessions_root) && sess_path.exists() {
        let _ = fs::remove_dir_all(&sess_path);
        if sess_path.exists() {
            residuals.push(RecoveryItem {
                category: "storage".into(),
                identifier: "session_dir".into(),
                description: "未能清理上次会话的临时配置目录".into(),
                owned_by_session: true,
                modified_externally: false,
            });
        }
    }

    if ledger.proxy_mode == ProxyMode::Tun {
        if let Some(ref iface) = ledger.tun_interface {
            if tun_interface_exists(iface) {
                residuals.push(RecoveryItem {
                    category: "tun_interface".into(),
                    identifier: iface.clone(),
                    description: format!(
                        "检测到上次会话的 TUN 网卡 `{iface}` 仍未卸载，请核查权限或手动删除"
                    ),
                    owned_by_session: true,
                    modified_externally: false,
                });
            }
        }
    }

    if residuals.is_empty() {
        let _ = remove_ledger(root);
    }

    Ok(residuals)
}

#[cfg(target_os = "linux")]
fn is_owned_session_process(pid: u32, session_dir: &str) -> bool {
    if pid == 0 || session_dir.is_empty() {
        return false;
    }
    let cmdline_path = format!("/proc/{pid}/cmdline");
    let Ok(bytes) = fs::read(cmdline_path) else {
        return false;
    };
    let text = String::from_utf8_lossy(&bytes);
    text.contains("sing-box") && text.contains(session_dir)
}

/// Exclusive process lock preventing two `chengliu-tui` instances from concurrently
/// managing sessions inside the same data directory.
pub struct InstanceLock {
    #[cfg(unix)]
    _file: fs::File,
    #[cfg(not(unix))]
    _marker: (),
}

impl InstanceLock {
    /// Probe an existing lock without creating a directory, truncating the PID or running recovery.
    pub fn ensure_idle(data_root: &Path) -> Result<(), AppError> {
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            use std::os::unix::io::AsRawFd;
            let path = data_root.join("instance.lock");
            reject_symlinks_or_reparse_points(&path)?;
            let file = match fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                .open(path)
            {
                Ok(file) => file,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
                Err(_) => {
                    return Err(AppError::new(
                        ErrorCode::Storage,
                        ErrorStage::Storage,
                        "无法读取实例锁，请检查数据目录权限",
                    ))
                }
            };
            if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_SH | libc::LOCK_NB) } != 0 {
                return Err(AppError::new(
                    ErrorCode::Busy,
                    ErrorStage::Launch,
                    "该数据目录已有后台实例，控制服务无法访问，请核对 --socket 和运行用户",
                ));
            }
        }
        #[cfg(not(unix))]
        let _ = data_root;
        Ok(())
    }

    pub fn acquire(data_root: &Path) -> Result<Self, AppError> {
        fs::create_dir_all(data_root).map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Storage,
                "无法创建数据目录用于实例锁",
            )
        })?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            use std::os::unix::io::AsRawFd;
            let lock_path = data_root.join("instance.lock");
            reject_symlinks_or_reparse_points(&lock_path)?;
            let mut file = fs::OpenOptions::new()
                .create(true)
                .truncate(false)
                .read(true)
                .write(true)
                .mode(0o600)
                .custom_flags(libc::O_NOFOLLOW)
                .open(&lock_path)
                .map_err(|_| {
                    AppError::new(
                        ErrorCode::Storage,
                        ErrorStage::Launch,
                        "无法打开实例互斥锁文件",
                    )
                })?;
            let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
            if rc != 0 {
                let existing = fs::read_to_string(&lock_path).unwrap_or_default();
                let pid_hint = existing.trim();
                let msg = if pid_hint.is_empty() {
                    "检测到另一个澄流 TUI 实例正在使用同一数据目录，请先退出后再启动".to_string()
                } else {
                    format!(
                        "检测到另一个澄流 TUI 实例（PID {pid_hint}）正在使用同一数据目录，请先退出或使用 --data-dir 指定独立目录"
                    )
                };
                return Err(AppError::new(ErrorCode::Busy, ErrorStage::Launch, msg));
            }
            let _ = file.set_len(0);
            let _ = writeln!(file, "{}", std::process::id());
            let _ = file.sync_all();
            Ok(Self { _file: file })
        }
        #[cfg(not(unix))]
        {
            Ok(Self { _marker: () })
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ledger_round_trip_and_clean_recovery() {
        let dir = tempfile::tempdir().unwrap();
        let sess_dir = dir.path().join("sessions").join("ses-test");
        fs::create_dir_all(&sess_dir).unwrap();
        let ledger = LinuxRecoveryLedger {
            session_id: "ses-test".into(),
            profile_id: "prf-1".into(),
            revision: 1,
            kernel_pid: 999_999_999,
            proxy_mode: ProxyMode::LocalProxy,
            tun_interface: None,
            session_dir: sess_dir.to_string_lossy().into_owned(),
            started_at_ms: 12345,
        };
        persist_ledger(dir.path(), &ledger).unwrap();
        assert!(ledger_path(dir.path()).is_file());
        let residuals = inspect_and_recover(dir.path()).unwrap();
        assert!(residuals.is_empty());
        assert!(!sess_dir.exists());
        assert!(!ledger_path(dir.path()).exists());
    }
}
