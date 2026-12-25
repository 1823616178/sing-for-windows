#[cfg(unix)]
mod unix_impl {
    use crate::cli::ModeArg;
    use crate::client::{
        DaemonInfo, EventFrame, ProbeBatchData, RpcRequest, RpcResponse, SubscribeHeader,
    };
    use chengliu_app::AppService;
    use chengliu_contract::{
        AppError, AppEvent, AppSnapshot, ErrorCode, ErrorStage, LocalProxyRoutingMode, ProxyMode,
        UserPreferences,
    };
    use chengliu_linux_runtime::{InstanceLock, LinuxEnvironmentReport};
    use chengliu_storage::{reject_symlinks_or_reparse_points, ProfileStore};
    use serde::de::DeserializeOwned;
    use serde::Serialize;
    use serde_json::{json, Value};
    use std::fs;
    use std::os::unix::fs::{
        DirBuilderExt, FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt,
    };
    use std::os::unix::process::CommandExt;
    use std::path::{Path, PathBuf};
    use std::process::{Command, Stdio};
    use std::sync::{Arc, Mutex};
    use std::time::{Duration, Instant};
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
    use tokio::net::{UnixListener, UnixStream};
    use tokio::sync::{broadcast, watch};

    const MAX_RPC_LINE_BYTES: u64 = 16 * 1024 * 1024;
    const DAEMON_START_TIMEOUT: Duration = Duration::from_secs(12);
    const DEFAULT_SYSTEM_SOCKET: &str = "/run/chengliu/control.sock";

    pub fn resolve_socket_path(data_root: &Path, explicit: Option<&Path>) -> PathBuf {
        if let Some(p) = explicit {
            return p.to_path_buf();
        }
        #[cfg(target_os = "linux")]
        {
            let is_root = unsafe { libc::geteuid() == 0 };
            if is_root && data_root == ProfileStore::default_root() {
                return PathBuf::from(DEFAULT_SYSTEM_SOCKET);
            }
        }
        data_root.join("control.sock")
    }

    fn internal_err(msg: impl Into<String>) -> AppError {
        AppError::new(ErrorCode::Internal, ErrorStage::Internal, msg)
    }

    fn bad_param(name: &str) -> AppError {
        AppError::new(
            ErrorCode::ValidationFailed,
            ErrorStage::Internal,
            format!("控制接口缺少或无法解析参数：{name}"),
        )
    }

    fn param<T: DeserializeOwned>(params: &Value, key: &str) -> Result<T, AppError> {
        let val = params.get(key).cloned().ok_or_else(|| bad_param(key))?;
        serde_json::from_value(val).map_err(|_| bad_param(key))
    }

    fn opt_param<T: DeserializeOwned>(params: &Value, key: &str) -> Result<Option<T>, AppError> {
        match params.get(key) {
            None | Some(Value::Null) => Ok(None),
            Some(v) => serde_json::from_value(v.clone())
                .map(Some)
                .map_err(|_| bad_param(key)),
        }
    }

    async fn read_bounded_line<R: AsyncBufReadExt + Unpin>(
        reader: &mut R,
        buf: &mut String,
    ) -> std::io::Result<usize> {
        buf.clear();
        let mut limited = reader.take(MAX_RPC_LINE_BYTES + 1);
        let n = limited.read_line(buf).await?;
        if (n as u64) > MAX_RPC_LINE_BYTES {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "RPC frame exceeds size limit",
            ));
        }
        Ok(n)
    }

    async fn write_json_line<W: AsyncWriteExt + Unpin, T: Serialize>(
        writer: &mut W,
        val: &T,
    ) -> std::io::Result<()> {
        let mut line = serde_json::to_string(val)
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
        line.push('\n');
        writer.write_all(line.as_bytes()).await?;
        writer.flush().await
    }

    fn verify_peer_authorized(stream: &UnixStream) -> bool {
        #[cfg(target_os = "linux")]
        {
            let Ok(cred) = stream.peer_cred() else {
                return false;
            };
            let my_uid = unsafe { libc::geteuid() };
            cred.uid() == 0 || cred.uid() == my_uid
        }
        #[cfg(not(target_os = "linux"))]
        {
            let _ = stream;
            true
        }
    }

    fn ensure_private_parent(socket_path: &Path) -> Result<(), String> {
        let parent = socket_path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or(Path::new("."));
        reject_symlinks_or_reparse_points(parent).map_err(|e| e.user_message)?;
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(parent)
            .map_err(|e| format!("无法创建控制 Socket 目录 {}：{e}", parent.display()))?;
        let meta = fs::metadata(parent).map_err(|e| e.to_string())?;
        if meta.uid() != unsafe { libc::geteuid() } || meta.mode() & 0o022 != 0 {
            return Err("控制 Socket 请使用当前用户拥有且其他用户不可写的专用目录".into());
        }
        Ok(())
    }

    async fn remove_stale_socket(path: &Path) -> Result<(), String> {
        let meta = match fs::symlink_metadata(path) {
            Ok(m) => m,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(e) => return Err(e.to_string()),
        };
        if !meta.file_type().is_socket() || meta.uid() != unsafe { libc::geteuid() } {
            return Err(format!(
                "拒绝覆盖已有文件或其他用户的 Socket：{}",
                path.display()
            ));
        }
        match tokio::time::timeout(Duration::from_secs(2), UnixStream::connect(path)).await {
            Ok(Err(e)) if e.kind() == std::io::ErrorKind::ConnectionRefused => {
                remove_owned_socket(path, &meta).map_err(|e| e.to_string())
            }
            _ => Err(format!(
                "控制 Socket 正在使用或不可访问：{}",
                path.display()
            )),
        }
    }

    fn remove_owned_socket(path: &Path, owned: &fs::Metadata) -> std::io::Result<()> {
        let current = fs::symlink_metadata(path)?;
        if current.file_type().is_socket()
            && current.dev() == owned.dev()
            && current.ino() == owned.ino()
        {
            fs::remove_file(path)?;
        }
        Ok(())
    }

    #[derive(Clone)]
    pub struct DaemonClient {
        socket_path: PathBuf,
        daemon_pid: u32,
        env_report: LinuxEnvironmentReport,
        cached_snapshot: Arc<Mutex<AppSnapshot>>,
        events: broadcast::Sender<AppEvent>,
        daemon_closed: watch::Receiver<bool>,
    }

    impl DaemonClient {
        pub fn pid(&self) -> u32 {
            self.daemon_pid
        }

        pub fn env_report(&self) -> &LinuxEnvironmentReport {
            &self.env_report
        }

        pub fn cached_snapshot(&self) -> AppSnapshot {
            self.cached_snapshot.lock().unwrap().clone()
        }

        pub fn subscribe_events(&self) -> broadcast::Receiver<AppEvent> {
            self.events.subscribe()
        }

        pub fn closed_watch(&self) -> watch::Receiver<bool> {
            self.daemon_closed.clone()
        }

        pub async fn ping(socket_path: &Path) -> Result<DaemonInfo, AppError> {
            raw_call(socket_path, "ping", json!({})).await
        }

        pub async fn connect(socket_path: PathBuf) -> Result<Self, AppError> {
            tokio::time::timeout(Duration::from_secs(5), Self::subscribe(socket_path))
                .await
                .map_err(|_| internal_err("后台服务订阅超时"))?
        }

        async fn subscribe(socket_path: PathBuf) -> Result<Self, AppError> {
            let stream = UnixStream::connect(&socket_path).await.map_err(|e| {
                AppError::new(
                    ErrorCode::ControlApiLost,
                    ErrorStage::ControlApi,
                    format!("无法连接澄流后台服务（{}）：{e}", socket_path.display()),
                )
            })?;
            if !verify_peer_authorized(&stream) {
                return Err(internal_err("后台服务身份不匹配"));
            }
            let (read_half, mut write_half) = stream.into_split();
            write_json_line(&mut write_half, &RpcRequest::Subscribe)
                .await
                .map_err(|_| internal_err("发送事件订阅请求失败"))?;

            let mut reader = BufReader::new(read_half);
            let mut line = String::new();
            let n = read_bounded_line(&mut reader, &mut line)
                .await
                .map_err(|_| internal_err("读取后台服务订阅响应失败"))?;
            if n == 0 {
                return Err(internal_err("后台服务在订阅时关闭了连接"));
            }
            let header: SubscribeHeader = serde_json::from_str(line.trim())
                .map_err(|_| internal_err("后台服务订阅响应格式无效"))?;
            if !header.ok {
                return Err(header
                    .error
                    .unwrap_or_else(|| internal_err("后台服务拒绝了订阅请求")));
            }
            let snapshot = header
                .snapshot
                .ok_or_else(|| internal_err("后台服务未返回初始快照"))?;
            let env_report = header
                .env
                .ok_or_else(|| internal_err("后台服务未返回环境信息"))?;
            let daemon_pid = header.daemon_pid.unwrap_or(0);

            let cached_snapshot = Arc::new(Mutex::new(snapshot));
            let (events_tx, _) = broadcast::channel(256);
            let (closed_tx, closed_rx) = watch::channel(false);

            let snap_bg = Arc::clone(&cached_snapshot);
            let events_bg = events_tx.clone();
            tokio::spawn(async move {
                // Keep write half alive until read loop exits.
                let _keep_write = write_half;
                let mut buf = String::new();
                loop {
                    match read_bounded_line(&mut reader, &mut buf).await {
                        Ok(0) | Err(_) => break,
                        Ok(_) => {
                            if let Ok(frame) = serde_json::from_str::<EventFrame>(buf.trim()) {
                                if let AppEvent::Snapshot { snapshot, .. } = &frame.event {
                                    if let Ok(mut g) = snap_bg.lock() {
                                        *g = (**snapshot).clone();
                                    }
                                }
                                let _ = events_bg.send(frame.event);
                            }
                        }
                    }
                }
                let _ = closed_tx.send(true);
            });

            Ok(Self {
                socket_path,
                daemon_pid,
                env_report,
                cached_snapshot,
                events: events_tx,
                daemon_closed: closed_rx,
            })
        }

        pub async fn call<T: DeserializeOwned>(
            &self,
            method: &str,
            params: Value,
        ) -> Result<T, AppError> {
            raw_call(&self.socket_path, method, params).await
        }

        pub async fn call_snapshot(
            &self,
            method: &str,
            params: Value,
        ) -> Result<AppSnapshot, AppError> {
            let snap: AppSnapshot = self.call(method, params).await?;
            if let Ok(mut g) = self.cached_snapshot.lock() {
                *g = snap.clone();
            }
            Ok(snap)
        }

        pub async fn refresh_cached_snapshot(&self) {
            if let Ok(snap) = self.call::<AppSnapshot>("get_snapshot", json!({})).await {
                if let Ok(mut g) = self.cached_snapshot.lock() {
                    *g = snap;
                }
            }
        }
    }

    pub async fn raw_call<T: DeserializeOwned>(
        socket_path: &Path,
        method: &str,
        params: Value,
    ) -> Result<T, AppError> {
        let secs = match method {
            "ping" => 2,
            "prepare_core_online" | "prepare_core_offline" | "stage_rules" => 600,
            _ => 60,
        };
        tokio::time::timeout(
            Duration::from_secs(secs),
            call_inner(socket_path, method, params),
        )
        .await
        .map_err(|_| internal_err(format!("后台请求超时：{method}")))?
    }

    async fn call_inner<T: DeserializeOwned>(
        socket_path: &Path,
        method: &str,
        params: Value,
    ) -> Result<T, AppError> {
        let stream = UnixStream::connect(socket_path).await.map_err(|e| {
            AppError::new(
                ErrorCode::ControlApiLost,
                ErrorStage::ControlApi,
                format!("无法连接澄流后台服务（{}）：{e}", socket_path.display()),
            )
        })?;
        if !verify_peer_authorized(&stream) {
            return Err(internal_err("后台服务身份不匹配"));
        }
        let (read_half, mut write_half) = stream.into_split();
        write_json_line(
            &mut write_half,
            &RpcRequest::Call {
                method: method.to_string(),
                params,
            },
        )
        .await
        .map_err(|_| internal_err("向后台服务发送请求失败"))?;

        let mut reader = BufReader::new(read_half);
        let mut line = String::new();
        let n = read_bounded_line(&mut reader, &mut line)
            .await
            .map_err(|_| internal_err("读取后台服务响应失败"))?;
        if n == 0 {
            return Err(AppError::new(
                ErrorCode::ControlApiLost,
                ErrorStage::ControlApi,
                "后台服务提前关闭了连接",
            ));
        }
        let resp: RpcResponse<T> =
            serde_json::from_str(line.trim()).map_err(|_| internal_err("后台服务响应格式无效"))?;
        if resp.ok {
            resp.data
                .ok_or_else(|| internal_err("后台服务未返回预期数据"))
        } else {
            Err(resp
                .error
                .unwrap_or_else(|| internal_err("后台服务操作失败")))
        }
    }

    pub async fn try_connect_existing(socket_path: &Path) -> Option<DaemonClient> {
        if !socket_path.exists() {
            return None;
        }
        if DaemonClient::ping(socket_path).await.is_ok() {
            DaemonClient::connect(socket_path.to_path_buf()).await.ok()
        } else {
            None
        }
    }

    pub async fn ensure_daemon_running(
        data_root: &Path,
        socket_path: &Path,
        mode: Option<ModeArg>,
        port: Option<u16>,
    ) -> Result<DaemonClient, String> {
        if let Some(client) = try_connect_existing(socket_path).await {
            if mode.is_some() || port.is_some() {
                apply_cli_prefs(&client, mode, port).await?;
            }
            return Ok(client);
        }

        reject_symlinks_or_reparse_points(data_root).map_err(|e| e.user_message)?;
        InstanceLock::ensure_idle(data_root).map_err(|e| e.user_message)?;
        fs::create_dir_all(data_root)
            .map_err(|e| format!("无法创建数据目录 {}：{e}", data_root.display()))?;
        let _ = fs::set_permissions(data_root, fs::Permissions::from_mode(0o700));
        let log_path = data_root.join("daemon.log");
        reject_symlinks_or_reparse_points(&log_path).map_err(|e| e.user_message)?;
        let log_file = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .mode(0o600)
            .open(&log_path)
            .map_err(|e| format!("无法打开后台日志 {}：{e}", log_path.display()))?;
        let log_err = log_file
            .try_clone()
            .map_err(|e| format!("无法复制后台日志句柄：{e}"))?;

        let exe = std::env::current_exe().map_err(|e| format!("无法获取当前程序路径：{e}"))?;
        let mut cmd = Command::new(exe);
        cmd.arg("--data-dir")
            .arg(data_root)
            .arg("--socket")
            .arg(socket_path);
        if let Some(m) = mode {
            cmd.arg("--mode").arg(match m {
                ModeArg::Local => "local",
                ModeArg::Tun => "tun",
            });
        }
        if let Some(p) = port {
            cmd.arg("--port").arg(p.to_string());
        }
        cmd.arg("daemon")
            .stdin(Stdio::null())
            .stdout(Stdio::from(log_file))
            .stderr(Stdio::from(log_err));

        unsafe {
            cmd.pre_exec(|| {
                // Fully detach daemon from the launching TUI/SSH session so closing
                // the TUI or SSH keeps the daemon and TUN session alive.
                let _ = libc::setsid();
                Ok(())
            });
        }

        let mut child = cmd
            .spawn()
            .map_err(|e| format!("无法拉起澄流后台守护服务：{e}"))?;

        let deadline = Instant::now() + DAEMON_START_TIMEOUT;
        while Instant::now() < deadline {
            if let Ok(Some(status)) = child.try_wait() {
                let tail = fs::read_to_string(&log_path)
                    .ok()
                    .and_then(|s| {
                        s.lines()
                            .rev()
                            .find(|l| !l.trim().is_empty())
                            .map(str::to_string)
                    })
                    .unwrap_or_else(|| format!("退出码 {status}"));
                return Err(format!("后台守护服务启动失败：{tail}"));
            }
            if let Some(client) = try_connect_existing(socket_path).await {
                return Ok(client);
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }

        Err(format!(
            "等待后台守护服务就绪超时，请检查日志：{}",
            log_path.display()
        ))
    }

    async fn apply_cli_prefs(
        client: &DaemonClient,
        mode: Option<ModeArg>,
        port: Option<u16>,
    ) -> Result<(), String> {
        let mut prefs = client.cached_snapshot().preferences;
        if let Some(m) = mode {
            prefs.proxy_mode = match m {
                ModeArg::Local => ProxyMode::LocalProxy,
                ModeArg::Tun => ProxyMode::Tun,
            };
        }
        if let Some(p) = port {
            prefs.local_proxy_port = p;
        }
        let _: UserPreferences = client
            .call("update_preferences", json!({ "prefs": prefs }))
            .await
            .map_err(|e| e.user_message)?;
        client.refresh_cached_snapshot().await;
        Ok(())
    }

    pub async fn run_daemon(
        svc: Arc<AppService>,
        data_root: PathBuf,
        socket_path: PathBuf,
        _lock: InstanceLock,
    ) -> Result<(), String> {
        ensure_private_parent(&socket_path)?;
        remove_stale_socket(&socket_path).await?;

        let listener = UnixListener::bind(&socket_path)
            .map_err(|e| format!("无法绑定控制 Socket {}：{e}", socket_path.display()))?;
        let owned_socket = fs::symlink_metadata(&socket_path).map_err(|e| e.to_string())?;
        fs::set_permissions(&socket_path, fs::Permissions::from_mode(0o600))
            .map_err(|e| e.to_string())?;

        let env_report = LinuxEnvironmentReport::probe();
        let (shutdown_tx, mut shutdown_rx) = watch::channel(false);

        #[cfg(target_os = "linux")]
        let mut sigterm =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()).ok();
        #[cfg(target_os = "linux")]
        let mut sigint =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::interrupt()).ok();

        eprintln!(
            "chengliu-tui daemon v{} started (pid={}, socket={})",
            env!("CARGO_PKG_VERSION"),
            std::process::id(),
            socket_path.display()
        );

        loop {
            tokio::select! {
                accepted = listener.accept() => {
                    match accepted {
                        Ok((stream, _)) => {
                            if !verify_peer_authorized(&stream) {
                                drop(stream);
                                continue;
                            }
                            let svc_c = Arc::clone(&svc);
                            let env_c = env_report.clone();
                            let data_c = data_root.clone();
                            let sock_c = socket_path.clone();
                            let shut_tx = shutdown_tx.clone();
                            tokio::spawn(async move {
                                let _ = handle_connection(stream, svc_c, env_c, data_c, sock_c, shut_tx).await;
                            });
                        }
                        Err(e) => {
                            eprintln!("accept error: {e}");
                            tokio::time::sleep(Duration::from_millis(50)).await;
                        }
                    }
                }
                _ = shutdown_rx.changed() => {
                    if *shutdown_rx.borrow() {
                        break;
                    }
                }
                _ = async {
                    #[cfg(target_os = "linux")]
                    if let Some(s) = sigterm.as_mut() {
                        let _ = s.recv().await;
                    } else {
                        std::future::pending::<()>().await;
                    }
                    #[cfg(not(target_os = "linux"))]
                    std::future::pending::<()>().await;
                } => {
                    eprintln!("received SIGTERM, shutting down daemon cleanly...");
                    break;
                }
                _ = async {
                    #[cfg(target_os = "linux")]
                    if let Some(s) = sigint.as_mut() {
                        let _ = s.recv().await;
                    } else {
                        std::future::pending::<()>().await;
                    }
                    #[cfg(not(target_os = "linux"))]
                    std::future::pending::<()>().await;
                } => {
                    eprintln!("received SIGINT, shutting down daemon cleanly...");
                    break;
                }
            }
        }

        // Graceful shutdown: cancel pending start, disconnect proxy/TUN, clean portal logins, remove socket.
        let snap = svc.get_snapshot();
        if let Some(op) = snap.operation_id {
            let _ = svc.cancel_operation(op).await;
        }
        let _ = svc.disconnect(None).await;
        svc.cleanup_unused_portal_logins().await;
        drop(listener);
        let _ = remove_owned_socket(&socket_path, &owned_socket);
        eprintln!("chengliu-tui daemon stopped cleanly");
        Ok(())
    }

    async fn handle_connection(
        stream: UnixStream,
        svc: Arc<AppService>,
        env_report: LinuxEnvironmentReport,
        data_root: PathBuf,
        socket_path: PathBuf,
        shutdown_tx: watch::Sender<bool>,
    ) -> std::io::Result<()> {
        let (read_half, mut write_half) = stream.into_split();
        let mut reader = BufReader::new(read_half);
        let mut line = String::new();
        let n = tokio::time::timeout(
            Duration::from_secs(10),
            read_bounded_line(&mut reader, &mut line),
        )
        .await
        .map_err(|_| std::io::ErrorKind::TimedOut)??;
        if n == 0 {
            return Ok(());
        }
        let req: RpcRequest = match serde_json::from_str(line.trim()) {
            Ok(r) => r,
            Err(_) => {
                let err: RpcResponse<Value> = RpcResponse {
                    ok: false,
                    data: None,
                    error: Some(internal_err("控制请求格式无效")),
                };
                return write_json_line(&mut write_half, &err).await;
            }
        };

        match req {
            RpcRequest::Subscribe => {
                let mut rx = svc.subscribe_events();
                let header = SubscribeHeader {
                    ok: true,
                    snapshot: Some(svc.get_snapshot()),
                    env: Some(env_report),
                    daemon_pid: Some(std::process::id()),
                    error: None,
                };
                write_json_line(&mut write_half, &header).await?;
                let mut eof = [0; 1];
                loop {
                    let next = tokio::select! {
                        _ = reader.read(&mut eof) => break,
                        event = rx.recv() => event,
                    };
                    match next {
                        Ok(event) => {
                            if write_json_line(&mut write_half, &EventFrame { event })
                                .await
                                .is_err()
                            {
                                break;
                            }
                        }
                        Err(broadcast::error::RecvError::Lagged(_)) => {
                            let snapshot = svc.get_snapshot();
                            let event = AppEvent::Snapshot {
                                seq: snapshot.seq,
                                observed_at_ms: chrono::Utc::now().timestamp_millis(),
                                snapshot: Box::new(snapshot),
                            };
                            if write_json_line(&mut write_half, &EventFrame { event })
                                .await
                                .is_err()
                            {
                                break;
                            }
                        }
                        Err(broadcast::error::RecvError::Closed) => break,
                    }
                }
                Ok(())
            }
            RpcRequest::Call { method, params } => {
                let request = dispatch_rpc(
                    &method,
                    &params,
                    &svc,
                    &data_root,
                    &socket_path,
                    &shutdown_tx,
                );
                // A cancelled probe drops its RPC socket. Stop waiting on its network
                // tasks immediately, while mutations must always finish atomically.
                let res = if method == "probe_nodes" {
                    let mut eof = [0; 1];
                    tokio::select! {
                        _ = reader.read(&mut eof) => return Ok(()),
                        result = request => result,
                    }
                } else {
                    request.await
                };
                let resp = match res {
                    Ok(data) => RpcResponse {
                        ok: true,
                        data: Some(data),
                        error: None,
                    },
                    Err(error) => RpcResponse {
                        ok: false,
                        data: None,
                        error: Some(error),
                    },
                };
                write_json_line(&mut write_half, &resp).await
            }
        }
    }

    async fn dispatch_rpc(
        method: &str,
        params: &Value,
        svc: &Arc<AppService>,
        data_root: &Path,
        socket_path: &Path,
        shutdown_tx: &watch::Sender<bool>,
    ) -> Result<Value, AppError> {
        let to_val =
            |v: Result<Value, serde_json::Error>| v.map_err(|_| internal_err("响应序列化失败"));
        match method {
            "ping" => to_val(serde_json::to_value(DaemonInfo {
                pid: std::process::id(),
                version: env!("CARGO_PKG_VERSION").to_string(),
                socket_path: socket_path.to_string_lossy().into_owned(),
                data_dir: data_root.to_string_lossy().into_owned(),
            })),
            "get_snapshot" => to_val(serde_json::to_value(svc.get_snapshot())),
            "shutdown" => {
                let tx = shutdown_tx.clone();
                tokio::spawn(async move {
                    tokio::time::sleep(Duration::from_millis(50)).await;
                    let _ = tx.send(true);
                });
                Ok(json!({ "stopping": true }))
            }
            "connect" => {
                let profile_id: String = param(params, "profile_id")?;
                let revision: u64 = param(params, "revision")?;
                to_val(serde_json::to_value(
                    svc.connect(profile_id, revision).await?,
                ))
            }
            "disconnect" => {
                let reason: Option<String> = opt_param(params, "reason")?;
                to_val(serde_json::to_value(svc.disconnect(reason).await?))
            }
            "cancel_operation" => {
                let op: String = param(params, "operation_id")?;
                to_val(serde_json::to_value(svc.cancel_operation(op).await?))
            }
            "resync_session" => to_val(serde_json::to_value(svc.resync_session().await?)),
            "recheck_recovery" => to_val(serde_json::to_value(svc.recheck_recovery().await?)),
            "select_node" => {
                let sid: Option<String> = opt_param(params, "session_id")?;
                let group_tag: String = param(params, "group_tag")?;
                let member_tag: String = param(params, "member_tag")?;
                to_val(serde_json::to_value(
                    svc.select_node(sid, group_tag, member_tag).await?,
                ))
            }
            "set_routing_mode" => {
                let mode: LocalProxyRoutingMode = param(params, "mode")?;
                to_val(serde_json::to_value(svc.set_routing_mode(mode).await?))
            }
            "probe_nodes" => {
                let sid: String = param(params, "session_id")?;
                let members: Vec<String> = param(params, "members")?;
                let batch = svc.probe_nodes(sid, members).await?;
                to_val(serde_json::to_value(ProbeBatchData {
                    delays: batch.delays,
                    countries: batch
                        .countries
                        .into_iter()
                        .map(|c| c.map(str::to_string))
                        .collect(),
                }))
            }
            "update_preferences" => {
                let prefs: UserPreferences = param(params, "prefs")?;
                to_val(serde_json::to_value(svc.update_preferences(prefs)?))
            }
            "preview_import_file" => {
                let path: String = param(params, "path")?;
                let suggested_name: Option<String> = opt_param(params, "suggested_name")?;
                to_val(serde_json::to_value(
                    svc.preview_import_file(path, suggested_name)?,
                ))
            }
            "preview_import_url" => {
                let url: String = param(params, "url")?;
                let allow_http: bool = opt_param(params, "allow_http")?.unwrap_or(false);
                let suggested_name: Option<String> = opt_param(params, "suggested_name")?;
                to_val(serde_json::to_value(
                    svc.preview_import_url(url, allow_http, suggested_name)
                        .await?,
                ))
            }
            "stage_rules" => {
                let preview_id: String = param(params, "preview_id")?;
                let raw_sha256: String = param(params, "raw_sha256")?;
                let consent_http: bool = opt_param(params, "consent_http")?.unwrap_or(false);
                to_val(serde_json::to_value(
                    svc.stage_rules(preview_id, raw_sha256, consent_http)
                        .await?,
                ))
            }
            "commit_profile" => {
                let staged_id: String = param(params, "staged_id")?;
                let name: String = param(params, "name")?;
                let replace_revision: Option<u64> = opt_param(params, "replace_revision")?;
                let activate: bool = opt_param(params, "activate")?.unwrap_or(true);
                to_val(serde_json::to_value(svc.commit_profile(
                    staged_id,
                    name,
                    replace_revision,
                    activate,
                )?))
            }
            "save_preview_only" => {
                let preview_id: String = param(params, "preview_id")?;
                let name: String = param(params, "name")?;
                to_val(serde_json::to_value(
                    svc.save_preview_only(preview_id, name)?,
                ))
            }
            "activate_profile" => {
                let profile_id: String = param(params, "profile_id")?;
                let disconnect_if_connected = opt_param(params, "allow_http")?.unwrap_or(false);
                to_val(serde_json::to_value(
                    svc.activate_profile(profile_id, disconnect_if_connected)
                        .await?,
                ))
            }
            "rollback_profile" => {
                let profile_id: String = param(params, "profile_id")?;
                to_val(serde_json::to_value(svc.rollback_profile(profile_id)?))
            }
            "delete_profile" => {
                let profile_id: String = param(params, "profile_id")?;
                to_val(serde_json::to_value(svc.delete_profile(profile_id)?))
            }
            "refresh_profile_preview" => {
                let profile_id: String = param(params, "profile_id")?;
                let allow_http: bool = opt_param(params, "allow_http")?.unwrap_or(false);
                to_val(serde_json::to_value(
                    svc.refresh_profile_preview(profile_id, allow_http).await?,
                ))
            }
            "begin_portal_login" => {
                let base_url: String = param(params, "base_url")?;
                let user_name: String = param(params, "user_name")?;
                let password: String = param(params, "password")?;
                let step = svc
                    .begin_portal_login(base_url, user_name, password, None, None, None)
                    .await?;
                to_val(serde_json::to_value(step))
            }
            "resume_portal_login" => {
                let waiting_id: String = param(params, "waiting_id")?;
                let server: Option<String> = opt_param(params, "server")?;
                let step = svc.resume_portal_login(waiting_id, server).await?;
                to_val(serde_json::to_value(step))
            }
            "discard_portal_login" => {
                let handle: String = param(params, "handle")?;
                let _ = svc.discard_portal_login(&handle).await;
                Ok(json!({}))
            }
            "cleanup_unused_portal_logins" => {
                svc.cleanup_unused_portal_logins().await;
                Ok(json!({}))
            }
            "sync_portal_config" => {
                let profile_id: String = param(params, "profile_id")?;
                let revision: u64 = param(params, "revision")?;
                to_val(serde_json::to_value(
                    svc.sync_portal_config(&profile_id, revision).await?,
                ))
            }
            "portal_overview" => {
                let profile_id: String = param(params, "profile_id")?;
                to_val(serde_json::to_value(
                    svc.portal_overview(&profile_id).await?,
                ))
            }
            "portal_announcements" => {
                let profile_id: String = param(params, "profile_id")?;
                to_val(serde_json::to_value(
                    svc.portal_announcements(&profile_id).await?,
                ))
            }
            "portal_logout" => {
                let profile_id: String = param(params, "profile_id")?;
                to_val(serde_json::to_value(svc.portal_logout(&profile_id).await?))
            }
            "portal_devices" => {
                let id: String = param(params, "profile_id")?;
                to_val(serde_json::to_value(svc.portal_devices(&id).await?))
            }
            "portal_revoke_device" => {
                let id: String = param(params, "profile_id")?;
                let device: String = param(params, "device")?;
                to_val(serde_json::to_value(
                    svc.portal_revoke_device(&id, &device).await?,
                ))
            }
            "portal_mark_read" => {
                let id: String = param(params, "profile_id")?;
                to_val(serde_json::to_value(
                    svc.portal_mark_announcements_read(&id, vec![], true)
                        .await?,
                ))
            }
            "prepare_core_online" => to_val(serde_json::to_value(svc.prepare_core_online().await?)),
            "prepare_core_offline" => {
                let path: String = param(params, "path")?;
                to_val(serde_json::to_value(svc.prepare_core_offline(path).await?))
            }
            "inspect_core" => to_val(serde_json::to_value(svc.inspect_core())),
            "check_app_update" => to_val(serde_json::to_value(svc.check_app_update().await?)),
            "clear_logs" => to_val(serde_json::to_value(svc.clear_logs()?)),
            "export_sanitized_logs" => to_val(serde_json::to_value(svc.export_sanitized_logs())),
            other => Err(AppError::new(
                ErrorCode::ValidationFailed,
                ErrorStage::Internal,
                format!("未知的控制接口方法：{other}"),
            )),
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;
        use std::os::unix::{fs::symlink, net::UnixListener as StdListener};

        #[tokio::test]
        async fn preserves_existing_files_directories_and_live_sockets() {
            let dir = tempfile::tempdir().unwrap();
            fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o755)).unwrap();
            let file = dir.path().join("saved");
            fs::write(&file, b"keep").unwrap();
            ensure_private_parent(&file).unwrap();
            assert_eq!(fs::metadata(dir.path()).unwrap().mode() & 0o777, 0o755);
            assert!(remove_stale_socket(&file).await.is_err());
            let alias = dir.path().join("alias");
            symlink(&file, &alias).unwrap();
            assert!(remove_stale_socket(&alias).await.is_err());
            assert_eq!(fs::read(&file).unwrap(), b"keep");
            let path = dir.path().join("control.sock");
            let live = StdListener::bind(&path).unwrap();
            assert!(remove_stale_socket(&path).await.is_err());
            let owned = fs::metadata(&path).unwrap();
            drop(live);
            // Concurrent environment probes can briefly inherit the listener until exec.
            // Verify the fixture has actually stopped accepting before testing cleanup.
            tokio::time::timeout(Duration::from_secs(2), async {
                loop {
                    match UnixStream::connect(&path).await {
                        Err(e) if e.kind() == std::io::ErrorKind::ConnectionRefused => break,
                        Err(e) => panic!("unexpected socket state: {e}"),
                        Ok(_) => tokio::time::sleep(Duration::from_millis(10)).await,
                    }
                }
            })
            .await
            .expect("listener is still active");
            remove_stale_socket(&path).await.unwrap();
            fs::write(&path, b"replacement").unwrap();
            remove_owned_socket(&path, &owned).unwrap();
            assert_eq!(fs::read(path).unwrap(), b"replacement");
        }
    }
}

#[cfg(unix)]
pub use unix_impl::{
    ensure_daemon_running, raw_call, resolve_socket_path, run_daemon, try_connect_existing,
    DaemonClient,
};
