mod app;
mod cli;
mod client;
mod daemon;
mod terminal;
mod ui;

use crate::app::{BgMessage, TuiApp};
use crate::cli::{Cli, Commands, CoreCommand, ModeArg};
use crate::client::ServiceClient;
use chengliu_app::{AppConfig, AppService, KernelRuntime};
#[cfg(unix)]
use chengliu_contract::ConnectionPhase;
use chengliu_contract::ProxyMode;
use chengliu_core_dist::current_manifest;
use chengliu_linux_runtime::net_probe::check_tcp_loopback_port_available;
use chengliu_linux_runtime::{InstanceLock, LinuxEnvironmentReport};
use chengliu_storage::ProfileStore;
use clap::Parser;
use crossterm::event::{Event, EventStream};
use futures_util::StreamExt;
use std::path::Path;
use std::process::ExitCode;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

#[tokio::main]
async fn main() -> ExitCode {
    let cli = Cli::parse();
    match run(cli).await {
        Ok(()) => ExitCode::SUCCESS,
        Err(msg) => {
            eprintln!("错误：{msg}");
            ExitCode::from(1)
        }
    }
}

fn build_runtime(store: ProfileStore) -> Arc<dyn KernelRuntime> {
    #[cfg(target_os = "linux")]
    {
        Arc::new(chengliu_linux_runtime::LinuxKernelRuntime::new(store))
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = store;
        Arc::new(chengliu_app::FakeKernelRuntime::new())
    }
}

fn require_linux_root() -> Result<(), String> {
    #[cfg(target_os = "linux")]
    if !LinuxEnvironmentReport::probe().is_root {
        return Err("请使用 root 权限运行澄流 Linux 终端客户端（例如：sudo chengliu-tui）".into());
    }
    Ok(())
}

async fn apply_initial_prefs(
    svc: &Arc<AppService>,
    has_saved_prefs: bool,
    mode: Option<ModeArg>,
    port: Option<u16>,
) -> Result<(), String> {
    if mode.is_some() || port.is_some() || !has_saved_prefs {
        let mut prefs = svc.get_snapshot().preferences;
        if let Some(m) = mode {
            prefs.proxy_mode = match m {
                ModeArg::Local => ProxyMode::LocalProxy,
                ModeArg::Tun => ProxyMode::Tun,
            };
        } else if !has_saved_prefs {
            // Linux TUI runs as root and defaults to TUN on first launch.
            prefs.proxy_mode = ProxyMode::Tun;
        }
        if let Some(p) = port {
            prefs.local_proxy_port = p;
        }
        svc.update_preferences(prefs).map_err(|e| e.user_message)?;
    }
    Ok(())
}

fn terminal_config() -> AppConfig {
    AppConfig {
        require_http_consent: true,
        ..Default::default()
    }
}

async fn init_local_service(
    data_root: &Path,
    mode: Option<ModeArg>,
    port: Option<u16>,
) -> Result<(Arc<AppService>, InstanceLock), String> {
    let has_saved_prefs = data_root.join("preferences.json").is_file();
    chengliu_storage::reject_symlinks_or_reparse_points(data_root).map_err(|e| e.user_message)?;
    let lock = InstanceLock::acquire(data_root).map_err(|e| e.user_message)?;
    let store = ProfileStore::new(data_root.to_path_buf()).map_err(|e| e.user_message)?;
    let runtime = build_runtime(store.clone());
    let svc = AppService::new(store, runtime, terminal_config()).map_err(|e| e.user_message)?;
    let _ = svc.inspect_recovery().await;
    apply_initial_prefs(&svc, has_saved_prefs, mode, port).await?;
    Ok((svc, lock))
}

fn print_status_summary(
    snap: &chengliu_contract::AppSnapshot,
    daemon_pid: Option<u32>,
    json: bool,
) {
    if json {
        let mut val = serde_json::to_value(snap).unwrap_or_else(|_| serde_json::json!({}));
        if let Some(obj) = val.as_object_mut() {
            obj.insert(
                "daemon".into(),
                serde_json::json!({
                    "running": daemon_pid.is_some(),
                    "pid": daemon_pid,
                }),
            );
        }
        println!(
            "{}",
            serde_json::to_string_pretty(&val).unwrap_or_else(|_| "{}".into())
        );
        return;
    }

    println!("澄流 TUI v{}", snap.app_version);
    println!(
        "后台服务: {}",
        match daemon_pid {
            Some(pid) => format!("运行中 (PID {pid})"),
            None => "未运行".to_string(),
        }
    );
    println!("阶段: {:?}", snap.phase);
    println!(
        "核心: v{} ({}) [{}]",
        snap.core.target_version,
        snap.core.target_arch,
        if snap.core.verified {
            "已就绪"
        } else {
            "未安装"
        }
    );
    if let Some(node) = snap.active_node.as_deref() {
        println!("当前节点: {node}");
    }
    if let Some(mode) = snap.active_proxy_mode {
        println!("当前模式: {mode:?}");
    }
    println!("配置数: {}", snap.profiles.len());
    if let Some(active) = snap
        .active_profile_id
        .as_deref()
        .and_then(|id| snap.profiles.iter().find(|p| p.id == id))
    {
        println!(
            "活动配置: {} (rev={}, 节点={}, 首选={})",
            active.name,
            active.revision,
            active.node_count,
            active.preferred_node.as_deref().unwrap_or("-")
        );
    }
    if !snap.recovery_items.is_empty() {
        println!("待恢复项: {}", snap.recovery_items.len());
    }
}

async fn run(cli: Cli) -> Result<(), String> {
    let data_root = std::path::absolute(cli.data_dir.unwrap_or_else(ProfileStore::default_root))
        .map_err(|e| e.to_string())?;
    #[cfg(unix)]
    let socket_path = daemon::resolve_socket_path(&data_root, cli.socket.as_deref());

    match cli.command {
        Some(Commands::Daemon) => {
            require_linux_root()?;
            #[cfg(unix)]
            {
                let (svc, lock) = init_local_service(&data_root, cli.mode, cli.port).await?;
                return daemon::run_daemon(svc, data_root, socket_path, lock).await;
            }
            #[cfg(not(unix))]
            {
                return Err("后台守护服务仅支持 Linux / Unix 环境。".into());
            }
        }
        Some(Commands::Connect { profile }) => {
            require_linux_root()?;
            #[cfg(unix)]
            {
                let d = daemon::ensure_daemon_running(&data_root, &socket_path, cli.mode, cli.port)
                    .await?;
                let client = ServiceClient::Daemon(Box::new(d));
                let snap = client.fetch_snapshot().await.map_err(|e| e.user_message)?;
                let target_profile = if let Some(pid) = profile {
                    snap.profiles
                        .iter()
                        .find(|p| p.id == pid)
                        .cloned()
                        .ok_or_else(|| format!("未找到配置：{pid}"))?
                } else {
                    let active_id = snap.active_profile_id.as_deref().ok_or_else(|| {
                        "尚未启用任何配置，请先导入配置或登录 SBM 账号".to_string()
                    })?;
                    snap.profiles
                        .iter()
                        .find(|p| p.id == active_id)
                        .cloned()
                        .ok_or_else(|| "未找到当前活动配置".to_string())?
                };
                if !snap.core.verified {
                    return Err(
                        "代理核心尚未就绪，请先运行 `sudo chengliu-tui core install`".into(),
                    );
                }
                if snap.active_profile_id.as_ref() != Some(&target_profile.id) {
                    client
                        .activate_profile(target_profile.id.clone(), false)
                        .await
                        .map_err(|e| e.user_message)?;
                }
                client
                    .connect(target_profile.id.clone(), target_profile.revision)
                    .await
                    .map_err(|e| e.user_message)?;
                let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
                loop {
                    let cur = client.fetch_snapshot().await.map_err(|e| e.user_message)?;
                    match cur.phase {
                        ConnectionPhase::Connected => {
                            println!(
                                "已连接（后台运行中）：{} / {} ({:?})",
                                target_profile.name,
                                cur.active_node.as_deref().unwrap_or("-"),
                                cur.active_proxy_mode.unwrap_or(cur.preferences.proxy_mode)
                            );
                            return Ok(());
                        }
                        ConnectionPhase::Failed | ConnectionPhase::RecoveryPending => {
                            let msg = cur.last_error.map(|e| e.user_message).unwrap_or_else(|| {
                                "启动失败，请运行 `sudo chengliu-tui` 查看日志".into()
                            });
                            return Err(msg);
                        }
                        ConnectionPhase::Disconnected
                            if tokio::time::Instant::now() >= deadline =>
                        {
                            return Err("连接已中断或超时".into());
                        }
                        _ => {}
                    }
                    if tokio::time::Instant::now() >= deadline {
                        return Err(
                            "等待连接就绪超时，请运行 `sudo chengliu-tui status` 查看状态".into(),
                        );
                    }
                    tokio::time::sleep(Duration::from_millis(250)).await;
                }
            }
            #[cfg(not(unix))]
            {
                let _ = profile;
                return Err("此命令仅支持 Linux / Unix 环境。".into());
            }
        }
        Some(Commands::Disconnect) => {
            require_linux_root()?;
            #[cfg(unix)]
            {
                let Some(d) = daemon::try_connect_existing(&socket_path).await else {
                    InstanceLock::ensure_idle(&data_root).map_err(|e| e.user_message)?;
                    println!("后台守护服务未运行，当前无活动连接。");
                    return Ok(());
                };
                let client = ServiceClient::Daemon(Box::new(d));
                let after = client.disconnect(None).await.map_err(|e| e.user_message)?;
                if !after.recovery_items.is_empty() {
                    println!(
                        "已断开，但存在 {} 项待核查残留。",
                        after.recovery_items.len()
                    );
                } else {
                    println!("已断开连接（后台守护服务仍在运行）。");
                }
                return Ok(());
            }
            #[cfg(not(unix))]
            {
                return Err("此命令仅支持 Linux / Unix 环境。".into());
            }
        }
        Some(Commands::Stop) => {
            require_linux_root()?;
            #[cfg(unix)]
            {
                let Some(d) = daemon::try_connect_existing(&socket_path).await else {
                    InstanceLock::ensure_idle(&data_root).map_err(|e| e.user_message)?;
                    println!("后台守护服务未运行。");
                    return Ok(());
                };
                let pid = d.pid();
                let client = ServiceClient::Daemon(Box::new(d));
                let _ = client.disconnect(None).await;
                client.daemon_shutdown().await.map_err(|e| e.user_message)?;
                let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
                while tokio::time::Instant::now() < deadline {
                    if daemon::DaemonClient::ping(&socket_path).await.is_err() {
                        println!("已断开连接并停止后台守护服务（PID {pid}）。");
                        return Ok(());
                    }
                    tokio::time::sleep(Duration::from_millis(150)).await;
                }
                return Err(
                    "后台服务停止等待超时，请查看 daemon.log 或 `systemctl status chengliu-tui`"
                        .into(),
                );
            }
            #[cfg(not(unix))]
            {
                return Err("此命令仅支持 Linux / Unix 环境。".into());
            }
        }
        Some(Commands::Doctor) => {
            let store =
                ProfileStore::for_inspection(data_root.clone()).map_err(|e| e.user_message)?;
            #[cfg(unix)]
            let daemon_pid = daemon::DaemonClient::ping(&socket_path)
                .await
                .ok()
                .map(|d| d.pid);
            #[cfg(not(unix))]
            let daemon_pid: Option<u32> = None;
            #[cfg(unix)]
            run_doctor(&store, daemon_pid, Some(&socket_path));
            #[cfg(not(unix))]
            run_doctor(&store, daemon_pid, None);
            return Ok(());
        }
        Some(Commands::Core { action }) => {
            let (client, _lock) = resolve_cli_client(
                &data_root,
                #[cfg(unix)]
                &socket_path,
            )
            .await?;
            match action {
                CoreCommand::Inspect => {
                    let info = client.inspect_core().await.map_err(|e| e.user_message)?;
                    println!("版本: v{} ({})", info.target_version, info.target_arch);
                    println!("已安装: {}", if info.installed { "是" } else { "否" });
                    println!("已校验: {}", if info.verified { "是" } else { "否" });
                    println!("SHA-256: {}", info.exe_sha256);
                    println!("官方源: {}", info.source_url);
                }
                CoreCommand::Install { offline } => {
                    let info = if let Some(path) = offline {
                        eprintln!("正在离线校验并安装 {} …", path.display());
                        client
                            .prepare_core_offline(path.to_string_lossy().into_owned())
                            .await
                            .map_err(|e| e.user_message)?
                    } else {
                        eprintln!("正在从官方源下载并校验 sing-box 内核…");
                        client
                            .prepare_core_online()
                            .await
                            .map_err(|e| e.user_message)?
                    };
                    println!(
                        "核心安装成功: v{} ({}) [SHA256={}]",
                        info.target_version, info.target_arch, info.exe_sha256
                    );
                }
            }
            return Ok(());
        }
        Some(Commands::Import {
            file,
            url,
            name,
            allow_http,
            activate,
        }) => {
            let (client, _lock) = resolve_cli_client(
                &data_root,
                #[cfg(unix)]
                &socket_path,
            )
            .await?;
            let preview = if let Some(path) = file {
                client
                    .preview_import_file(path.to_string_lossy().into_owned(), name.clone())
                    .await
                    .map_err(|e| e.user_message)?
            } else if let Some(raw_url) = url {
                client
                    .preview_import_url(raw_url, allow_http, name.clone())
                    .await
                    .map_err(|e| e.user_message)?
            } else {
                return Err("请指定 --file <路径> 或 --url <地址>".into());
            };
            let staged = client
                .stage_rules(
                    preview.preview_id.clone(),
                    preview.raw_sha256.clone(),
                    allow_http,
                )
                .await
                .map_err(|e| e.user_message)?;
            let final_name = name.unwrap_or(preview.suggested_name);
            let sum = client
                .commit_profile(staged.staged_id, final_name, None, activate)
                .await
                .map_err(|e| e.user_message)?;
            println!(
                "已导入配置「{}」(ID={}, rev={}, 节点={}, 内核检查={})",
                sum.name,
                sum.id,
                sum.revision,
                sum.node_count,
                if sum.check_passed {
                    "通过"
                } else {
                    "待检查"
                }
            );
            return Ok(());
        }
        Some(Commands::Status { json }) => {
            #[cfg(unix)]
            if let Ok(info) = daemon::DaemonClient::ping(&socket_path).await {
                let snap = daemon::raw_call(&socket_path, "get_snapshot", serde_json::json!({}))
                    .await
                    .map_err(|e| e.user_message)?;
                print_status_summary(&snap, Some(info.pid), json);
                return Ok(());
            }
            InstanceLock::ensure_idle(&data_root).map_err(|e| e.user_message)?;
            let store =
                ProfileStore::for_inspection(data_root.clone()).map_err(|e| e.user_message)?;
            let mut snap = AppService::offline_snapshot(store.clone(), build_runtime(store))
                .map_err(|e| e.user_message)?;
            if !data_root.join("preferences.json").is_file() {
                snap.preferences.proxy_mode = ProxyMode::Tun;
            }
            if data_root.join("recovery.json").exists() {
                snap.cleanup_required = true;
                snap.phase = chengliu_contract::ConnectionPhase::RecoveryPending;
                snap.recovery_items.push(chengliu_contract::RecoveryItem {
                    category: "ledger".into(),
                    identifier: "recovery.json".into(),
                    description: "发现会话记录，启动后台服务后核查".into(),
                    owned_by_session: false,
                    modified_externally: false,
                });
            }
            print_status_summary(&snap, None, json);
            return Ok(());
        }
        None => {}
    }

    require_linux_root()?;

    #[cfg(not(target_os = "linux"))]
    {
        if std::env::var_os("CHENGLIU_TUI_DEMO").is_none() {
            return Err(
                "chengliu-tui 面向无头 Linux 与 WSL2 运行；Windows 请使用图形客户端或运行 `chengliu-tui doctor`。"
                    .into(),
            );
        }
    }

    #[cfg(unix)]
    {
        let daemon_client =
            daemon::ensure_daemon_running(&data_root, &socket_path, cli.mode, cli.port).await?;
        let env_report = daemon_client.env_report().clone();
        let closed_rx = daemon_client.closed_watch();
        let service = ServiceClient::Daemon(Box::new(daemon_client));
        let outcome = run_tui_loop(service.clone(), data_root, env_report, Some(closed_rx)).await?;
        if outcome.daemon_lost {
            println!("后台守护服务已退出。");
        } else if outcome.detached {
            let snap = service
                .fetch_snapshot()
                .await
                .unwrap_or_else(|_| service.get_snapshot());
            if matches!(
                snap.phase,
                ConnectionPhase::Connected
                    | ConnectionPhase::Preparing
                    | ConnectionPhase::Starting
                    | ConnectionPhase::ControlApiLost
            ) {
                println!(
                    "澄流后台服务仍在运行（状态：{:?}，节点：{}）。随时执行 `sudo chengliu-tui` 重新接入，或执行 `sudo chengliu-tui disconnect` 断开连接。",
                    snap.phase,
                    snap.active_node.as_deref().unwrap_or("-")
                );
            } else {
                println!(
                    "已退出界面（后台服务 PID {} 待命中）。随时执行 `sudo chengliu-tui` 重新接入，或执行 `sudo chengliu-tui stop` 停止服务。",
                    service.daemon_pid().unwrap_or(0)
                );
            }
        }
        Ok(())
    }

    #[cfg(not(unix))]
    {
        let (svc, _lock) = init_local_service(&data_root, cli.mode, cli.port).await?;
        let env_report = LinuxEnvironmentReport::probe();
        let _ = run_tui_loop(ServiceClient::Local(svc), data_root, env_report, None).await?;
        Ok(())
    }
}

async fn resolve_cli_client(
    data_root: &Path,
    #[cfg(unix)] socket_path: &Path,
) -> Result<(ServiceClient, Option<InstanceLock>), String> {
    #[cfg(unix)]
    if let Some(d) = daemon::try_connect_existing(socket_path).await {
        return Ok((ServiceClient::Daemon(Box::new(d)), None));
    }
    chengliu_storage::reject_symlinks_or_reparse_points(data_root).map_err(|e| e.user_message)?;
    let lock = InstanceLock::acquire(data_root).map_err(|e| e.user_message)?;
    let store = ProfileStore::new(data_root.to_path_buf()).map_err(|e| e.user_message)?;
    let runtime = build_runtime(store.clone());
    let svc = AppService::new(store, runtime, terminal_config()).map_err(|e| e.user_message)?;
    Ok((ServiceClient::Local(svc), Some(lock)))
}

fn run_doctor(store: &ProfileStore, daemon_pid: Option<u32>, socket_path: Option<&Path>) {
    let report = LinuxEnvironmentReport::probe();
    let manifest = current_manifest();
    let bundled_dir = std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(|d| d.join("bundled")));
    let core_info = chengliu_core_dist::inspect_core_with_bundled(
        manifest,
        &store.cores_dir(),
        bundled_dir.as_deref(),
    );
    let prefs = store.load_preferences();
    let port_free = check_tcp_loopback_port_available(prefs.local_proxy_port);

    println!("=== 澄流 Linux / WSL2 环境自检 (doctor) ===");
    println!("客户端版本  : v{}", env!("CARGO_PKG_VERSION"));
    println!(
        "操作系统    : {} ({})",
        report.os_pretty_name, report.kernel_release
    );
    println!(
        "运行环境    : {}",
        if report.is_wsl {
            format!(
                "WSL2 ({})",
                report.wsl_distro.as_deref().unwrap_or("unknown")
            )
        } else {
            "原生/无头 Linux".to_string()
        }
    );
    println!("数据目录    : {}", store.root().display());
    println!(
        "后台服务    : {}{}",
        match daemon_pid {
            Some(pid) => format!("运行中 (PID {pid})"),
            None => "未运行（执行 `sudo chengliu-tui` 时将自动拉起）".to_string(),
        },
        socket_path
            .map(|p| format!(" · {}", p.display()))
            .unwrap_or_default()
    );
    println!(
        "代理核心    : v{} ({}) · {}",
        core_info.target_version,
        core_info.target_arch,
        if core_info.verified {
            "已校验就绪"
        } else if core_info.installed {
            "已存在但校验未通过"
        } else if core_info.bundled {
            "未解压（已检测到随包内置内核，首次启动或运行 `core install` 自动校验安装）"
        } else {
            "未安装（运行 `chengliu-tui core install`）"
        }
    );
    println!(
        "本地代理端口: 127.0.0.1:{} · {}",
        prefs.local_proxy_port,
        if port_free { "可用" } else { "已被占用" }
    );
    println!(
        "TUN 权限    : /dev/net/tun={} · root={}",
        if report.tun_device_exists {
            "存在"
        } else {
            "缺失"
        },
        report.is_root
    );
    if report.can_start_tun() {
        println!("TUN 就绪    : 可直接启动 Linux TUN 模式");
    } else if report.tun_device_exists {
        println!("TUN 提示    : 启动 TUI 与 TUN 需要 root 权限，请使用 `sudo chengliu-tui`");
    }
    println!("DNS 解析器  : {}", report.dns_summary);
    println!(
        "IPv6 路由   : {}",
        if report.has_ipv6_default_route {
            "存在公网 IPv6 默认路由（TUN 启用双栈）"
        } else {
            "仅 IPv4 默认路由（TUN 自动收敛为 IPv4-only）"
        }
    );
    println!(
        "防火墙工具  : nft={} · iptables={}（本客户端 TUN 不依赖 auto_redirect）",
        report.has_nft, report.has_iptables
    );
    println!(
        "自动排除子网: {}",
        if report.host_route_excludes.is_empty() {
            "（无）".to_string()
        } else {
            report.host_route_excludes.join(", ")
        }
    );
    println!(
        "宿主机接口  : {}",
        if report.existing_interfaces.is_empty() {
            "（无）".to_string()
        } else {
            report.existing_interfaces.join(", ")
        }
    );
}

#[cfg_attr(not(unix), allow(dead_code))]
struct LoopOutcome {
    detached: bool,
    daemon_lost: bool,
}

async fn run_tui_loop(
    svc: ServiceClient,
    data_root: std::path::PathBuf,
    env_report: LinuxEnvironmentReport,
    mut daemon_closed: Option<tokio::sync::watch::Receiver<bool>>,
) -> Result<LoopOutcome, String> {
    let mut guard = terminal::TerminalGuard::enter()
        .map_err(|e| format!("无法初始化终端（请确认在 TTY/SSH/tmux 交互终端中运行）：{e}"))?;

    let (bg_tx, mut bg_rx) = mpsc::unbounded_channel::<BgMessage>();
    let mut app = TuiApp::new(svc.clone(), data_root, env_report, bg_tx);
    app.refresh_portal_background();

    let mut event_rx = svc.subscribe_events();
    let mut term_events = EventStream::new();
    let mut tick = tokio::time::interval(Duration::from_millis(250));
    let mut daemon_lost = false;
    #[cfg(unix)]
    let mut sigterm =
        tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()).ok();

    let mut dirty = true;
    while !app.should_quit {
        if dirty {
            guard
                .terminal_mut()
                .draw(|frame| ui::render(frame, &app))
                .map_err(|e| format!("终端渲染失败：{e}"))?;
        }
        dirty = true;

        tokio::select! {
            _ = tick.tick() => {
                dirty = app.tick();
            }
            Some(bg) = bg_rx.recv() => {
                app.apply_bg_message(bg);
            }
            ev = event_rx.recv() => {
                match ev {
                    Ok(app_event) => {
                        app.apply_event(app_event);
                        // Coalesce a burst of daemon events without starving the keyboard.
                        for _ in 0..31 {
                            match event_rx.try_recv() {
                                Ok(event) => app.apply_event(event),
                                Err(tokio::sync::broadcast::error::TryRecvError::Lagged(_)) => {
                                    app.snapshot = svc.fetch_snapshot().await.unwrap_or_else(|_| svc.get_snapshot());
                                    app.clamp_selections();
                                    break;
                                }
                                Err(_) => break,
                            }
                        }
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                        app.snapshot = svc.fetch_snapshot().await.unwrap_or_else(|_| svc.get_snapshot());
                        app.clamp_selections();
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => {
                        daemon_lost = svc.is_daemon() && !app.exiting;
                        break;
                    }
                }
            }
            _ = async {
                if let Some(rx) = daemon_closed.as_mut() {
                    let _ = rx.changed().await;
                } else {
                    std::future::pending::<()>().await;
                }
            } => {
                if !app.exiting {
                    daemon_lost = true;
                }
                break;
            }
            maybe_term = term_events.next() => {
                match maybe_term {
                    Some(Ok(Event::Key(key))) => app.handle_key(key),
                    Some(Ok(Event::Resize(_, _))) => {}
                    Some(Err(_)) | None => {
                        if svc.is_daemon() {
                            app.detached = true;
                        }
                        break;
                    }
                    _ => {}
                }
            }
            _ = async {
                #[cfg(unix)]
                if let Some(s) = sigterm.as_mut() {
                    let _ = s.recv().await;
                } else {
                    std::future::pending::<()>().await;
                }
                #[cfg(not(unix))]
                std::future::pending::<()>().await;
            } => {
                // Closing the TUI client only detaches in daemon mode;
                // stopping the daemon itself disconnects and cleans up TUN.
                app.detach_or_exit();
            }
        }
    }

    drop(guard);
    Ok(LoopOutcome {
        detached: app.detached,
        daemon_lost,
    })
}
