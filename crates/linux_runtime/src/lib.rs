pub mod net_probe;
pub mod process;
pub mod recovery;

pub use net_probe::LinuxEnvironmentReport;
pub use recovery::InstanceLock;

#[cfg(target_os = "linux")]
mod runtime_impl {
    use crate::net_probe::{
        capture_linux_route_diagnostics, check_tcp_loopback_port_available, is_tun_interface_up,
        pick_non_conflicting_tun_name, tun_interface_exists, tun_interface_has_ip,
        tun_network_is_healthy, tun_route_is_active, LinuxEnvironmentReport,
    };
    use crate::process::ManagedLinuxKernel;
    use crate::recovery::{
        inspect_and_recover, persist_ledger, remove_ledger, LinuxRecoveryLedger,
    };
    use async_trait::async_trait;
    use chengliu_app::{
        KernelRuntime, SelectNodeInfo, SessionStatusInfo, StartGate, StartSessionArgs,
        StartedSessionInfo, StopSessionInfo,
    };
    use chengliu_clash_api::{ClashApiClient, LiveTrafficState, SelectorSnapshot};
    use chengliu_contract::{
        AppError, ErrorCode, ErrorStage, LocalProxyRoutingMode, PlatformCapabilities, ProbeIssue,
        ProxyMode, ReadinessReport, ReadinessStep, RecoveryItem, SlowStartupTask, WindowsAppEntry,
    };
    use chengliu_core_dist::{
        current_manifest, run_kernel_check, sha256_file, verify_installed_binary,
        version_install_dir,
    };
    use chengliu_domain::{
        analyze_config_bytes_with_trusted_origin, materialize_runtime_config,
        RuntimeMaterializePlan,
    };
    use chengliu_storage::{reject_symlinks_or_reparse_points, ProfileStore};
    use chrono::Utc;
    use rand::RngCore;
    use sha2::{Digest, Sha256};
    use std::collections::{BTreeMap, HashSet};
    use std::fs;
    use std::net::TcpListener;
    use std::os::unix::fs::PermissionsExt;
    use std::path::{Path, PathBuf};
    use std::sync::Arc;
    use std::time::{Duration, Instant};
    use tokio::sync::Mutex;

    const STARTUP_READINESS_TIMEOUT: Duration = Duration::from_secs(20);
    const GRACEFUL_STOP_TIMEOUT: Duration = Duration::from_secs(5);
    const TUN_TEARDOWN_WAIT: Duration = Duration::from_secs(5);
    const LOG_DRAIN_WAIT: Duration = Duration::from_millis(300);
    const TUN_UNHEALTHY_THRESHOLD: u8 = 2;

    struct ActiveLinuxSession {
        session_id: String,
        selector_tag: String,
        selector_members: Vec<String>,
        selector: Option<SelectorSnapshot>,
        selector_checked: Instant,
        tun_checked: Instant,
        tun_network_healthy: bool,
        tun_unhealthy_streak: u8,
        route_diag_logged: bool,
        proxy_mode: ProxyMode,
        routing_mode: Option<LocalProxyRoutingMode>,
        tun_interface: Option<String>,
        test_no_tun: bool,
        session_dir: PathBuf,
        runtime_config_path: PathBuf,
        process: ManagedLinuxKernel,
        clash: ClashApiClient,
        traffic: Arc<LiveTrafficState>,
        traffic_shutdown: tokio::sync::watch::Sender<bool>,
        started_at: Instant,
    }

    pub struct LinuxKernelRuntime {
        store: ProfileStore,
        active: Arc<Mutex<Option<ActiveLinuxSession>>>,
    }

    impl LinuxKernelRuntime {
        pub fn new(store: ProfileStore) -> Self {
            Self {
                store,
                active: Arc::new(Mutex::new(None)),
            }
        }

        pub fn environment_report(&self) -> LinuxEnvironmentReport {
            LinuxEnvironmentReport::probe()
        }

        fn build_tun_permission_error(&self, report: &LinuxEnvironmentReport) -> AppError {
            if !report.tun_device_exists {
                return AppError::new(
                    ErrorCode::ElevationFailed,
                    ErrorStage::Privilege,
                    "当前 Linux 环境未找到 /dev/net/tun 设备，无法开启 TUN 模式，请改用本地代理（LocalProxy）模式",
                );
            }
            AppError::new(
                ErrorCode::ElevationFailed,
                ErrorStage::Privilege,
                "开启 Linux TUN 需要 root 权限，请使用 `sudo chengliu-tui` 启动（也可切换本地代理 LocalProxy 模式）",
            )
            .retryable(true)
        }
    }

    fn pick_ephemeral_loopback_port() -> Result<u16, AppError> {
        let listener = TcpListener::bind(("127.0.0.1", 0)).map_err(|_| {
            AppError::new(
                ErrorCode::PortConflict,
                ErrorStage::Launch,
                "无法分配本地回环控制端口",
            )
        })?;
        let port = listener
            .local_addr()
            .map_err(|_| {
                AppError::new(
                    ErrorCode::PortConflict,
                    ErrorStage::Launch,
                    "无法读取本地控制端口",
                )
            })?
            .port();
        drop(listener);
        Ok(port)
    }

    fn stale_session() -> AppError {
        AppError::new(
            ErrorCode::OperationCancelled,
            ErrorStage::ControlApi,
            "当前会话已结束或已变更",
        )
    }

    fn slow_tun_grace(
        limit: Duration,
        mode: ProxyMode,
        step: ReadinessStep,
        task: Option<SlowStartupTask>,
    ) -> Option<Duration> {
        if limit != STARTUP_READINESS_TIMEOUT || mode != ProxyMode::Tun {
            return None;
        }
        let extended = limit + Duration::from_secs(15);
        match step {
            ReadinessStep::ControlPort
                if matches!(
                    task,
                    Some(
                        SlowStartupTask::TunOpen
                            | SlowStartupTask::TunInterface
                            | SlowStartupTask::TunStack
                            | SlowStartupTask::Inbound
                    )
                ) =>
            {
                Some(extended)
            }
            ReadinessStep::AdapterDown | ReadinessStep::RouteMissing => Some(extended),
            _ => None,
        }
    }

    #[async_trait]
    impl KernelRuntime for LinuxKernelRuntime {
        async fn check_config(
            &self,
            exe_path: &Path,
            runtime_config_path: &Path,
        ) -> Result<(), AppError> {
            let exe = exe_path.to_path_buf();
            let cfg = runtime_config_path.to_path_buf();
            tokio::task::spawn_blocking(move || run_kernel_check(&exe, &cfg))
                .await
                .map_err(|_| {
                    AppError::new(
                        ErrorCode::KernelCheckFailed,
                        ErrorStage::Check,
                        "内核检查任务意外中断",
                    )
                })?
        }

        async fn start_session(
            &self,
            args: StartSessionArgs,
            ready: StartGate,
        ) -> Result<StartedSessionInfo, AppError> {
            ready()?;

            if self.active.lock().await.is_some() {
                return Err(AppError::new(
                    ErrorCode::Busy,
                    ErrorStage::Launch,
                    "已有运行中的连接会话，请先断开再启动",
                ));
            }

            let manifest = current_manifest();
            let core_dir = version_install_dir(&self.store.cores_dir(), manifest);
            let verified_bin = {
                let cd = core_dir.clone();
                tokio::task::spawn_blocking(move || verify_installed_binary(manifest, &cd))
                    .await
                    .map_err(|_| {
                        AppError::new(
                            ErrorCode::CoreIntegrityFailed,
                            ErrorStage::Core,
                            "核验代理核心失败",
                        )
                    })??
            };
            let exe_path = core_dir.join(manifest.binary_name);

            let env_report = tokio::task::spawn_blocking(LinuxEnvironmentReport::probe)
                .await
                .map_err(|_| {
                    AppError::new(
                        ErrorCode::Internal,
                        ErrorStage::Launch,
                        "无法探测 Linux 网络与权限环境",
                    )
                })?;

            if args.proxy_mode == ProxyMode::LocalProxy
                && !check_tcp_loopback_port_available(args.local_proxy_port)
            {
                let hint = if env_report.is_wsl {
                    format!(
                        "本地代理端口 127.0.0.1:{} 已被占用（若 WSL2 处于 Mirrored 模式，可能与 Windows 端澄流冲突），请在设置中更换端口",
                        args.local_proxy_port
                    )
                } else {
                    format!(
                        "本地代理端口 127.0.0.1:{} 已被其他程序占用，请在设置中更换端口",
                        args.local_proxy_port
                    )
                };
                return Err(AppError::new(
                    ErrorCode::PortConflict,
                    ErrorStage::Launch,
                    hint,
                ));
            }

            let tun_iface = if args.proxy_mode == ProxyMode::Tun && !args.test_no_tun {
                if !env_report.can_start_tun() {
                    return Err(self.build_tun_permission_error(&env_report));
                }
                Some(pick_non_conflicting_tun_name(
                    None,
                    &env_report.existing_interfaces,
                ))
            } else {
                None
            };

            // Read and independently re-verify raw config bytes.
            reject_symlinks_or_reparse_points(&args.raw_config_path)?;
            let raw_bytes = fs::read(&args.raw_config_path).map_err(|_| {
                AppError::new(
                    ErrorCode::Storage,
                    ErrorStage::Launch,
                    "无法读取交接配置文件",
                )
            })?;
            let actual_sha = hex::encode(Sha256::digest(&raw_bytes));
            if actual_sha != args.raw_config_sha256 {
                return Err(AppError::new(
                    ErrorCode::CoreIntegrityFailed,
                    ErrorStage::Launch,
                    "配置文件摘要复核失败，已拒绝启动",
                ));
            }
            let analyzed = analyze_config_bytes_with_trusted_origin(
                &raw_bytes,
                false,
                args.trusted_rule_origin.as_deref(),
            )?;

            // Choose non-colliding TUN name honoring profile preference when safe.
            let tun_iface = if args.proxy_mode == ProxyMode::Tun && !args.test_no_tun {
                Some(pick_non_conflicting_tun_name(
                    analyzed.tun_interface_name.as_deref(),
                    &env_report.existing_interfaces,
                ))
            } else {
                tun_iface
            };

            // Prepare isolated session directory (0700).
            let safe_sid: String = args
                .session_id
                .chars()
                .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_'))
                .take(48)
                .collect();
            let session_dir = self.store.root().join("sessions").join(&safe_sid);
            let rules_dir = session_dir.join("rules");
            let caches_dir = self.store.root().join("caches").join(&args.profile_id);
            fs::create_dir_all(&rules_dir)
                .and_then(|_| fs::create_dir_all(&caches_dir))
                .map_err(|_| {
                    AppError::new(
                        ErrorCode::Storage,
                        ErrorStage::Launch,
                        "无法创建隔离的会话目录",
                    )
                })?;
            let _ = fs::set_permissions(&session_dir, fs::Permissions::from_mode(0o700));
            let _ = fs::set_permissions(&caches_dir, fs::Permissions::from_mode(0o700));

            let mut rule_local_paths = BTreeMap::new();
            for (idx, rule) in args.staged_rules.iter().enumerate() {
                let src = PathBuf::from(&rule.staged_path);
                reject_symlinks_or_reparse_points(&src)?;
                let (sha, size) = sha256_file(&src)?;
                if sha != rule.expected_sha256 || size != rule.expected_size {
                    let _ = fs::remove_dir_all(&session_dir);
                    return Err(AppError::new(
                        ErrorCode::RuleSetPartialFailure,
                        ErrorStage::RuleStage,
                        format!("分流规则 `{}` 本地缓存摘要不匹配，请重新刷新配置", rule.tag),
                    ));
                }
                let ext = if rule.format == "source" { "json" } else { "srs" };
                let dst = rules_dir.join(format!("rule-{idx}.{ext}"));
                fs::copy(&src, &dst).map_err(|_| {
                    let _ = fs::remove_dir_all(&session_dir);
                    AppError::new(
                        ErrorCode::Storage,
                        ErrorStage::RuleStage,
                        "无法复制规则文件至会话目录",
                    )
                })?;
                let _ = fs::set_permissions(&dst, fs::Permissions::from_mode(0o400));
                rule_local_paths.insert(rule.tag.clone(), dst.to_string_lossy().into_owned());
            }

            let api_port = pick_ephemeral_loopback_port()?;
            let mut secret_bytes = [0u8; 32];
            rand::rng().fill_bytes(&mut secret_bytes);
            let clash_secret = hex::encode(secret_bytes);

            let cache_db_path = caches_dir
                .join(format!("r{}-cache.db", args.revision))
                .to_string_lossy()
                .into_owned();

            let plan = RuntimeMaterializePlan {
                rule_local_paths,
                cache_db_path,
                clash_api_port: api_port,
                clash_api_secret: clash_secret.clone(),
                preferred_node: args.preferred_node.clone(),
                tun_interface_override: tun_iface.clone(),
                proxy_mode: args.proxy_mode,
                routing_mode: args.routing_mode,
                ip_routing: args.ip_routing.clone(),
                app_routing: args.app_routing.clone(),
                local_proxy_port: args.local_proxy_port,
                enable_tun_ipv6: env_report.has_ipv6_default_route,
                tun_route_excludes: env_report.host_route_excludes.clone(),
                test_no_tun: args.test_no_tun,
            };

            let materialized = match materialize_runtime_config(&analyzed, &plan) {
                Ok(m) => m,
                Err(e) => {
                    let _ = fs::remove_dir_all(&session_dir);
                    return Err(e);
                }
            };

            let runtime_config_path = session_dir.join("runtime.json");
            if fs::write(&runtime_config_path, materialized.json_text.as_bytes()).is_err() {
                let _ = fs::remove_dir_all(&session_dir);
                return Err(AppError::new(
                    ErrorCode::Storage,
                    ErrorStage::Launch,
                    "无法写入运行配置副本",
                ));
            }
            let _ = fs::set_permissions(&runtime_config_path, fs::Permissions::from_mode(0o600));

            if let Err(e) = self.check_config(&exe_path, &runtime_config_path).await {
                let _ = fs::remove_dir_all(&session_dir);
                return Err(e);
            }

            ready()?;

            let sensitive_terms: Vec<String> = analyzed
                .nodes
                .iter()
                .map(|n| n.tag.clone())
                .chain(std::iter::once(materialized.selector_tag.clone()))
                .collect();

            let process = match ManagedLinuxKernel::spawn(
                &exe_path,
                &runtime_config_path,
                &core_dir,
                &session_dir,
                &sensitive_terms,
            ) {
                Ok(p) => p,
                Err(e) => {
                    let _ = fs::remove_dir_all(&session_dir);
                    return Err(e);
                }
            };

            let ledger = LinuxRecoveryLedger {
                session_id: args.session_id.clone(),
                profile_id: args.profile_id.clone(),
                revision: args.revision,
                kernel_pid: process.pid(),
                proxy_mode: args.proxy_mode,
                tun_interface: tun_iface.clone(),
                session_dir: session_dir.to_string_lossy().into_owned(),
                started_at_ms: Utc::now().timestamp_millis(),
            };
            let _ = persist_ledger(self.store.root(), &ledger);

            let clash = ClashApiClient::new(api_port, clash_secret)?;
            let started_at = Instant::now();
            let mut limit = STARTUP_READINESS_TIMEOUT;
            let mut attempts = 0u32;
            let mut port_ready_ms: Option<u64> = None;
            let mut api_ready_ms: Option<u64> = None;
            let mut last_step = ReadinessStep::ControlPort;
            let mut ready_selector: Option<SelectorSnapshot> = None;
            let mut active_routing = (args.proxy_mode == ProxyMode::LocalProxy).then_some(args.routing_mode);

            loop {
                attempts = attempts.saturating_add(1);
                if !process.is_alive() {
                    process.wait_logs_drained(LOG_DRAIN_WAIT);
                    let exit_code = process.exit_code();
                    let kinds = process.startup_error_kinds();
                    let recent_lines = process.drain_log_lines();
                    let dropped = process.drain_dropped_log_lines();
                    let _ = fs::remove_file(&runtime_config_path);
                    let _ = fs::remove_dir_all(&session_dir);
                    let _ = remove_ledger(self.store.root());
                    let report = ReadinessReport {
                        step: last_step,
                        slow_task: process.slow_startup_task(),
                        elapsed_ms: started_at.elapsed().as_millis() as u64,
                        attempts,
                        port_ready_ms,
                        api_ready_ms,
                        exited: true,
                        exit_code,
                        warnings: 0,
                        errors: 1,
                        error_kinds: kinds,
                        recent_log_lines: recent_lines,
                        dropped_log_lines: dropped,
                    };
                    return Err(AppError::new(
                        ErrorCode::KernelExited,
                        ErrorStage::Readiness,
                        "代理核心在启动阶段异常退出，请查看日志诊断",
                    )
                    .with_readiness(report));
                }

                // 1. Clash API version check
                match clash.get_version().await {
                    Ok(_) => {
                        let ms = started_at.elapsed().as_millis() as u64;
                        if port_ready_ms.is_none() {
                            port_ready_ms = Some(ms);
                        }
                        if api_ready_ms.is_none() {
                            api_ready_ms = Some(ms);
                        }
                        // 2. Selector group check
                        match clash.probe_selector(&materialized.selector_tag).await {
                            Ok(sel) => {
                                // 3. Mode-specific verification
                                let mode_ok = match args.proxy_mode {
                                    ProxyMode::LocalProxy => {
                                        if check_tcp_loopback_port_available(args.local_proxy_port) {
                                            last_step = ReadinessStep::MixedPort;
                                            false
                                        } else {
                                            match clash.get_mode().await {
                                                Ok(Some(m)) => {
                                                    active_routing = Some(m);
                                                    true
                                                }
                                                _ => {
                                                    last_step = ReadinessStep::ReadMode;
                                                    false
                                                }
                                            }
                                        }
                                    }
                                    ProxyMode::Tun if args.test_no_tun => true,
                                    ProxyMode::Tun => {
                                        let iface = tun_iface.as_deref().unwrap_or("chengliu-tun");
                                        if !tun_interface_exists(iface) {
                                            last_step = ReadinessStep::AdapterMissing;
                                            false
                                        } else if !is_tun_interface_up(iface)
                                            || !tun_interface_has_ip(iface)
                                        {
                                            last_step = ReadinessStep::AdapterDown;
                                            false
                                        } else if !tun_route_is_active(iface) {
                                            last_step = ReadinessStep::RouteMissing;
                                            false
                                        } else {
                                            true
                                        }
                                    }
                                };
                                if mode_ok {
                                    ready_selector = Some(sel);
                                    break;
                                }
                            }
                            Err(issue) => {
                                last_step = ReadinessStep::Selector(issue);
                            }
                        }
                    }
                    Err(ProbeIssue::Connect) => {
                        last_step = ReadinessStep::ControlPort;
                    }
                    Err(issue) => {
                        last_step = ReadinessStep::Version(issue);
                    }
                }

                if started_at.elapsed() >= limit {
                    if let Some(ext) = slow_tun_grace(
                        limit,
                        args.proxy_mode,
                        last_step,
                        process.slow_startup_task(),
                    ) {
                        limit = ext;
                    } else {
                        break;
                    }
                }
                tokio::time::sleep(Duration::from_millis(200)).await;
            }

            let Some(selector) = ready_selector else {
                let _ = process.stop(GRACEFUL_STOP_TIMEOUT);
                process.wait_logs_drained(LOG_DRAIN_WAIT);
                let report = ReadinessReport {
                    step: last_step,
                    slow_task: process.slow_startup_task(),
                    elapsed_ms: started_at.elapsed().as_millis() as u64,
                    attempts,
                    port_ready_ms,
                    api_ready_ms,
                    exited: !process.is_alive(),
                    exit_code: process.exit_code(),
                    warnings: 0,
                    errors: 1,
                    error_kinds: process.startup_error_kinds(),
                    recent_log_lines: process.drain_log_lines(),
                    dropped_log_lines: process.drain_dropped_log_lines(),
                };
                let _ = fs::remove_file(&runtime_config_path);
                let _ = fs::remove_dir_all(&session_dir);
                let residuals = inspect_and_recover(self.store.root()).unwrap_or_default();
                return Err(AppError::new(
                    ErrorCode::ReadinessTimeout,
                    ErrorStage::Readiness,
                    "代理核心启动就绪检查超时，已自动停止并回收资源",
                )
                .with_readiness(report)
                .with_residuals(residuals)
                .retryable(true));
            };

            let traffic = Arc::new(LiveTrafficState::default());
            let (traffic_shutdown, traffic_rx) = tokio::sync::watch::channel(false);
            let _watcher = clash.spawn_traffic_watcher(Arc::clone(&traffic), traffic_rx);

            let started_info = StartedSessionInfo {
                session_id: args.session_id.clone(),
                kernel_pid: process.pid(),
                active_group: selector.group_tag.clone(),
                active_node: selector.active_node.clone(),
                members: selector.members.clone(),
                adapter_name: tun_iface.clone(),
                proxy_mode: args.proxy_mode,
                routing_mode: active_routing,
                local_proxy_port: (args.proxy_mode == ProxyMode::LocalProxy)
                    .then_some(args.local_proxy_port),
                system_proxy_active: false,
                stripped_fields: materialized.stripped_fields,
            };

            let _ = verified_bin;
            let now_inst = Instant::now();
            *self.active.lock().await = Some(ActiveLinuxSession {
                session_id: args.session_id,
                selector_tag: selector.group_tag.clone(),
                selector_members: selector.members.clone(),
                selector: Some(selector),
                selector_checked: now_inst,
                tun_checked: now_inst,
                tun_network_healthy: true,
                tun_unhealthy_streak: 0,
                route_diag_logged: false,
                proxy_mode: args.proxy_mode,
                routing_mode: active_routing,
                tun_interface: tun_iface,
                test_no_tun: args.test_no_tun,
                session_dir,
                runtime_config_path,
                process,
                clash,
                traffic,
                traffic_shutdown,
                started_at,
            });

            Ok(started_info)
        }

        async fn select_node(
            &self,
            session_id: &str,
            group_tag: &str,
            member_tag: &str,
        ) -> Result<SelectNodeInfo, AppError> {
            let (clash, known) = {
                let guard = self.active.lock().await;
                let sess = guard
                    .as_ref()
                    .filter(|s| s.session_id == session_id)
                    .ok_or_else(stale_session)?;
                (sess.clash.clone(), sess.selector_members.clone())
            };
            let snap = clash
                .select_member(group_tag, member_tag, Some(&known))
                .await?;
            let mut guard = self.active.lock().await;
            if let Some(sess) = guard.as_mut().filter(|s| s.session_id == session_id) {
                sess.selector_members = snap.members.clone();
                sess.selector = Some(snap.clone());
                sess.selector_checked = Instant::now();
            }
            Ok(SelectNodeInfo {
                group_tag: snap.group_tag,
                active_node: snap.active_node,
                members: snap.members,
            })
        }

        async fn set_routing_mode(
            &self,
            session_id: &str,
            mode: LocalProxyRoutingMode,
        ) -> Result<LocalProxyRoutingMode, AppError> {
            let clash = {
                let guard = self.active.lock().await;
                let sess = guard
                    .as_ref()
                    .filter(|s| s.session_id == session_id)
                    .ok_or_else(stale_session)?;
                if sess.proxy_mode != ProxyMode::LocalProxy {
                    return Err(AppError::new(
                        ErrorCode::ValidationFailed,
                        ErrorStage::ControlApi,
                        "仅本地代理模式支持热切换规则、全局与直连模式",
                    ));
                }
                sess.clash.clone()
            };
            let applied = clash.set_mode(mode).await?;
            let mut guard = self.active.lock().await;
            if let Some(sess) = guard.as_mut().filter(|s| s.session_id == session_id) {
                sess.routing_mode = Some(applied);
            }
            Ok(applied)
        }

        async fn set_system_proxy(
            &self,
            session_id: &str,
            enabled: bool,
        ) -> Result<bool, AppError> {
            let guard = self.active.lock().await;
            let _sess = guard
                .as_ref()
                .filter(|s| s.session_id == session_id)
                .ok_or_else(stale_session)?;
            if enabled {
                return Err(AppError::new(
                    ErrorCode::ValidationFailed,
                    ErrorStage::ControlApi,
                    "无头 Linux / WSL 终端环境无图形系统代理开关，请在 shell 中设置 http_proxy / all_proxy 环境变量或使用 TUN 模式",
                ));
            }
            Ok(false)
        }

        async fn probe_nodes(
            &self,
            sid: &str,
            members: Vec<String>,
        ) -> Result<Vec<Option<u32>>, AppError> {
            let clash = {
                let guard = self.active.lock().await;
                let sess = guard
                    .as_ref()
                    .filter(|s| s.session_id == sid)
                    .ok_or_else(stale_session)?;
                sess.clash.clone()
            };
            let mut tasks = Vec::with_capacity(members.len());
            for member in members {
                let c = clash.clone();
                tasks.push(async move { c.probe_delay(&member).await });
            }
            Ok(futures_util::future::join_all(tasks).await)
        }

        async fn query_status(&self, session_id: &str) -> Result<SessionStatusInfo, AppError> {
            self.collect_status(session_id, false).await
        }

        async fn poll_status(&self, session_id: &str) -> Result<SessionStatusInfo, AppError> {
            self.collect_status(session_id, true).await
        }

        async fn stop_session(
            &self,
            session_id: &str,
            _reason: &str,
        ) -> Result<StopSessionInfo, AppError> {
            let taken = {
                let mut guard = self.active.lock().await;
                if guard
                    .as_ref()
                    .is_some_and(|s| s.session_id != session_id)
                {
                    return Err(stale_session());
                }
                guard.take()
            };

            let Some(sess) = taken else {
                let residuals = inspect_and_recover(self.store.root()).unwrap_or_default();
                return Ok(StopSessionInfo {
                    graceful: true,
                    network_clean: residuals.is_empty(),
                    residual_items: residuals,
                });
            };

            let _ = sess.traffic_shutdown.send(true);
            let root = self.store.root().to_path_buf();
            tokio::task::spawn_blocking(move || {
                let graceful = sess.process.stop(GRACEFUL_STOP_TIMEOUT);
                let mut residuals = Vec::new();
                if sess.process.is_alive() {
                    residuals.push(RecoveryItem {
                        category: "process".into(),
                        identifier: format!("pid:{}", sess.process.pid()),
                        description: "内核进程在停止超时后仍未完全退出".into(),
                        owned_by_session: true,
                        modified_externally: false,
                    });
                }
                let _ = fs::remove_file(&sess.runtime_config_path);
                let _ = fs::remove_dir_all(&sess.session_dir);
                if sess.session_dir.exists() {
                    residuals.push(RecoveryItem {
                        category: "storage".into(),
                        identifier: "session_dir".into(),
                        description: "未能删除临时会话目录".into(),
                        owned_by_session: true,
                        modified_externally: false,
                    });
                }
                if sess.proxy_mode == ProxyMode::Tun && !sess.test_no_tun {
                    if let Some(ref iface) = sess.tun_interface {
                        let deadline = Instant::now() + TUN_TEARDOWN_WAIT;
                        while tun_interface_exists(iface) && Instant::now() < deadline {
                            std::thread::sleep(Duration::from_millis(120));
                        }
                        if tun_interface_exists(iface) {
                            residuals.push(RecoveryItem {
                                category: "tun_interface".into(),
                                identifier: iface.clone(),
                                description: format!(
                                    "断开后 TUN 网卡 `{iface}` 仍存在，请核查网络接口状态"
                                ),
                                owned_by_session: true,
                                modified_externally: false,
                            });
                        }
                    }
                }
                if residuals.is_empty() && remove_ledger(&root).is_err() {
                    residuals.push(RecoveryItem {
                        category: "ledger".into(),
                        identifier: "recovery.json".into(),
                        description: "未能移除恢复账本文件".into(),
                        owned_by_session: true,
                        modified_externally: false,
                    });
                }
                Ok(StopSessionInfo {
                    graceful,
                    network_clean: residuals.is_empty(),
                    residual_items: residuals,
                })
            })
            .await
            .map_err(|_| {
                AppError::new(
                    ErrorCode::Internal,
                    ErrorStage::Disconnect,
                    "断开连接任务异常中断",
                )
            })?
        }

        async fn check_recovery(&self) -> Result<(bool, i64, Vec<RecoveryItem>), AppError> {
            let now = Utc::now().timestamp_millis();
            if self.active.lock().await.is_some() {
                return Ok((false, now, Vec::new()));
            }
            let root = self.store.root().to_path_buf();
            let items = tokio::task::spawn_blocking(move || inspect_and_recover(&root))
                .await
                .map_err(|_| {
                    AppError::new(
                        ErrorCode::Internal,
                        ErrorStage::Recovery,
                        "恢复检查任务异常中断",
                    )
                })??;
            Ok((!items.is_empty(), now, items))
        }

        fn platform_capabilities(&self) -> PlatformCapabilities {
            let report = LinuxEnvironmentReport::probe();
            PlatformCapabilities::linux_tui(report.can_start_tun())
        }

        async fn list_local_apps(&self) -> Result<Vec<WindowsAppEntry>, AppError> {
            tokio::task::spawn_blocking(discover_linux_running_processes)
                .await
                .map_err(|_| {
                    AppError::new(
                        ErrorCode::Internal,
                        ErrorStage::Internal,
                        "扫描 Linux 运行中进程失败",
                    )
                })
        }
    }

    impl LinuxKernelRuntime {
        async fn collect_status(
            &self,
            session_id: &str,
            poll: bool,
        ) -> Result<SessionStatusInfo, AppError> {
            let (
                alive,
                exit_code,
                elapsed_secs,
                clash,
                selector_tag,
                refresh_selector,
                cached_selector,
                proxy_mode,
                cached_routing,
                tun_iface,
                refresh_tun,
                cached_tun_healthy,
                cached_tun_unhealthy_streak,
                cached_route_diag_logged,
                traffic,
                recent_logs,
                mut recent_log_lines,
                dropped_log_lines,
                recent_error_kinds,
            ) = {
                let guard = self.active.lock().await;
                let sess = guard
                    .as_ref()
                    .filter(|s| s.session_id == session_id)
                    .ok_or_else(stale_session)?;
                let alive = sess.process.is_alive();
                let exit_code = sess.process.exit_code();
                let recent_logs = sess.process.drain_logs();
                let recent_log_lines = sess.process.drain_log_lines();
                let dropped_log_lines = sess.process.drain_dropped_log_lines();
                let recent_error_kinds = sess.process.drain_error_kinds();
                let refresh_selector =
                    !poll || sess.selector_checked.elapsed() >= Duration::from_secs(3);
                let refresh_tun = sess.proxy_mode == ProxyMode::Tun
                    && !sess.test_no_tun
                    && (!poll || sess.tun_checked.elapsed() >= Duration::from_secs(5));
                (
                    alive,
                    exit_code,
                    sess.started_at.elapsed().as_secs(),
                    sess.clash.clone(),
                    sess.selector_tag.clone(),
                    refresh_selector,
                    sess.selector.clone(),
                    sess.proxy_mode,
                    sess.routing_mode,
                    sess.tun_interface.clone(),
                    refresh_tun,
                    sess.tun_network_healthy,
                    sess.tun_unhealthy_streak,
                    sess.route_diag_logged,
                    Arc::clone(&sess.traffic),
                    recent_logs,
                    recent_log_lines,
                    dropped_log_lines,
                    recent_error_kinds,
                )
            };

            if !alive {
                return Ok(SessionStatusInfo {
                    alive: false,
                    control_api_healthy: false,
                    network_healthy: false,
                    active_group: cached_selector.as_ref().map(|s| s.group_tag.clone()),
                    active_node: cached_selector.as_ref().map(|s| s.active_node.clone()),
                    members: cached_selector
                        .as_ref()
                        .map(|s| s.members.clone())
                        .unwrap_or_default(),
                    routing_mode: cached_routing,
                    system_proxy_active: false,
                    traffic_observed_at_ms: None,
                    earlier_traffic: Vec::new(),
                    download_bps: None,
                    upload_bps: None,
                    elapsed_secs,
                    recent_logs,
                    recent_log_lines,
                    dropped_log_lines,
                    recent_error_kinds,
                    exit_code,
                });
            }

            let (control_api_healthy, selector, routing_mode) = if refresh_selector {
                match clash.get_selector(&selector_tag).await {
                    Ok(sel) => {
                        let mode = if proxy_mode == ProxyMode::LocalProxy {
                            clash.get_mode().await.ok().flatten().or(cached_routing)
                        } else {
                            None
                        };
                        (true, Some(sel), mode)
                    }
                    Err(_) => (false, cached_selector, cached_routing),
                }
            } else {
                (true, cached_selector, cached_routing)
            };

            let (network_healthy, next_unhealthy_streak, next_route_diag_logged) = if refresh_tun {
                if let Some(ref iface) = tun_iface {
                    let iface_name = iface.clone();
                    let probe_ok = tokio::task::spawn_blocking(move || {
                        tun_network_is_healthy(&iface_name)
                    })
                    .await
                    .unwrap_or(false);
                    if probe_ok {
                        (true, 0u8, false)
                    } else {
                        let streak = cached_tun_unhealthy_streak.saturating_add(1);
                        let effective_healthy =
                            poll && cached_tun_healthy && streak < TUN_UNHEALTHY_THRESHOLD;
                        let mut diag_logged = cached_route_diag_logged;
                        if !effective_healthy && !diag_logged {
                            let diag_iface = iface.clone();
                            let diag_lines = tokio::task::spawn_blocking(move || {
                                capture_linux_route_diagnostics(&diag_iface)
                            })
                            .await
                            .unwrap_or_default();
                            recent_log_lines.extend(diag_lines);
                            diag_logged = true;
                        }
                        (effective_healthy, streak, diag_logged)
                    }
                } else {
                    (true, 0u8, false)
                }
            } else {
                (
                    cached_tun_healthy,
                    cached_tun_unhealthy_streak,
                    cached_route_diag_logged,
                )
            };

            {
                let mut guard = self.active.lock().await;
                if let Some(sess) = guard.as_mut().filter(|s| s.session_id == session_id) {
                    if refresh_selector {
                        sess.selector_checked = Instant::now();
                        if let Some(ref sel) = selector {
                            sess.selector = Some(sel.clone());
                            sess.selector_members = sel.members.clone();
                        }
                        if routing_mode.is_some() {
                            sess.routing_mode = routing_mode;
                        }
                    }
                    if refresh_tun {
                        sess.tun_checked = Instant::now();
                        sess.tun_network_healthy = network_healthy;
                        sess.tun_unhealthy_streak = next_unhealthy_streak;
                        sess.route_diag_logged = next_route_diag_logged;
                    }
                }
            }

            let (latest, earlier_traffic) = traffic.report(poll);
            Ok(SessionStatusInfo {
                alive: true,
                control_api_healthy,
                network_healthy,
                active_group: selector.as_ref().map(|s| s.group_tag.clone()),
                active_node: selector.as_ref().map(|s| s.active_node.clone()),
                members: selector
                    .as_ref()
                    .map(|s| s.members.clone())
                    .unwrap_or_default(),
                routing_mode,
                system_proxy_active: false,
                traffic_observed_at_ms: latest.as_ref().map(|p| p.timestamp_ms),
                earlier_traffic,
                download_bps: latest.as_ref().map(|p| p.download_bps),
                upload_bps: latest.as_ref().map(|p| p.upload_bps),
                elapsed_secs,
                recent_logs,
                recent_log_lines,
                dropped_log_lines,
                recent_error_kinds,
                exit_code: None,
            })
        }
    }

    fn discover_linux_running_processes() -> Vec<WindowsAppEntry> {
        const PROTECTED: &[&str] = &["sing-box", "chengliu-tui", "chengliu-linux-helper"];
        let mut seen = HashSet::new();
        let mut out = Vec::new();
        let Ok(entries) = fs::read_dir("/proc") else {
            return out;
        };
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(pid_str) = name.to_str() else {
                continue;
            };
            if !pid_str.bytes().all(|b| b.is_ascii_digit()) {
                continue;
            }
            let proc_dir = entry.path();
            let Ok(comm) = fs::read_to_string(proc_dir.join("comm")) else {
                continue;
            };
            let proc_name = comm.trim().to_string();
            if proc_name.is_empty()
                || PROTECTED
                    .iter()
                    .any(|p| p.eq_ignore_ascii_case(&proc_name))
            {
                continue;
            }
            // Skip kernel threads (no readable exe symlink or empty cmdline).
            let exe_path = fs::read_link(proc_dir.join("exe"))
                .ok()
                .map(|p| p.to_string_lossy().into_owned())
                .filter(|s| !s.is_empty());
            if exe_path.is_none() {
                continue;
            }
            if !seen.insert(proc_name.clone()) {
                continue;
            }
            out.push(WindowsAppEntry {
                display_name: proc_name.clone(),
                process_name: proc_name,
                process_path: exe_path,
                running: true,
                is_system: false,
            });
        }
        out.sort_by(|a, b| a.process_name.cmp(&b.process_name));
        out
    }
}

#[cfg(target_os = "linux")]
pub use runtime_impl::LinuxKernelRuntime;
