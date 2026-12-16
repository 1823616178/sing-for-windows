use crate::pipe_client::HelperPipeClient;
use crate::storage::ProfileStore;
use chengliu_contract::{AppError, ErrorCode, ErrorStage};
use chengliu_windows_helper::win_sec::{current_user_sid_string, to_wide_null};
use rand::RngCore;
use std::ffi::OsStr;
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;
use windows::core::PCWSTR;
use windows::Win32::Foundation::{CloseHandle, GetLastError, ERROR_CANCELLED};
use windows::Win32::UI::Shell::{ShellExecuteExW, SEE_MASK_NOCLOSEPROCESS, SHELLEXECUTEINFOW};
use windows::Win32::UI::WindowsAndMessaging::SW_HIDE;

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
    let candidate = dir.join("chengliu-helper.exe");
    if candidate.is_file() {
        return Some(candidate);
    }
    None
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

/// Spawn `chengliu-helper.exe`, elevating via UAC only when `elevate == true` (TUN mode).
/// LocalProxy mode spawns unprivileged in the current user session with `--protected-root`
/// pointing at `store.root()`, avoiding UAC prompts and ensuring HKCU system proxy access.
pub fn launch_helper_with_privilege(
    mode: &HelperLaunchMode,
    store: &ProfileStore,
    session_id: &str,
    elevate: bool,
) -> Result<LaunchedHelper, AppError> {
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

    let nonce_file = store
        .write_ephemeral_handoff_file(&format!("nonce-{safe_sid}.txt"), nonce_hex.as_bytes())?;

    match mode {
        HelperLaunchMode::ElevatedUac { helper_exe } if elevate => {
            ensure_helper_exists(helper_exe)?;
            let params = format!(
                "--pipe \"{}\" --session-id \"{}\" --nonce-file \"{}\" --owner-sid \"{}\" --expected-pid {}",
                pipe_name,
                session_id,
                nonce_file.display(),
                owner_sid,
                my_pid
            );
            spawn_uac_elevated(helper_exe, &params).inspect_err(|_e| {
                let _ = std::fs::remove_file(&nonce_file);
            })?;
        }
        HelperLaunchMode::ElevatedUac { helper_exe } => {
            ensure_helper_exists(helper_exe)?;
            spawn_direct_helper(
                helper_exe,
                &pipe_name,
                session_id,
                &nonce_file,
                &owner_sid,
                my_pid,
                store.root(),
            )?;
        }
        HelperLaunchMode::DirectForTests {
            helper_exe,
            protected_root,
        } => {
            ensure_helper_exists(helper_exe)?;
            spawn_direct_helper(
                helper_exe,
                &pipe_name,
                session_id,
                &nonce_file,
                &owner_sid,
                my_pid,
                protected_root,
            )?;
        }
    }

    let client = HelperPipeClient::connect_and_handshake(
        &pipe_name,
        session_id,
        &nonce_hex,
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
) -> Result<(), AppError> {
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
    cmd.spawn().map_err(|_| {
        let _ = std::fs::remove_file(nonce_file);
        AppError::new(
            ErrorCode::ElevationFailed,
            ErrorStage::Privilege,
            "无法启动本地助手进程",
        )
    })?;
    Ok(())
}

fn ensure_helper_exists(path: &Path) -> Result<(), AppError> {
    if !path.is_file() {
        return Err(AppError::new(
            ErrorCode::ElevationFailed,
            ErrorStage::Privilege,
            "未找到受信任的 chengliu-helper.exe 助手程序，请重新构建或安装应用",
        ));
    }
    Ok(())
}

fn spawn_uac_elevated(exe: &Path, params: &str) -> Result<(), AppError> {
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

        if ShellExecuteExW(&mut sei).is_err() {
            let err = GetLastError();
            if err == ERROR_CANCELLED {
                return Err(AppError::new(
                    ErrorCode::ElevationDenied,
                    ErrorStage::Privilege,
                    "未获得创建虚拟网卡的权限。网络设置未更改。",
                )
                .retryable(true));
            }
            return Err(AppError::new(
                ErrorCode::ElevationFailed,
                ErrorStage::Privilege,
                "请求管理员权限启动助手失败，网络设置未更改。",
            )
            .retryable(true));
        }

        if !sei.hProcess.is_invalid() {
            let _ = CloseHandle(sei.hProcess);
        }
        Ok(())
    }
}
