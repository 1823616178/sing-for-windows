mod app;
mod cli;
mod terminal;
mod ui;

use crate::app::{BgMessage, TuiApp};
use crate::cli::{Cli, Commands, CoreCommand, ModeArg};
use chengliu_app::{AppConfig, AppService, KernelRuntime};
use chengliu_contract::ProxyMode;
use chengliu_core_dist::{current_manifest, version_install_dir};
use chengliu_linux_runtime::net_probe::{
    binary_has_cap_net_admin, check_tcp_loopback_port_available, is_path_on_nosuid_mount,
};
use chengliu_linux_runtime::{InstanceLock, LinuxEnvironmentReport};
use chengliu_storage::ProfileStore;
use clap::Parser;
use crossterm::event::{Event, EventStream};
use futures_util::StreamExt;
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

async fn run(cli: Cli) -> Result<(), String> {
    let data_root = cli.data_dir.unwrap_or_else(ProfileStore::default_root);
    let store = ProfileStore::new(data_root.clone()).map_err(|e| e.user_message)?;

    match cli.command {
        Some(Commands::Doctor) => {
            run_doctor(&store);
            return Ok(());
        }
        Some(Commands::Core { action }) => {
            let runtime = build_runtime(store.clone());
            let svc = AppService::new(store, runtime, AppConfig::default())
                .map_err(|e| e.user_message)?;
            match action {
                CoreCommand::Inspect => {
                    let info = svc.inspect_core();
                    println!("版本: v{} ({})", info.target_version, info.target_arch);
                    println!("已安装: {}", if info.installed { "是" } else { "否" });
                    println!("已校验: {}", if info.verified { "是" } else { "否" });
                    println!("SHA-256: {}", info.exe_sha256);
                    println!("官方源: {}", info.source_url);
                }
                CoreCommand::Install { offline } => {
                    let info = if let Some(path) = offline {
                        eprintln!("正在离线校验并安装 {} …", path.display());
                        svc.prepare_core_offline(path.to_string_lossy().into_owned())
                            .await
                            .map_err(|e| e.user_message)?
                    } else {
                        eprintln!("正在从官方源下载并校验 sing-box 内核…");
                        svc.prepare_core_online().await.map_err(|e| e.user_message)?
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
            let runtime = build_runtime(store.clone());
            let svc = AppService::new(store, runtime, AppConfig::default())
                .map_err(|e| e.user_message)?;
            let preview = if let Some(path) = file {
                svc.preview_import_file(path.to_string_lossy().into_owned(), name.clone())
                    .map_err(|e| e.user_message)?
            } else if let Some(raw_url) = url {
                svc.preview_import_url(raw_url, allow_http, name.clone())
                    .await
                    .map_err(|e| e.user_message)?
            } else {
                return Err("请指定 --file <路径> 或 --url <地址>".into());
            };
            let staged = svc
                .stage_rules(
                    preview.preview_id.clone(),
                    preview.raw_sha256.clone(),
                    allow_http || preview.summary.has_http_rules,
                )
                .await
                .map_err(|e| e.user_message)?;
            let final_name = name.unwrap_or(preview.suggested_name);
            let sum = svc
                .commit_profile(staged.staged_id, final_name, None, activate)
                .map_err(|e| e.user_message)?;
            println!(
                "已导入配置「{}」(ID={}, rev={}, 节点={}, 内核检查={})",
                sum.name,
                sum.id,
                sum.revision,
                sum.node_count,
                if sum.check_passed { "通过" } else { "待检查" }
            );
            return Ok(());
        }
        Some(Commands::Status { json }) => {
            let runtime = build_runtime(store.clone());
            let svc = AppService::new(store, runtime, AppConfig::default())
                .map_err(|e| e.user_message)?;
            let _ = svc.inspect_recovery().await;
            let snap = svc.get_snapshot();
            if json {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&snap).unwrap_or_else(|_| "{}".into())
                );
            } else {
                println!("澄流 TUI v{}", snap.app_version);
                println!("阶段: {:?}", snap.phase);
                println!(
                    "核心: v{} ({}) [{}]",
                    snap.core.target_version,
                    snap.core.target_arch,
                    if snap.core.verified { "已就绪" } else { "未安装" }
                );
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
            return Ok(());
        }
        None => {}
    }

    #[cfg(not(target_os = "linux"))]
    {
        if std::env::var_os("CHENGLIU_TUI_DEMO").is_none() {
            return Err(
                "chengliu-tui 面向无头 Linux 与 WSL2 运行；Windows 请使用图形客户端或运行 `chengliu-tui doctor`。"
                    .into(),
            );
        }
    }

    let _instance_lock = InstanceLock::acquire(store.root()).map_err(|e| e.user_message)?;
    let env_report = LinuxEnvironmentReport::probe();
    let runtime = build_runtime(store.clone());
    let svc = AppService::new(store, runtime, AppConfig::default())
        .map_err(|e| e.user_message)?;
    let _ = svc.inspect_recovery().await;

    if cli.mode.is_some() || cli.port.is_some() {
        let mut prefs = svc.get_snapshot().preferences;
        if let Some(m) = cli.mode {
            prefs.proxy_mode = match m {
                ModeArg::Local => ProxyMode::LocalProxy,
                ModeArg::Tun => ProxyMode::Tun,
            };
        }
        if let Some(p) = cli.port {
            prefs.local_proxy_port = p;
        }
        svc.update_preferences(prefs).map_err(|e| e.user_message)?;
    }

    run_tui_loop(svc, data_root, env_report).await
}

fn run_doctor(store: &ProfileStore) {
    let report = LinuxEnvironmentReport::probe();
    let manifest = current_manifest();
    let core_dir = version_install_dir(&store.cores_dir(), manifest);
    let core_exe = core_dir.join(manifest.binary_name);
    let bundled_dir = std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(|d| d.join("bundled")));
    let core_info = chengliu_core_dist::inspect_core_with_bundled(
        manifest,
        &store.cores_dir(),
        bundled_dir.as_deref(),
    );
    let bin_cap = binary_has_cap_net_admin(&core_exe);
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
        "TUN 权限    : /dev/net/tun={} · root={} · CapEff(NET_ADMIN)={} · 内核setcap={}",
        if report.tun_device_exists { "存在" } else { "缺失" },
        report.is_root,
        report.has_cap_net_admin,
        bin_cap
    );
    if report.can_start_tun(bin_cap) {
        println!("TUN 就绪    : 可直接启动 Linux TUN 模式");
    } else if report.tun_device_exists {
        if is_path_on_nosuid_mount(&core_exe) {
            println!(
                "TUN 提示    : 当前数据目录位于 nosuid 挂载点（内核会忽略 setcap），请使用默认 ~/.local/share/chengliu 目录或 `sudo chengliu-tui --mode tun`"
            );
        } else {
            println!(
                "TUN 提示    : 免 root 启动 TUN 可执行: sudo setcap cap_net_admin,cap_net_bind_service+ep \"{}\"",
                core_exe.display()
            );
        }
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

async fn run_tui_loop(
    svc: Arc<AppService>,
    data_root: std::path::PathBuf,
    env_report: LinuxEnvironmentReport,
) -> Result<(), String> {
    let mut guard = terminal::TerminalGuard::enter()
        .map_err(|e| format!("无法初始化终端（请确认在 TTY/SSH/tmux 交互终端中运行）：{e}"))?;

    let (bg_tx, mut bg_rx) = mpsc::unbounded_channel::<BgMessage>();
    let mut app = TuiApp::new(Arc::clone(&svc), data_root, env_report, bg_tx);
    app.refresh_portal_background();

    let mut event_rx = svc.subscribe_events();
    let mut term_events = EventStream::new();
    let mut tick = tokio::time::interval(Duration::from_millis(250));
    #[cfg(unix)]
    let mut sigterm =
        tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()).ok();

    while !app.should_quit {
        guard
            .terminal_mut()
            .draw(|frame| ui::render(frame, &app))
            .map_err(|e| format!("终端渲染失败：{e}"))?;

        tokio::select! {
            _ = tick.tick() => {
                app.tick();
            }
            Some(bg) = bg_rx.recv() => {
                app.apply_bg_message(bg);
            }
            ev = event_rx.recv() => {
                match ev {
                    Ok(app_event) => app.apply_event(app_event),
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                        app.snapshot = svc.get_snapshot();
                        app.clamp_selections();
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                }
            }
            maybe_term = term_events.next() => {
                match maybe_term {
                    Some(Ok(Event::Key(key))) => app.handle_key(key),
                    Some(Ok(Event::Resize(_, _))) => {}
                    Some(Err(_)) | None => break,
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
                app.begin_safe_exit();
            }
        }
    }

    drop(guard);
    Ok(())
}
