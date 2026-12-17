use crate::session::HelperController;
use crate::win_job::ensure_hidden_console_for_ctrl_break;
use crate::win_sec::{
    current_user_sid_string, harden_dll_search, harden_protected_directory,
    named_pipe_client_user_sid, reject_reparse_points, to_wide_null, verify_service_pipe_client,
    OwnedSecurityDescriptor, TUN_SERVICE_PIPE_SDDL, TUN_SERVICE_SDDL,
};
use chengliu_contract::{
    encode_ipc_frame, validate_ipc_frame_len, AppError, ErrorCode, ErrorStage, HelperRequest,
    HelperResponse, IPC_PROTOCOL_VERSION, TUN_SERVICE_NAME, TUN_SERVICE_PIPE_NAME,
};
use sha2::{Digest, Sha256};
use std::ffi::{c_void, OsStr};
use std::fs::File;
use std::os::windows::io::AsRawHandle;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::windows::named_pipe::{NamedPipeServer, ServerOptions};
use tokio::sync::watch;
use tokio::time::timeout;
use windows::core::{PCWSTR, PWSTR};
use windows::Win32::Foundation::{ERROR_CALL_NOT_IMPLEMENTED, HANDLE, NO_ERROR};
use windows::Win32::Security::{DACL_SECURITY_INFORMATION, SECURITY_ATTRIBUTES};
use windows::Win32::Storage::FileSystem::WRITE_DAC;
use windows::Win32::System::Registry::{
    RegCloseKey, RegOpenKeyExW, RegQueryValueExW, HKEY, HKEY_LOCAL_MACHINE, KEY_READ, REG_DWORD,
    REG_VALUE_TYPE,
};
use windows::Win32::System::Services::{
    ChangeServiceConfig2W, CloseServiceHandle, OpenSCManagerW, OpenServiceW,
    RegisterServiceCtrlHandlerExW, SetServiceObjectSecurity, SetServiceStatus,
    StartServiceCtrlDispatcherW, SC_MANAGER_CONNECT, SERVICE_ACCEPT_PRESHUTDOWN,
    SERVICE_ACCEPT_SHUTDOWN, SERVICE_ACCEPT_STOP, SERVICE_CHANGE_CONFIG,
    SERVICE_CONFIG_DESCRIPTION, SERVICE_CONFIG_PRESHUTDOWN_INFO, SERVICE_CONFIG_SERVICE_SID_INFO,
    SERVICE_CONTROL_INTERROGATE, SERVICE_CONTROL_PRESHUTDOWN, SERVICE_CONTROL_SHUTDOWN,
    SERVICE_CONTROL_STOP, SERVICE_DESCRIPTIONW, SERVICE_PRESHUTDOWN_INFO, SERVICE_RUNNING,
    SERVICE_SID_INFO, SERVICE_SID_TYPE_UNRESTRICTED, SERVICE_START_PENDING, SERVICE_STATUS,
    SERVICE_STATUS_CURRENT_STATE, SERVICE_STATUS_HANDLE, SERVICE_STOPPED, SERVICE_STOP_PENDING,
    SERVICE_TABLE_ENTRYW, SERVICE_WIN32_OWN_PROCESS,
};

/// Grace period the demand-start TUN service stays warm after a client disconnects
/// before cleanly exiting to zero background resource usage.
pub const DEFAULT_SERVICE_IDLE_TIMEOUT: Duration = Duration::from_secs(45);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(5);

struct ServiceRuntimeGlobals {
    status_handle: SERVICE_STATUS_HANDLE,
    shutdown_tx: watch::Sender<bool>,
}

// Win32 SERVICE_STATUS_HANDLE is an opaque handle safe to send across SCM callbacks.
unsafe impl Send for ServiceRuntimeGlobals {}
unsafe impl Sync for ServiceRuntimeGlobals {}

static SERVICE_GLOBALS: OnceLock<Mutex<Option<ServiceRuntimeGlobals>>> = OnceLock::new();

#[derive(Debug, Clone)]
pub struct ServicePipeConfig {
    pub pipe_name: String,
    pub protected_root: PathBuf,
    pub allowed_client_exe: PathBuf,
    pub expected_self_sha256: Option<[u8; 32]>,
    pub idle_timeout: Duration,
    pub allow_session_zero_for_tests: bool,
}

/// Apply language-independent hardened SDDL, description, SID type, and preshutdown
/// timeout to `ChengliuTunService`. Invoked elevated by the MSI installer after `InstallServices`.
pub fn configure_service_acl() -> Result<(), AppError> {
    let svc_name = to_wide_null(OsStr::new(TUN_SERVICE_NAME));
    let sd = OwnedSecurityDescriptor::from_sddl(TUN_SERVICE_SDDL)?;
    let mut desc_w = to_wide_null(OsStr::new(
        "按需为澄流桌面客户端提供受限的 TUN 虚拟网卡生命周期管理，空闲时自动退出。",
    ));

    unsafe {
        let scm =
            OpenSCManagerW(PCWSTR::null(), PCWSTR::null(), SC_MANAGER_CONNECT).map_err(|_| {
                AppError::new(
                    ErrorCode::ElevationFailed,
                    ErrorStage::Privilege,
                    "无法连接 Windows 服务控制管理器 (SCM)",
                )
            })?;
        let svc = OpenServiceW(
            scm,
            PCWSTR(svc_name.as_ptr()),
            WRITE_DAC.0 | SERVICE_CHANGE_CONFIG,
        );
        let svc = match svc {
            Ok(h) => h,
            Err(_) => {
                let _ = CloseServiceHandle(scm);
                return Err(AppError::new(
                    ErrorCode::ElevationFailed,
                    ErrorStage::Privilege,
                    "无法打开澄流 TUN 服务配置句柄",
                ));
            }
        };

        let dacl_res = SetServiceObjectSecurity(svc, DACL_SECURITY_INFORMATION, sd.as_raw());

        let desc = SERVICE_DESCRIPTIONW {
            lpDescription: PWSTR(desc_w.as_mut_ptr()),
        };
        let _ = ChangeServiceConfig2W(
            svc,
            SERVICE_CONFIG_DESCRIPTION,
            Some((&desc as *const SERVICE_DESCRIPTIONW).cast()),
        );

        let sid_info = SERVICE_SID_INFO {
            dwServiceSidType: SERVICE_SID_TYPE_UNRESTRICTED,
        };
        let _ = ChangeServiceConfig2W(
            svc,
            SERVICE_CONFIG_SERVICE_SID_INFO,
            Some((&sid_info as *const SERVICE_SID_INFO).cast()),
        );

        let preshutdown = SERVICE_PRESHUTDOWN_INFO {
            dwPreshutdownTimeout: 15_000,
        };
        let _ = ChangeServiceConfig2W(
            svc,
            SERVICE_CONFIG_PRESHUTDOWN_INFO,
            Some((&preshutdown as *const SERVICE_PRESHUTDOWN_INFO).cast()),
        );

        let _ = CloseServiceHandle(svc);
        let _ = CloseServiceHandle(scm);

        dacl_res.map_err(|_| {
            AppError::new(
                ErrorCode::ElevationFailed,
                ErrorStage::Privilege,
                "无法应用澄流 TUN 服务受限访问控制列表",
            )
        })?;
    }

    // Secure the elevated runtime root at install time so no later session inherits
    // a permissive ACL. The helper re-verifies this on every start.
    harden_protected_directory(&HelperController::default_protected_root())
}

/// Entrypoint when launched by Windows SCM (`chengliu-helper.exe --service`).
pub fn run_windows_service() -> Result<(), AppError> {
    harden_dll_search();
    let mut name_wide = to_wide_null(OsStr::new(TUN_SERVICE_NAME));
    let table = [
        SERVICE_TABLE_ENTRYW {
            lpServiceName: PWSTR(name_wide.as_mut_ptr()),
            lpServiceProc: Some(service_main),
        },
        SERVICE_TABLE_ENTRYW::default(),
    ];
    unsafe {
        StartServiceCtrlDispatcherW(table.as_ptr()).map_err(|_| {
            AppError::new(
                ErrorCode::ElevationFailed,
                ErrorStage::Privilege,
                "无法注册 Windows 服务调度入口（仅允许由系统服务管理器启动）",
            )
        })
    }
}

fn report_status(
    handle: SERVICE_STATUS_HANDLE,
    state: SERVICE_STATUS_CURRENT_STATE,
    controls: u32,
    exit_code: u32,
    wait_hint_ms: u32,
) {
    let status = SERVICE_STATUS {
        dwServiceType: SERVICE_WIN32_OWN_PROCESS,
        dwCurrentState: state,
        dwControlsAccepted: controls,
        dwWin32ExitCode: exit_code,
        dwServiceSpecificExitCode: 0,
        dwCheckPoint: 0,
        dwWaitHint: wait_hint_ms,
    };
    unsafe {
        let _ = SetServiceStatus(handle, &status);
    }
}

unsafe extern "system" fn service_control_handler(
    control: u32,
    _event_type: u32,
    _event_data: *mut c_void,
    _context: *mut c_void,
) -> u32 {
    match control {
        SERVICE_CONTROL_STOP | SERVICE_CONTROL_SHUTDOWN | SERVICE_CONTROL_PRESHUTDOWN => {
            if let Some(cell) = SERVICE_GLOBALS.get() {
                if let Ok(guard) = cell.lock() {
                    if let Some(ref globals) = *guard {
                        report_status(globals.status_handle, SERVICE_STOP_PENDING, 0, 0, 10_000);
                        let _ = globals.shutdown_tx.send(true);
                    }
                }
            }
            NO_ERROR.0
        }
        SERVICE_CONTROL_INTERROGATE => NO_ERROR.0,
        _ => ERROR_CALL_NOT_IMPLEMENTED.0,
    }
}

unsafe extern "system" fn service_main(_argc: u32, _argv: *mut PWSTR) {
    ensure_hidden_console_for_ctrl_break();

    let name_wide = to_wide_null(OsStr::new(TUN_SERVICE_NAME));
    let Ok(status_handle) = RegisterServiceCtrlHandlerExW(
        PCWSTR(name_wide.as_ptr()),
        Some(service_control_handler),
        None,
    ) else {
        return;
    };

    report_status(status_handle, SERVICE_START_PENDING, 0, 0, 5_000);

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let cell = SERVICE_GLOBALS.get_or_init(|| Mutex::new(None));
    if let Ok(mut guard) = cell.lock() {
        *guard = Some(ServiceRuntimeGlobals {
            status_handle,
            shutdown_tx,
        });
    }

    let exit_code = match build_production_service_config() {
        Ok(cfg) => {
            let rt = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build();
            match rt {
                Ok(runtime) => {
                    report_status(
                        status_handle,
                        SERVICE_RUNNING,
                        SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN | SERVICE_ACCEPT_PRESHUTDOWN,
                        0,
                        0,
                    );
                    match runtime.block_on(run_service_pipe_loop(cfg, shutdown_rx)) {
                        Ok(()) => 0,
                        Err(_) => 1,
                    }
                }
                Err(_) => 1,
            }
        }
        Err(_) => 1,
    };

    if let Ok(mut guard) = cell.lock() {
        *guard = None;
    }
    report_status(status_handle, SERVICE_STOPPED, 0, exit_code, 0);
}

fn sha256_path_bytes(path: &Path) -> Result<[u8; 32], AppError> {
    let mut file = File::open(path).map_err(|_| {
        AppError::new(
            ErrorCode::CoreIntegrityFailed,
            ErrorStage::Privilege,
            "无法读取服务可执行文件计算摘要",
        )
    })?;
    let mut hash = Sha256::new();
    std::io::copy(&mut file, &mut hash).map_err(|_| {
        AppError::new(
            ErrorCode::CoreIntegrityFailed,
            ErrorStage::Privilege,
            "计算服务可执行文件摘要失败",
        )
    })?;
    Ok(hash.finalize().into())
}

/// LocalSystem SID string. The service normally runs under this account because TUN
/// needs to create the Wintun adapter, rewrite routes/DNS and write HKLM NRPT policy.
const LOCAL_SYSTEM_SID: &str = "S-1-5-18";

/// HKLM key holding the administrator-only force-start override.
const CHENGLIU_REGISTRY_KEY: &str = r"SOFTWARE\Chengliu";
/// REG_DWORD value that lets the service start under a non-LocalSystem account.
const FORCE_START_VALUE: &str = "AllowNonSystemServiceAccount";

/// Read the administrator-only force-start override from HKLM.
///
/// Writing HKLM requires administrative rights, so an unprivileged local process cannot
/// flip this to bypass the identity check. Absent or unreadable values mean "not forced".
fn force_start_enabled() -> bool {
    let subkey_w = to_wide_null(OsStr::new(CHENGLIU_REGISTRY_KEY));
    let value_w = to_wide_null(OsStr::new(FORCE_START_VALUE));
    unsafe {
        let mut key = HKEY::default();
        if RegOpenKeyExW(
            HKEY_LOCAL_MACHINE,
            PCWSTR(subkey_w.as_ptr()),
            Some(0),
            KEY_READ,
            &mut key,
        ) != windows::Win32::Foundation::ERROR_SUCCESS
        {
            return false;
        }
        let mut value_type = REG_VALUE_TYPE::default();
        let mut data = 0u32;
        let mut size = std::mem::size_of::<u32>() as u32;
        let status = RegQueryValueExW(
            key,
            PCWSTR(value_w.as_ptr()),
            None,
            Some(&mut value_type),
            Some((&mut data as *mut u32).cast()),
            Some(&mut size),
        );
        let _ = RegCloseKey(key);
        status == windows::Win32::Foundation::ERROR_SUCCESS
            && value_type == REG_DWORD
            && size == std::mem::size_of::<u32>() as u32
            && data != 0
    }
}
fn build_production_service_config() -> Result<ServicePipeConfig, AppError> {
    // Refuse an unexpected service identity unless an administrator explicitly forced
    // start via HKLM. TUN may then fail later on missing rights, but the operator opted in.
    if current_user_sid_string().as_deref() != Ok(LOCAL_SYSTEM_SID) && !force_start_enabled() {
        return Err(AppError::new(
            ErrorCode::ElevationFailed,
            ErrorStage::Privilege,
            r"澄流 TUN 服务必须以 LocalSystem 身份运行；如需强制启动，请以管理员身份写入 HKLM\SOFTWARE\Chengliu\AllowNonSystemServiceAccount = 1",
        ));
    }

    let self_exe = std::env::current_exe().map_err(|_| {
        AppError::new(
            ErrorCode::CoreIntegrityFailed,
            ErrorStage::Privilege,
            "无法定位服务可执行文件路径",
        )
    })?;
    reject_reparse_points(&self_exe)?;
    let self_sha = sha256_path_bytes(&self_exe)?;
    let allowed_client_exe = self_exe
        .parent()
        .ok_or_else(|| {
            AppError::new(
                ErrorCode::CoreIntegrityFailed,
                ErrorStage::Privilege,
                "无法定位同目录客户端程序",
            )
        })?
        .join("chengliu.exe");

    Ok(ServicePipeConfig {
        pipe_name: TUN_SERVICE_PIPE_NAME.to_string(),
        protected_root: HelperController::default_protected_root(),
        allowed_client_exe,
        expected_self_sha256: Some(self_sha),
        idle_timeout: DEFAULT_SERVICE_IDLE_TIMEOUT,
        allow_session_zero_for_tests: false,
    })
}

fn create_async_service_pipe(pipe_name: &str) -> Result<NamedPipeServer, AppError> {
    let sd = OwnedSecurityDescriptor::from_sddl(TUN_SERVICE_PIPE_SDDL)?;
    let mut sa = SECURITY_ATTRIBUTES {
        nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: sd.as_raw().0,
        bInheritHandle: false.into(),
    };
    let mut opts = ServerOptions::new();
    opts.first_pipe_instance(true)
        .reject_remote_clients(true)
        .max_instances(1)
        .in_buffer_size(64 * 1024)
        .out_buffer_size(64 * 1024);
    unsafe {
        opts.create_with_security_attributes_raw(
            pipe_name,
            (&mut sa as *mut SECURITY_ATTRIBUTES).cast(),
        )
    }
    .map_err(|_| {
        AppError::new(
            ErrorCode::IpcAuthFailed,
            ErrorStage::Privilege,
            "无法创建受限 TUN 服务命名管道",
        )
    })
}

fn authorize_service_user(bound: Option<&str>, candidate: &str) -> bool {
    !candidate.is_empty() && bound.is_none_or(|owner| owner == candidate)
}

/// Async single-instance service pipe loop.
/// Keeps the `first_pipe_instance` pipe bound continuously to prevent pipe squatting,
/// authenticates each connecting client, tears down active TUN sessions on disconnect or
/// SCM shutdown, and exits cleanly after `idle_timeout` when unused.
pub async fn run_service_pipe_loop(
    cfg: ServicePipeConfig,
    mut shutdown: watch::Receiver<bool>,
) -> Result<(), AppError> {
    let mut controller = HelperController::new_tun_service(cfg.protected_root)?;
    let mut server = create_async_service_pipe(&cfg.pipe_name)?;
    // Consecutive authentication failures from any local process; reset on success.
    let mut auth_failures = 0u32;
    let mut owner_sid = None;

    loop {
        if *shutdown.borrow() {
            break;
        }
        let idle = tokio::time::sleep(cfg.idle_timeout);
        tokio::pin!(idle);

        let connected = tokio::select! {
            _ = shutdown.changed() => {
                if *shutdown.borrow() {
                    break;
                }
                continue;
            }
            _ = &mut idle, if !controller.has_active_session() => {
                // Idle timeout reached with no client and no active TUN session: clean auto-exit.
                break;
            }
            res = server.connect() => res,
        };

        if connected.is_err() {
            let _ = server.disconnect();
            continue;
        }

        let handshake = async {
            verify_service_pipe_client(
                HANDLE(server.as_raw_handle()),
                &cfg.allowed_client_exe,
                cfg.expected_self_sha256,
                cfg.allow_session_zero_for_tests,
            )?;
            let session_id = match read_async_frame(&mut server).await? {
                HelperRequest::ServiceHandshake {
                    protocol_version,
                    session_id,
                } if protocol_version == IPC_PROTOCOL_VERSION && !session_id.trim().is_empty() => {
                    session_id
                }
                _ => {
                    return Err(AppError::new(
                        ErrorCode::IpcAuthFailed,
                        ErrorStage::Privilege,
                        "TUN 服务通道未完成服务握手认证，连接已拒绝",
                    ))
                }
            };
            // Impersonate only after reading the handshake. Do not acknowledge
            // a second identity or bind an owner on a failed write.
            let sid = named_pipe_client_user_sid(HANDLE(server.as_raw_handle()))?;
            if !authorize_service_user(owner_sid.as_deref(), &sid) {
                return Err(AppError::new(
                    ErrorCode::IpcAuthFailed,
                    ErrorStage::Privilege,
                    "TUN 服务已由另一 Windows 用户使用，请等待其断开并释放服务",
                ));
            }
            let ack = HelperResponse::HandshakeAck {
                protocol_version: IPC_PROTOCOL_VERSION,
                helper_pid: std::process::id(),
                session_id,
            };
            write_async_frame(&mut server, &ack).await?;
            Ok(sid)
        };
        match timeout(HANDSHAKE_TIMEOUT, handshake).await {
            Ok(Ok(sid)) => owner_sid = Some(sid),
            result => {
                if let Ok(Err(error)) = result {
                    let _ = timeout(
                        HANDSHAKE_TIMEOUT,
                        write_async_frame(&mut server, &HelperResponse::Error { error }),
                    )
                    .await;
                }
                let _ = server.disconnect();
                auth_failures = auth_failures.saturating_add(1);
                tokio::time::sleep(auth_backoff(auth_failures)).await;
                continue;
            }
        }
        auth_failures = 0;

        // Serve commands for this authenticated client until disconnect, StopSession, or SCM shutdown.
        let mut stop_service = false;
        loop {
            let req = tokio::select! {
                _ = shutdown.changed() => {
                    if *shutdown.borrow() {
                        stop_service = true;
                        let _ = controller.stop_active_session(None);
                        break;
                    }
                    continue;
                }
                res = read_async_frame(&mut server) => match res {
                    Ok(r) => r,
                    Err(_) => {
                        let _ = controller.stop_active_session(None);
                        break;
                    }
                }
            };

            let is_stop = matches!(req, HelperRequest::StopSession { .. });
            let resp = controller.handle_request(req).await;
            if write_async_frame(&mut server, &resp).await.is_err() {
                let _ = controller.stop_active_session(None);
                break;
            }
            if is_stop && matches!(resp, HelperResponse::SessionStopped { .. }) {
                break;
            }
        }

        let _ = server.disconnect();
        if stop_service || *shutdown.borrow() {
            break;
        }
    }

    let _ = controller.stop_active_session(None);
    Ok(())
}

/// Bounded backoff after consecutive failed pipe authentications, so a local process
/// cannot spin the single-instance pipe at full speed.
fn auth_backoff(failures: u32) -> Duration {
    let capped = failures.min(5);
    Duration::from_millis(50u64 << capped)
}
async fn read_async_frame(pipe: &mut NamedPipeServer) -> Result<HelperRequest, AppError> {
    let len = pipe.read_u32_le().await.map_err(|_| {
        AppError::new(
            ErrorCode::IpcDisconnected,
            ErrorStage::Privilege,
            "服务控制通道连接已断开",
        )
    })?;
    let size = validate_ipc_frame_len(len)?;
    let mut payload = vec![0u8; size];
    pipe.read_exact(&mut payload).await.map_err(|_| {
        AppError::new(
            ErrorCode::IpcDisconnected,
            ErrorStage::Privilege,
            "读取服务控制通道消息失败",
        )
    })?;
    serde_json::from_slice(&payload).map_err(|_| {
        AppError::new(
            ErrorCode::IpcAuthFailed,
            ErrorStage::Privilege,
            "收到无法识别的服务控制通道命令",
        )
    })
}

async fn write_async_frame(
    pipe: &mut NamedPipeServer,
    resp: &HelperResponse,
) -> Result<(), AppError> {
    let frame = encode_ipc_frame(resp)?;
    pipe.write_all(&frame).await.map_err(|_| {
        AppError::new(
            ErrorCode::IpcDisconnected,
            ErrorStage::Privilege,
            "写入服务控制通道失败",
        )
    })?;
    pipe.flush().await.map_err(|_| {
        AppError::new(
            ErrorCode::IpcDisconnected,
            ErrorStage::Privilege,
            "刷新服务控制通道失败",
        )
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::net::windows::named_pipe::ClientOptions;

    async fn exchange_client(
        pipe: &mut tokio::net::windows::named_pipe::NamedPipeClient,
        req: &HelperRequest,
    ) -> HelperResponse {
        let frame = encode_ipc_frame(req).unwrap();
        pipe.write_all(&frame).await.unwrap();
        let len = pipe.read_u32_le().await.unwrap();
        let mut buf = vec![0u8; validate_ipc_frame_len(len).unwrap()];
        pipe.read_exact(&mut buf).await.unwrap();
        serde_json::from_slice(&buf).unwrap()
    }

    #[tokio::test]
    async fn service_pipe_authenticates_rejects_local_proxy_and_auto_exits_on_idle() {
        let tmp = tempfile::tempdir().unwrap();
        let pipe_name = format!(r"\\.\pipe\chengliu-tun-svc-test-{}", rand::random::<u64>());
        let cfg = ServicePipeConfig {
            pipe_name: pipe_name.clone(),
            protected_root: tmp.path().to_path_buf(),
            allowed_client_exe: std::env::current_exe().unwrap(),
            expected_self_sha256: None,
            idle_timeout: Duration::from_millis(350),
            allow_session_zero_for_tests: true,
        };
        let (_tx, rx) = watch::channel(false);
        let server_task = tokio::spawn(run_service_pipe_loop(cfg, rx));

        // Wait briefly for server to bind pipe.
        let mut client = loop {
            if let Ok(c) = ClientOptions::new().open(&pipe_name) {
                break c;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        };

        // 1. ServiceHandshake succeeds and returns current helper PID.
        let ack = exchange_client(
            &mut client,
            &HelperRequest::ServiceHandshake {
                protocol_version: IPC_PROTOCOL_VERSION,
                session_id: "svc-test-1".into(),
            },
        )
        .await;
        assert!(matches!(
            ack,
            HelperResponse::HandshakeAck {
                protocol_version: IPC_PROTOCOL_VERSION,
                ..
            }
        ));

        // 2. CheckRecovery works over service pipe.
        let rec = exchange_client(&mut client, &HelperRequest::CheckRecovery).await;
        assert!(matches!(
            rec,
            HelperResponse::RecoveryReport { pending: false, .. }
        ));

        // 3. Drop client -> service stays alive briefly then exits cleanly on idle_timeout!
        drop(client);
        timeout(Duration::from_secs(3), server_task)
            .await
            .expect("service should auto-exit after idle timeout")
            .unwrap()
            .unwrap();
    }

    #[tokio::test]
    async fn service_pipe_rejects_unauthorized_client_image_and_exits_on_scm_stop() {
        let tmp = tempfile::tempdir().unwrap();
        let pipe_name = format!(
            r"\\.\pipe\chengliu-tun-svc-reject-{}",
            rand::random::<u64>()
        );
        let cfg = ServicePipeConfig {
            pipe_name: pipe_name.clone(),
            protected_root: tmp.path().to_path_buf(),
            allowed_client_exe: tmp.path().join("other-client.exe"),
            expected_self_sha256: None,
            idle_timeout: Duration::from_secs(30),
            allow_session_zero_for_tests: true,
        };
        let (tx, rx) = watch::channel(false);
        let server_task = tokio::spawn(run_service_pipe_loop(cfg, rx));

        let mut client = loop {
            if let Ok(c) = ClientOptions::new().open(&pipe_name) {
                break c;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        };

        // Server rejects mismatched executable image before even reading handshake!
        let len = client.read_u32_le().await.unwrap();
        let mut buf = vec![0u8; validate_ipc_frame_len(len).unwrap()];
        client.read_exact(&mut buf).await.unwrap();
        let resp: HelperResponse = serde_json::from_slice(&buf).unwrap();
        assert!(matches!(
            resp,
            HelperResponse::Error {
                error: AppError {
                    code: ErrorCode::IpcAuthFailed,
                    ..
                }
            }
        ));
        drop(client);

        // SCM stop signal terminates the waiting service loop immediately.
        tx.send(true).unwrap();
        timeout(Duration::from_secs(2), server_task)
            .await
            .expect("service should exit promptly on SCM stop signal")
            .unwrap()
            .unwrap();
    }

    #[test]
    fn service_owner_cannot_be_replaced_by_another_interactive_user() {
        assert!(authorize_service_user(None, "user-a"));
        assert!(!authorize_service_user(None, ""));
        assert!(!authorize_service_user(Some("user-a"), "user-b"));
        assert!(authorize_service_user(Some("user-a"), "user-a"));
    }

    #[test]
    fn registry_override_uses_documented_hklm_path() {
        assert_eq!(CHENGLIU_REGISTRY_KEY, r"SOFTWARE\Chengliu");
    }
}
