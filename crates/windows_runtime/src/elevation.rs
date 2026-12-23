use crate::pipe_client::HelperPipeClient;
use crate::storage::ProfileStore;
use chengliu_contract::{AppError, ErrorCode, ErrorStage};
use chengliu_windows_helper::win_sec::{
    current_user_sid_string, reject_reparse_points, to_wide_null,
};
use rand::RngCore;
use sha2::{Digest, Sha256};
use std::ffi::OsStr;
use std::fs::{File, OpenOptions};
use std::os::windows::fs::OpenOptionsExt;
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;
use windows::core::PCWSTR;
use windows::Win32::Foundation::{CloseHandle, ERROR_CANCELLED};
use windows::Win32::System::LibraryLoader::{
    FindResourceW, LoadResource, LockResource, SizeofResource,
};
use windows::Win32::System::Threading::GetProcessId;
use windows::Win32::UI::Shell::{ShellExecuteExW, SEE_MASK_NOCLOSEPROCESS, SHELLEXECUTEINFOW};
use windows::Win32::UI::WindowsAndMessaging::SW_HIDE;

const RT_RCDATA: PCWSTR = PCWSTR(10u16 as _);
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

#[derive(Debug, Clone)]
pub enum HelperLaunchMode {
    /// Production Windows mode: launches `chengliu-helper.exe` via UAC (`ShellExecuteExW` `"runas"`).
    ElevatedUac { helper_exe: PathBuf },
    /// Automated non-elevated test mode: launches `chengliu-helper.exe` directly with a custom protected root.
    DirectForTests {
        helper_exe: PathBuf,
        protected_root: PathBuf,
    },
}

pub struct LaunchedHelper {
    pub pipe_name: String,
    pub session_id: String,
    pub client: HelperPipeClient,
}

/// Locate `chengliu-helper.exe` alongside the running client binary.
pub fn locate_helper_exe() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    let dir = exe.parent()?;
    Some(dir.join("chengliu-helper.exe"))
}

/// Spawn a short-lived helper instance, pass a one-time 32-byte nonce via user-private file,
/// and connect & authenticate over the restricted Named Pipe.
pub fn launch_helper(
    mode: &HelperLaunchMode,
    store: &ProfileStore,
    session_id: &str,
) -> Result<LaunchedHelper, AppError> {
    launch_helper_with_privilege(mode, store, session_id, true)
}

/// Returns true when the on-demand restricted Windows TUN service is installed,
/// verified against the embedded helper digest, and startable without UAC.
pub fn is_tun_service_available(mode: &HelperLaunchMode) -> bool {
    match mode {
        HelperLaunchMode::ElevatedUac { helper_exe } => {
            crate::service_client::probe_verified_tun_service_cached(helper_exe)
        }
        HelperLaunchMode::DirectForTests { .. } => false,
    }
}

/// Try to connect to the verified on-demand Windows TUN service without triggering UAC.
/// Returns `Ok(None)` when the service is not installed or unavailable.
pub fn try_connect_tun_service(
    mode: &HelperLaunchMode,
    session_id: &str,
) -> Result<Option<LaunchedHelper>, AppError> {
    match mode {
        HelperLaunchMode::ElevatedUac { helper_exe } => {
            crate::service_client::connect_verified_tun_service(helper_exe, session_id)
        }
        HelperLaunchMode::DirectForTests { .. } => Ok(None),
    }
}

/// Spawn `chengliu-helper.exe`, preferring the verified on-demand Windows TUN service
/// (zero UAC) when `elevate == true`, and falling back to UAC (`runas`) when no matching
/// service is installed. LocalProxy mode spawns unprivileged in the current user session.
pub fn launch_helper_with_privilege(
    mode: &HelperLaunchMode,
    store: &ProfileStore,
    session_id: &str,
    elevate: bool,
) -> Result<LaunchedHelper, AppError> {
    if elevate {
        if let HelperLaunchMode::ElevatedUac { helper_exe } = mode {
            if let Some(launched) =
                crate::service_client::connect_verified_tun_service(helper_exe, session_id)?
            {
                return Ok(launched);
            }
        }
    }
    // Hold a read-only sharing lock through process creation and authentication.
    let _helper_guard = match mode {
        HelperLaunchMode::ElevatedUac { helper_exe } => Some(verify_helper(helper_exe)?),
        HelperLaunchMode::DirectForTests { helper_exe, .. } => {
            ensure_helper_exists(helper_exe)?;
            None
        }
    };
    let mut nonce = [0u8; 32];
    rand::rng().fill_bytes(&mut nonce);
    let nonce_hex = hex::encode(nonce);

    let safe_sid: String = session_id
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
        .take(48)
        .collect();
    let pipe_name = format!(r"\\.\pipe\chengliu-helper-{safe_sid}");
    let owner_sid = current_user_sid_string()?;
    let my_pid = std::process::id();

    let nonce_handoff = store
        .write_ephemeral_handoff_file(&format!("nonce-{safe_sid}.txt"), nonce_hex.as_bytes())?;
    let nonce_file = nonce_handoff.path().to_path_buf();

    let launch = match mode {
        HelperLaunchMode::ElevatedUac { helper_exe } if elevate => {
            let params = format!(
                "--pipe \"{}\" --session-id \"{}\" --nonce-file \"{}\" --owner-sid \"{}\" --expected-pid {}",
                pipe_name,
                session_id,
                nonce_file.display(),
                owner_sid,
                my_pid
            );
            spawn_uac_elevated(helper_exe, &params)
        }
        HelperLaunchMode::ElevatedUac { helper_exe } => spawn_direct_helper(
            helper_exe,
            &pipe_name,
            session_id,
            &nonce_file,
            &owner_sid,
            my_pid,
            store.root(),
        ),
        HelperLaunchMode::DirectForTests {
            helper_exe,
            protected_root,
        } => spawn_direct_helper(
            helper_exe,
            &pipe_name,
            session_id,
            &nonce_file,
            &owner_sid,
            my_pid,
            protected_root,
        ),
    };
    let pid = launch.inspect_err(|_| {
        let _ = std::fs::remove_file(&nonce_file);
    })?;

    let client = HelperPipeClient::connect_and_handshake(
        &pipe_name,
        session_id,
        &nonce_hex,
        pid,
        Duration::from_secs(12),
    );
    let _ = std::fs::remove_file(&nonce_file);

    let client = client?;
    Ok(LaunchedHelper {
        pipe_name,
        session_id: session_id.to_string(),
        client,
    })
}

fn spawn_direct_helper(
    helper_exe: &Path,
    pipe_name: &str,
    session_id: &str,
    nonce_file: &Path,
    owner_sid: &str,
    my_pid: u32,
    protected_root: &Path,
) -> Result<u32, AppError> {
    let mut cmd = Command::new(helper_exe);
    cmd.args([
        "--pipe",
        pipe_name,
        "--session-id",
        session_id,
        "--nonce-file",
        &nonce_file.to_string_lossy(),
        "--owner-sid",
        owner_sid,
        "--expected-pid",
        &my_pid.to_string(),
        "--protected-root",
        &protected_root.to_string_lossy(),
    ])
    .creation_flags(CREATE_NO_WINDOW);
    cmd.spawn().map(|child| child.id()).map_err(|_| {
        AppError::new(
            ErrorCode::ElevationFailed,
            ErrorStage::Privilege,
            "无法启动后台助手程序，请确认安装包完整或安全软件未拦截",
        )
    })
}

fn integrity_error() -> AppError {
    AppError::new(
        ErrorCode::CoreIntegrityFailed,
        ErrorStage::Privilege,
        "后台助手程序版本不匹配，请重新下载安装澄流。",
    )
}

// The installer embeds the final helper SHA-256 in the
// runner's RCDATA. NULL selects the host executable, never a sidecar file.
fn embedded_helper_digest() -> Option<[u8; 32]> {
    unsafe {
        let resource = FindResourceW(None, windows::core::w!("CHENGLIU_HELPER_SHA256"), RT_RCDATA);
        if resource.is_invalid() || SizeofResource(None, resource) != 32 {
            return None;
        }
        let bytes = LockResource(LoadResource(None, resource).ok()?).cast::<[u8; 32]>();
        bytes.as_ref().copied()
    }
}

pub(crate) fn verify_helper(path: &Path) -> Result<File, AppError> {
    ensure_helper_exists(path)?;
    if !path.is_absolute() || locate_helper_exe().as_deref() != Some(path) {
        return Err(integrity_error());
    }
    reject_reparse_points(path)?;
    lock_and_check_digest(path, embedded_helper_digest().ok_or_else(integrity_error)?)
}

fn lock_and_check_digest(path: &Path, expected: [u8; 32]) -> Result<File, AppError> {
    let mut file = OpenOptions::new()
        .read(true)
        .share_mode(1) // FILE_SHARE_READ
        .open(path)
        .map_err(|_| integrity_error())?;
    let mut hash = Sha256::new();
    std::io::copy(&mut file, &mut hash).map_err(|_| integrity_error())?;
    if <[u8; 32]>::from(hash.finalize()) != expected {
        return Err(integrity_error());
    }
    Ok(file)
}

fn ensure_helper_exists(path: &Path) -> Result<(), AppError> {
    if !path.is_file() {
        return Err(AppError::new(
            ErrorCode::ElevationFailed,
            ErrorStage::Privilege,
            "安装目录中缺少后台助手程序（chengliu-helper.exe），请重新安装澄流",
        ));
    }
    Ok(())
}

fn spawn_uac_elevated(exe: &Path, params: &str) -> Result<u32, AppError> {
    let verb = to_wide_null(OsStr::new("runas"));
    let file = to_wide_null(exe.as_os_str());
    let args = to_wide_null(OsStr::new(params));
    let dir = exe
        .parent()
        .map(|p| to_wide_null(p.as_os_str()))
        .unwrap_or_else(|| to_wide_null(OsStr::new(".")));

    unsafe {
        let mut sei = SHELLEXECUTEINFOW {
            cbSize: std::mem::size_of::<SHELLEXECUTEINFOW>() as u32,
            fMask: SEE_MASK_NOCLOSEPROCESS,
            lpVerb: PCWSTR(verb.as_ptr()),
            lpFile: PCWSTR(file.as_ptr()),
            lpParameters: PCWSTR(args.as_ptr()),
            lpDirectory: PCWSTR(dir.as_ptr()),
            nShow: SW_HIDE.0,
            ..Default::default()
        };

        if let Err(err) = ShellExecuteExW(&mut sei) {
            if err.code() == ERROR_CANCELLED.to_hresult() {
                return Err(AppError::new(
                    ErrorCode::ElevationDenied,
                    ErrorStage::Privilege,
                    "已取消管理员授权，本次连接已停止。",
                )
                .retryable(true));
            }
            return Err(AppError::new(
                ErrorCode::ElevationFailed,
                ErrorStage::Privilege,
                "无法获取管理员权限启动后台助手，请检查 Windows 权限设置或安全软件拦截。",
            )
            .retryable(true));
        }

        let process = std::ptr::addr_of!(sei.hProcess).read_unaligned();
        if process.is_invalid() {
            return Err(integrity_error());
        }
        let pid = GetProcessId(process);
        let _ = CloseHandle(process);
        if pid == 0 {
            return Err(integrity_error());
        }
        Ok(pid)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn helper_is_pinned_and_cannot_be_overwritten_during_launch() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("helper.exe");
        std::fs::write(&path, b"original").unwrap();
        let digest = Sha256::digest(b"original").into();
        let guard = lock_and_check_digest(&path, digest).unwrap();
        assert!(std::fs::write(&path, b"substitute").is_err());
        drop(guard);
        std::fs::write(&path, b"substitute").unwrap();
        assert_eq!(
            lock_and_check_digest(&path, digest).unwrap_err().code,
            ErrorCode::CoreIntegrityFailed
        );
    }
}
