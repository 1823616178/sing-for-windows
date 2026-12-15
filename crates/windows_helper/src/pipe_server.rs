use crate::session::HelperController;
use crate::win_sec::{constant_time_eq, create_restricted_named_pipe, verify_pipe_client};
use chengliu_contract::{
    encode_ipc_frame, validate_ipc_frame_len, AppError, ErrorCode, ErrorStage, HelperRequest,
    HelperResponse, IPC_PROTOCOL_VERSION,
};
use std::path::PathBuf;
use windows::Win32::Foundation::{CloseHandle, GetLastError, ERROR_PIPE_CONNECTED, HANDLE};
use windows::Win32::Storage::FileSystem::{FlushFileBuffers, ReadFile, WriteFile};
use windows::Win32::System::Pipes::{ConnectNamedPipe, DisconnectNamedPipe};

pub struct PipeServerConfig {
    pub pipe_name: String,
    pub session_id: String,
    pub nonce_hex: String,
    pub owner_sid: String,
    pub expected_pid: Option<u32>,
    pub protected_root: PathBuf,
}

/// Run the single-client, restricted Named Pipe server loop.
/// Automatically stops any active kernel session and cleans up on pipe disconnect.
pub async fn run_pipe_server(cfg: PipeServerConfig) -> Result<(), AppError> {
    let mut controller = HelperController::new(cfg.protected_root)?;
    let pipe = create_restricted_named_pipe(&cfg.pipe_name, &cfg.owner_sid)?;

    let connected = unsafe {
        match ConnectNamedPipe(pipe, None) {
            Ok(()) => true,
            Err(_) => GetLastError() == ERROR_PIPE_CONNECTED,
        }
    };
    if !connected {
        unsafe {
            let _ = CloseHandle(pipe);
        }
        return Err(AppError::new(
            ErrorCode::IpcDisconnected,
            ErrorStage::Privilege,
            "等待控制端连接命名管道失败",
        ));
    }

    // Verify connecting process PID and session ID BEFORE reading any request.
    if let Err(e) = verify_pipe_client(pipe, cfg.expected_pid) {
        let _ = write_frame(pipe, &HelperResponse::Error { error: e.clone() });
        close_pipe(pipe);
        return Err(e);
    }

    // Require strict versioned nonce handshake as the very first message.
    let first_req = match read_frame(pipe) {
        Ok(r) => r,
        Err(e) => {
            let _ = write_frame(pipe, &HelperResponse::Error { error: e.clone() });
            close_pipe(pipe);
            return Err(e);
        }
    };

    match first_req {
        HelperRequest::Handshake {
            protocol_version,
            session_id,
            nonce_hex,
        } => {
            if protocol_version != IPC_PROTOCOL_VERSION
                || session_id != cfg.session_id
                || !constant_time_eq(nonce_hex.as_bytes(), cfg.nonce_hex.as_bytes())
            {
                let err = AppError::new(
                    ErrorCode::IpcAuthFailed,
                    ErrorStage::Privilege,
                    "控制通道握手校验失败，连接已拒绝",
                );
                let _ = write_frame(pipe, &HelperResponse::Error { error: err.clone() });
                close_pipe(pipe);
                return Err(err);
            }
            let ack = HelperResponse::HandshakeAck {
                protocol_version: IPC_PROTOCOL_VERSION,
                helper_pid: std::process::id(),
                session_id: cfg.session_id.clone(),
            };
            if let Err(e) = write_frame(pipe, &ack) {
                close_pipe(pipe);
                return Err(e);
            }
        }
        _ => {
            let err = AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "控制通道未先完成握手认证，连接已拒绝",
            );
            let _ = write_frame(pipe, &HelperResponse::Error { error: err.clone() });
            close_pipe(pipe);
            return Err(err);
        }
    }

    // Process subsequent commands until client disconnects or requests StopSession.
    loop {
        let req = match read_frame(pipe) {
            Ok(r) => r,
            Err(_) => {
                // Client disconnected (or crashed): ALWAYS clean up active session!
                let _ = controller.stop_active_session(None);
                break;
            }
        };

        let is_stop = matches!(req, HelperRequest::StopSession { .. });
        let resp = controller.handle_request(req).await;
        let write_res = write_frame(pipe, &resp);
        if write_res.is_err() {
            let _ = controller.stop_active_session(None);
            break;
        }
        if is_stop && matches!(resp, HelperResponse::SessionStopped { .. }) {
            break;
        }
    }

    close_pipe(pipe);
    Ok(())
}

fn read_exact_handle(handle: HANDLE, mut buf: &mut [u8]) -> Result<(), AppError> {
    while !buf.is_empty() {
        let mut read_bytes = 0u32;
        let res = unsafe { ReadFile(handle, Some(buf), Some(&mut read_bytes), None) };
        if res.is_err() || read_bytes == 0 {
            return Err(AppError::new(
                ErrorCode::IpcDisconnected,
                ErrorStage::Privilege,
                "控制通道连接已断开",
            ));
        }
        buf = &mut buf[read_bytes as usize..];
    }
    Ok(())
}

fn write_all_handle(handle: HANDLE, mut buf: &[u8]) -> Result<(), AppError> {
    while !buf.is_empty() {
        let mut written = 0u32;
        let res = unsafe { WriteFile(handle, Some(buf), Some(&mut written), None) };
        if res.is_err() || written == 0 {
            return Err(AppError::new(
                ErrorCode::IpcDisconnected,
                ErrorStage::Privilege,
                "写入控制通道失败",
            ));
        }
        buf = &buf[written as usize..];
    }
    unsafe {
        let _ = FlushFileBuffers(handle);
    }
    Ok(())
}

fn read_frame(handle: HANDLE) -> Result<HelperRequest, AppError> {
    let mut len_bytes = [0u8; 4];
    read_exact_handle(handle, &mut len_bytes)?;
    let len = validate_ipc_frame_len(u32::from_le_bytes(len_bytes))?;
    let mut payload = vec![0u8; len];
    read_exact_handle(handle, &mut payload)?;
    serde_json::from_slice(&payload).map_err(|_| {
        AppError::new(
            ErrorCode::IpcAuthFailed,
            ErrorStage::Privilege,
            "收到无法识别的控制通道命令",
        )
    })
}

fn write_frame(handle: HANDLE, resp: &HelperResponse) -> Result<(), AppError> {
    let frame = encode_ipc_frame(resp)?;
    write_all_handle(handle, &frame)
}

fn close_pipe(pipe: HANDLE) {
    unsafe {
        let _ = DisconnectNamedPipe(pipe);
        let _ = CloseHandle(pipe);
    }
}
