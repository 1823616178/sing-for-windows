use chengliu_contract::{
    encode_ipc_frame, validate_ipc_frame_len, AppError, ErrorCode, ErrorStage, HelperRequest,
    HelperResponse, IPC_PROTOCOL_VERSION,
};
use std::os::windows::io::AsRawHandle;
use std::sync::mpsc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::windows::named_pipe::{ClientOptions, NamedPipeClient};
use tokio::time::timeout;
use windows::Win32::Foundation::HANDLE;
use windows::Win32::System::Pipes::GetNamedPipeServerProcessId;

type Reply = Result<HelperResponse, AppError>;
struct Request {
    frame: Vec<u8>,
    limit: Duration,
    response: mpsc::Sender<Reply>,
}

fn disconnected() -> AppError {
    AppError::new(
        ErrorCode::IpcDisconnected,
        ErrorStage::ControlApi,
        "与后台助手通信断开或超时，请稍后重试",
    )
    .retryable(true)
}

/// One worker owns the overlapped pipe and its I/O runtime. This keeps the
/// synchronous launcher usable from both blocking threads and standalone tests.
pub struct HelperPipeClient {
    tx: mpsc::Sender<Request>,
}

impl HelperPipeClient {
    pub fn connect_and_handshake(
        pipe_name: &str,
        session_id: &str,
        nonce_hex: &str,
        expected_pid: u32,
        limit: Duration,
    ) -> Result<Self, AppError> {
        Self::connect_with_handshake(
            pipe_name,
            session_id,
            expected_pid,
            limit,
            HelperRequest::Handshake {
                protocol_version: IPC_PROTOCOL_VERSION,
                session_id: session_id.to_string(),
                nonce_hex: nonce_hex.to_string(),
            },
        )
    }

    pub fn connect_service_and_handshake(
        pipe_name: &str,
        session_id: &str,
        expected_pid: u32,
        limit: Duration,
    ) -> Result<Self, AppError> {
        Self::connect_with_handshake(
            pipe_name,
            session_id,
            expected_pid,
            limit,
            HelperRequest::ServiceHandshake {
                protocol_version: IPC_PROTOCOL_VERSION,
                session_id: session_id.to_string(),
            },
        )
    }

    fn connect_with_handshake(
        pipe_name: &str,
        session_id: &str,
        expected_pid: u32,
        limit: Duration,
        handshake: HelperRequest,
    ) -> Result<Self, AppError> {
        let (tx, rx) = mpsc::channel::<Request>();
        let name = pipe_name.to_owned();
        let (ready, opened) = mpsc::channel();
        std::thread::Builder::new()
            .name("helper-ipc".into())
            .spawn(move || {
                let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                else {
                    return;
                };
                let Ok(mut pipe) = runtime.block_on(timeout_open(name, limit)) else {
                    return;
                };
                // Verify the kernel-reported server PID before sending handshake.
                let mut pid = 0;
                let valid = unsafe {
                    GetNamedPipeServerProcessId(HANDLE(pipe.as_raw_handle()), &mut pid).is_ok()
                } && pid == expected_pid;
                if ready.send(valid).is_err() || !valid {
                    return;
                }
                while let Ok(request) = rx.recv() {
                    let reply = runtime.block_on(exchange(&mut pipe, request.frame, request.limit));
                    // A partial frame cannot safely be reused for a later request.
                    let failed = reply.is_err();
                    if request.response.send(reply).is_err() || failed {
                        break;
                    }
                }
            })
            .map_err(|_| disconnected())?;
        if !opened
            .recv_timeout(limit + Duration::from_secs(1))
            .map_err(|_| disconnected())?
        {
            return Err(AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "后台助手身份核验失败，已中止连接，建议重新安装澄流",
            ));
        }
        let mut client = Self { tx };
        let ack = client.send_request(&handshake)?;

        match ack {
            HelperResponse::HandshakeAck {
                protocol_version,
                session_id: ack_sid,
                helper_pid,
            } if protocol_version == IPC_PROTOCOL_VERSION
                && ack_sid == session_id
                && helper_pid == expected_pid =>
            {
                Ok(client)
            }
            HelperResponse::Error { error } => Err(error),
            _ => Err(AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "管理员助手启动响应异常，已中止连接，请重试",
            )),
        }
    }

    pub fn send_request(&mut self, req: &HelperRequest) -> Result<HelperResponse, AppError> {
        let frame = encode_ipc_frame(req)?;
        // Keep every pipe deadline strictly above the helper's worst-case HTTP + Win32
        // work so a slow Clash API / TUN operation returns a typed error instead of
        // tearing down the named pipe and killing the active kernel session.
        let limit = Duration::from_secs(match req {
            HelperRequest::StartSession { .. } | HelperRequest::InstallCore { .. } => 90,
            HelperRequest::SelectNode { .. } => 25,
            HelperRequest::StopSession { .. } | HelperRequest::CheckRecovery => 30,
            HelperRequest::PollStatus { .. }
            | HelperRequest::QueryStatus { .. }
            | HelperRequest::ProbeNodes { .. }
            | HelperRequest::SetRoutingMode { .. }
            | HelperRequest::SetSystemProxy { .. } => 18,
            _ => 10,
        });
        let (response, rx) = mpsc::channel();
        self.tx
            .send(Request {
                frame,
                limit,
                response,
            })
            .map_err(|_| disconnected())?;
        rx.recv_timeout(limit + Duration::from_secs(1))
            .map_err(|_| disconnected())?
    }
}

async fn timeout_open(name: String, limit: Duration) -> Result<NamedPipeClient, AppError> {
    timeout(limit, async {
        loop {
            if let Ok(pipe) = ClientOptions::new().open(&name) {
                break pipe;
            }
            tokio::time::sleep(Duration::from_millis(80)).await;
        }
    })
    .await
    .map_err(|_| disconnected())
}

async fn exchange(pipe: &mut NamedPipeClient, frame: Vec<u8>, limit: Duration) -> Reply {
    timeout(limit, async {
        pipe.write_all(&frame).await.map_err(|_| disconnected())?;
        let len = pipe.read_u32_le().await.map_err(|_| disconnected())?;
        let mut payload = vec![0; validate_ipc_frame_len(len)?];
        pipe.read_exact(&mut payload)
            .await
            .map_err(|_| disconnected())?;
        serde_json::from_slice(&payload).map_err(|_| disconnected())
    })
    .await
    .map_err(|_| disconnected())?
}
