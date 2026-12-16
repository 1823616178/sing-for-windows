use super::*;
use chengliu_contract::{ReadinessReport, ReadinessStep};

impl HelperController {
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn start_session(
        &mut self,
        session_id: String,
        profile_id: String,
        revision: u64,
        core_version: String,
        raw_config_path: String,
        raw_config_sha256: String,
        staged_rules: Vec<StagedRuleFile>,
        preferred_node: Option<String>,
        proxy_mode: ProxyMode,
        routing_mode: LocalProxyRoutingMode,
        local_proxy_port: u16,
        auto_set_system_proxy: bool,
        bypass_local_addresses: bool,
        trusted_rule_origin: Option<String>,
        test_no_tun: bool,
    ) -> Result<HelperResponse, AppError> {
        if self.active.is_some() {
            return Err(AppError::new(
                ErrorCode::Busy,
                ErrorStage::Launch,
                "助手已有活动会话，拒绝并发启动",
            ));
        }

        if proxy_mode == ProxyMode::LocalProxy {
            if local_proxy_port < MIN_LOCAL_PROXY_PORT {
                return Err(AppError::new(
                    ErrorCode::ValidationFailed,
                    ErrorStage::Validate,
                    format!("本地代理端口必须在 {MIN_LOCAL_PROXY_PORT}–65535 之间"),
                ));
            }
            // Fail fast before creating session files or touching system proxy if port is busy.
            if TcpListener::bind(("127.0.0.1", local_proxy_port)).is_err() {
                return Err(AppError::new(
                    ErrorCode::PortConflict,
                    ErrorStage::Launch,
                    format!(
                        "本地代理端口 {local_proxy_port} 已被其他程序占用，请在设置中更换端口后重试"
                    ),
                )
                .retryable(true));
            }
        }

        // Refuse to start if an unresolved recovery ledger exists.
        let lease = self.acquire_lease()?;
        let rec = self.check_recovery_ledger();
        if let HelperResponse::RecoveryReport { pending: true, .. } = rec {
            return Err(AppError::new(
                ErrorCode::RecoveryPending,
                ErrorStage::Recovery,
                "存在未清理的上次会话恢复记录，请先检查并清理",
            ));
        }

        // 1. Verify trusted core binary inside protected directory.
        let arch = if cfg!(target_arch = "aarch64") {
            "arm64"
        } else {
            "amd64"
        };
        let manifest = manifest_for(&core_version, arch)?;
        let core_dir = version_install_dir(&self.cores_dir(), manifest);
        reject_reparse_points(&core_dir)?;
        let _verified = verify_installed_binary(manifest, &core_dir)?;
        let exe_path = core_dir.join("sing-box.exe");

        // 2. Copy raw config from unprivileged staging into protected session dir & re-verify SHA-256.
        let raw_src = PathBuf::from(&raw_config_path);
        reject_reparse_points(&raw_src)?;
        let raw_bytes = fs::read(&raw_src).map_err(|_| {
            AppError::new(
                ErrorCode::ValidationFailed,
                ErrorStage::Privilege,
                "无法读取待启动配置原文",
            )
        })?;
        let actual_raw_sha = hex::encode(Sha256::digest(&raw_bytes));
        if actual_raw_sha != raw_config_sha256 {
            return Err(AppError::new(
                ErrorCode::CoreIntegrityFailed,
                ErrorStage::Privilege,
                "配置原文摘要不匹配（可能被篡改或替换），已拒绝启动",
            ));
        }

        // 3. Independent strict parse + reference + whitelist validation inside helper!
        let analyzed = analyze_config_bytes_with_trusted_origin(
            &raw_bytes,
            test_no_tun,
            trusted_rule_origin.as_deref(),
        )?;
        if !analyzed.can_activate() {
            let first = &analyzed.blocking_issues[0];
            return Err(AppError::new(
                ErrorCode::WhitelistBlocked,
                ErrorStage::Whitelist,
                first.message.clone(),
            )
            .with_field(first.field_path.clone()));
        }

        // 4. Create isolated protected session directory & copy/re-hash all rule-set snapshots.
        let safe_sid = sanitize_path_component(&session_id)?;
        let session_dir = self.sessions_dir().join(&safe_sid);
        let rules_dir = session_dir.join("rules");
        let temp_dir = session_dir.join("tmp");
        let cache_dir = self.caches_dir().join(format!(
            "{}-r{}",
            sanitize_path_component(&profile_id)?,
            revision
        ));
        fs::create_dir_all(&rules_dir).map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Privilege,
                "无法创建受保护会话规则目录",
            )
        })?;
        fs::create_dir_all(&temp_dir).map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Privilege,
                "无法创建受保护会话临时目录",
            )
        })?;
        fs::create_dir_all(&cache_dir).map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Privilege,
                "无法创建隔离缓存目录",
            )
        })?;

        let mut rule_local_paths = BTreeMap::new();
        for rf in &staged_rules {
            let src = PathBuf::from(&rf.staged_path);
            reject_reparse_points(&src)?;
            let safe_tag = sanitize_path_component(&rf.tag)?;
            let ext = if rf.format == "source" { "json" } else { "srs" };
            let dest = rules_dir.join(format!("{safe_tag}.{ext}"));
            fs::copy(&src, &dest).map_err(|_| {
                let _ = fs::remove_dir_all(&session_dir);
                AppError::new(
                    ErrorCode::RuleSetPartialFailure,
                    ErrorStage::Privilege,
                    format!("无法复制规则集 `{}` 至受保护目录", rf.tag),
                )
            })?;
            let (actual_sha, actual_size) = sha256_file(&dest)?;
            if actual_sha != rf.expected_sha256 || actual_size != rf.expected_size {
                let _ = fs::remove_dir_all(&session_dir);
                return Err(AppError::new(
                    ErrorCode::CoreIntegrityFailed,
                    ErrorStage::Privilege,
                    format!("规则集 `{}` 摘要与已确认快照不一致，已拒绝启动", rf.tag),
                ));
            }
            // Mark copied rule snapshot read-only.
            if let Ok(meta) = fs::metadata(&dest) {
                let mut perms = meta.permissions();
                perms.set_readonly(true);
                let _ = fs::set_permissions(&dest, perms);
            }
            rule_local_paths.insert(rf.tag.clone(), dest.to_string_lossy().into_owned());
        }

        let effective_adapter_name = if proxy_mode == ProxyMode::Tun && !test_no_tun {
            analyzed
                .tun_interface_name
                .clone()
                .or_else(|| Some("ChengliuTun".to_string()))
        } else {
            None
        };

        // 5. Generate ephemeral Clash API port, 32-byte random secret, and materialized config.
        let mut last_err = None;
        for _attempt in 0..3 {
            let port = allocate_loopback_port_excluding(
                (proxy_mode == ProxyMode::LocalProxy).then_some(local_proxy_port),
            )?;
            let secret = generate_random_secret_hex();
            let cache_db_path = cache_dir.join("cache.db").to_string_lossy().into_owned();

            let materialized = materialize_runtime_config(
                &analyzed,
                &RuntimeMaterializePlan {
                    rule_local_paths: rule_local_paths.clone(),
                    cache_db_path,
                    clash_api_port: port,
                    clash_api_secret: secret.clone(),
                    preferred_node: preferred_node.clone(),
                    tun_interface_override: effective_adapter_name.clone(),
                    proxy_mode,
                    routing_mode,
                    local_proxy_port,
                    test_no_tun,
                },
            )?;

            let runtime_config_path = session_dir.join("runtime.json");
            fs::write(&runtime_config_path, materialized.json_text.as_bytes()).map_err(|_| {
                AppError::new(
                    ErrorCode::Storage,
                    ErrorStage::Launch,
                    "无法写入受保护运行配置",
                )
            })?;

            // 6. Pre-flight check using the exact same verified binary.
            if let Err(e) = run_kernel_check(&exe_path, &runtime_config_path) {
                remove_dir_forcing_writable(&session_dir);
                return Err(e);
            }

            // 7. Capture network baseline (for TUN) and persist recovery ledger before starting kernel.
            let baseline = if proxy_mode == ProxyMode::Tun && !test_no_tun {
                capture_network_baseline()?
            } else {
                NetworkBaseline::default()
            };
            let mut ledger = RecoveryLedger {
                session_id: session_id.clone(),
                profile_id: profile_id.clone(),
                revision,
                kernel_pid: 0,
                proxy_mode,
                adapter_name: effective_adapter_name.clone(),
                adapter_luid: None,
                system_proxy: None,
                session_dir: session_dir.to_string_lossy().into_owned(),
                started_at_ms: Utc::now().timestamp_millis(),
            };
            if let Err(e) = self.write_ledger(&ledger) {
                remove_dir_forcing_writable(&session_dir);
                return Err(e);
            }
            let process =
                ManagedKernelProcess::spawn(&exe_path, &runtime_config_path, &core_dir, &temp_dir)?;
            let kernel_pid = process.pid();
            ledger.kernel_pid = kernel_pid;
            self.write_ledger(&ledger)?;

            // 8. Wait for readiness: process alive + TCP port owner PID + Clash API + (TUN or mixed port).
            let clash = ClashApiClient::new(port, secret)?;
            let started = Instant::now();
            let deadline = started + STARTUP_READINESS_TIMEOUT;
            let elapsed_ms = || started.elapsed().as_millis() as u64;
            let mut report = ReadinessReport {
                step: ReadinessStep::ControlPort,
                elapsed_ms: 0,
                attempts: 0,
                port_ready_ms: None,
                api_ready_ms: None,
                exited: false,
                warnings: 0,
                errors: 0,
            };
            let mut port_verified = false;
            let mut api_snapshot = None;
            let mut tun_luid = None;
            let mut mixed_port_verified = proxy_mode != ProxyMode::LocalProxy;
            let mut confirmed_routing_mode: Option<LocalProxyRoutingMode> = None;
            let mut port_conflict = false;

            while Instant::now() < deadline {
                if !process.is_alive() {
                    break;
                }
                report.attempts += 1;
                if !port_verified {
                    match verify_loopback_tcp_port_owner(port, kernel_pid) {
                        Ok(true) => {
                            port_verified = true;
                            report.port_ready_ms = Some(elapsed_ms());
                        }
                        Ok(false) => {
                            report.step = ReadinessStep::ControlPort;
                            if is_port_bound_by_other(port, kernel_pid) {
                                report.step = ReadinessStep::PortConflict;
                                port_conflict = true;
                                break;
                            }
                            tokio::time::sleep(Duration::from_millis(120)).await;
                            continue;
                        }
                        Err(_) => {
                            report.step = ReadinessStep::PortLookup;
                            tokio::time::sleep(Duration::from_millis(120)).await;
                            continue;
                        }
                    }
                }

                // Only send Bearer secret AFTER port ownership by kernel_pid is proven!
                if api_snapshot.is_none() {
                    match clash.get_version().await {
                        Err(issue) => report.step = ReadinessStep::Version(issue),
                        Ok(_) => match clash.probe_selector(&materialized.selector_tag).await {
                            Err(issue) => report.step = ReadinessStep::Selector(issue),
                            Ok(sel) => {
                                api_snapshot = Some(sel);
                                report.api_ready_ms = Some(elapsed_ms());
                            }
                        },
                    }
                }

                if api_snapshot.is_some() {
                    match proxy_mode {
                        ProxyMode::Tun => {
                            if test_no_tun {
                                break;
                            }
                            match check_tun_ready(effective_adapter_name.as_deref(), &baseline) {
                                Err(_) => report.step = ReadinessStep::NetworkQuery,
                                Ok(tun) if !tun.adapter_present => {
                                    report.step = ReadinessStep::AdapterMissing
                                }
                                Ok(tun) if !tun.adapter_up => {
                                    report.step = ReadinessStep::AdapterDown
                                }
                                Ok(tun) if !tun.route_present => {
                                    report.step = ReadinessStep::RouteMissing
                                }
                                Ok(tun) => {
                                    tun_luid = tun.adapter_luid;
                                    break;
                                }
                            }
                        }
                        ProxyMode::LocalProxy => {
                            if !mixed_port_verified {
                                match verify_loopback_tcp_port_owner(local_proxy_port, kernel_pid) {
                                    Ok(true) => mixed_port_verified = true,
                                    Ok(false) => {
                                        report.step = ReadinessStep::MixedPort;
                                        if is_port_bound_by_other(local_proxy_port, kernel_pid) {
                                            report.step = ReadinessStep::MixedPortConflict;
                                            break;
                                        }
                                    }
                                    Err(_) => report.step = ReadinessStep::MixedPortLookup,
                                }
                            }
                            if mixed_port_verified && confirmed_routing_mode.is_none() {
                                report.step = ReadinessStep::ReadMode;
                                if let Ok(current_mode) = clash.get_mode().await {
                                    if current_mode == Some(routing_mode) {
                                        confirmed_routing_mode = Some(routing_mode);
                                    } else {
                                        report.step = ReadinessStep::SetMode;
                                        confirmed_routing_mode =
                                            clash.set_mode(routing_mode).await.ok();
                                    }
                                }
                            }
                            if mixed_port_verified && confirmed_routing_mode.is_some() {
                                break;
                            }
                        }
                    }
                }

                tokio::time::sleep(Duration::from_millis(150)).await;
            }

            let ready = process.is_alive()
                && port_verified
                && api_snapshot.is_some()
                && match proxy_mode {
                    ProxyMode::Tun => test_no_tun || tun_luid.is_some(),
                    ProxyMode::LocalProxy => {
                        mixed_port_verified && confirmed_routing_mode.is_some()
                    }
                };

            if ready {
                let sel = api_snapshot.unwrap();

                if let Some(luid) = tun_luid {
                    ledger.adapter_luid = Some(luid);
                    self.write_ledger(&ledger)?;
                }

                let system_proxy_active =
                    proxy_mode == ProxyMode::LocalProxy && auto_set_system_proxy;
                if system_proxy_active && !test_no_tun {
                    if let Err(e) = ledger.set_proxy(
                        &self.protected_root,
                        Some((local_proxy_port, bypass_local_addresses)),
                    ) {
                        process.stop(GRACEFUL_STOP_TIMEOUT);
                        remove_dir_forcing_writable(&session_dir);
                        if ledger.system_proxy.is_some()
                            || process.is_alive()
                            || session_dir.try_exists().unwrap_or(true)
                            || self.remove_ledger().is_err()
                        {
                            return Err(AppError::new(
                                ErrorCode::RecoveryPending,
                                ErrorStage::Recovery,
                                "系统代理设置失败，请重新检查恢复记录",
                            ));
                        }
                        return Err(e);
                    }
                }

                let traffic = Arc::new(LiveTrafficState::default());
                let (tx, rx) = tokio::sync::watch::channel(false);
                let _watcher = clash.spawn_traffic_watcher(Arc::clone(&traffic), rx);

                self.active = Some(ActiveSession {
                    _lease: lease,
                    session_id: session_id.clone(),
                    selector_tag: materialized.selector_tag.clone(),
                    selector: Some(sel.clone()),
                    selector_checked: Instant::now(),
                    proxy_checked: Instant::now(),
                    api_port: port,
                    probe_members: analyzed
                        .nodes
                        .iter()
                        .filter(|n| matches!(n.protocol.as_str(), "TUIC" | "VLESS" | "HYSTERIA2"))
                        .map(|n| n.tag.clone())
                        .collect(),
                    proxy_mode,
                    routing_mode: confirmed_routing_mode,
                    local_proxy_port: (proxy_mode == ProxyMode::LocalProxy)
                        .then_some(local_proxy_port),
                    bypass_local_addresses,
                    system_proxy_active,
                    adapter_name: effective_adapter_name.clone(),
                    adapter_luid: tun_luid,
                    test_no_tun,
                    session_dir,
                    runtime_config_path,
                    ledger,
                    baseline,
                    process,
                    clash,
                    traffic,
                    traffic_shutdown: tx,
                    started_at: Instant::now(),
                });

                return Ok(HelperResponse::SessionStarted {
                    session_id,
                    kernel_pid,
                    active_group: sel.group_tag,
                    active_node: sel.active_node,
                    members: sel.members,
                    adapter_name: effective_adapter_name,
                    proxy_mode,
                    routing_mode: confirmed_routing_mode,
                    local_proxy_port: (proxy_mode == ProxyMode::LocalProxy)
                        .then_some(local_proxy_port),
                    system_proxy_active,
                    stripped_fields: materialized.stripped_fields,
                });
            }

            report.exited = !process.is_alive();
            report.elapsed_ms = elapsed_ms();
            for level in process.drain_logs() {
                match level.as_str() {
                    "WARN" => report.warnings += 1,
                    "ERROR" => report.errors += 1,
                    _ => {}
                }
            }
            process.stop(GRACEFUL_STOP_TIMEOUT);
            let _ = fs::remove_file(&runtime_config_path);
            let restored = test_no_tun
                || proxy_mode != ProxyMode::Tun
                || verify_network_restored(&baseline, ledger.adapter_name.as_deref(), tun_luid)
                    .is_ok_and(|items| items.is_empty());
            if !restored || process.is_alive() {
                return Err(AppError::new(
                    ErrorCode::RecoveryPending,
                    ErrorStage::Recovery,
                    "启动失败，请重新核查网络恢复",
                )
                .with_readiness(report));
            }
            if port_conflict {
                last_err = Some(
                    AppError::new(
                        ErrorCode::PortConflict,
                        ErrorStage::Readiness,
                        "连续分配本机控制端口冲突，请稍后重试",
                    )
                    .with_readiness(report)
                    .retryable(true),
                );
                continue;
            }
            remove_dir_forcing_writable(&session_dir);
            if !session_dir.exists() {
                let _ = self.remove_ledger();
            }
            if report.step == ReadinessStep::MixedPortConflict {
                return Err(AppError::new(
                    ErrorCode::PortConflict,
                    ErrorStage::Readiness,
                    "启动期间本地代理端口被其他程序占用，请在设置中更换端口后重试",
                )
                .with_readiness(report)
                .retryable(true));
            }
            let msg = if report.exited {
                "内核在就绪前异常退出"
            } else if api_snapshot.is_none() {
                "内核控制接口未在预期时间内响应，已停止本次连接"
            } else if proxy_mode == ProxyMode::LocalProxy && !mixed_port_verified {
                "本地代理端口未能在预期时间内监听成功，已停止本次连接"
            } else if proxy_mode == ProxyMode::LocalProxy {
                "内核代理分流模式未能同步就绪，已停止本次连接"
            } else {
                "未检测到预期虚拟网卡或路由生效，已停止本次连接"
            };
            return Err(
                AppError::new(ErrorCode::ReadinessTimeout, ErrorStage::Readiness, msg)
                    .with_readiness(report)
                    .retryable(true),
            );
        }

        remove_dir_forcing_writable(&session_dir);
        if !session_dir.exists() {
            let _ = self.remove_ledger();
        }
        Err(last_err.unwrap_or_else(|| {
            AppError::new(
                ErrorCode::PortConflict,
                ErrorStage::Readiness,
                "连续分配本机控制端口冲突，请稍后重试",
            )
            .retryable(true)
        }))
    }
}

fn allocate_loopback_port_excluding(exclude: Option<u16>) -> Result<u16, AppError> {
    for _ in 0..8 {
        let listener = TcpListener::bind("127.0.0.1:0").map_err(|_| {
            AppError::new(
                ErrorCode::PortConflict,
                ErrorStage::Launch,
                "无法分配本机空闲控制端口",
            )
        })?;
        let port = listener
            .local_addr()
            .map_err(|_| {
                AppError::new(
                    ErrorCode::PortConflict,
                    ErrorStage::Launch,
                    "无法读取分配的控制端口",
                )
            })?
            .port();
        drop(listener);
        if exclude != Some(port) {
            return Ok(port);
        }
    }
    Err(AppError::new(
        ErrorCode::PortConflict,
        ErrorStage::Launch,
        "无法分配与本地代理不冲突的控制端口",
    ))
}

fn is_port_bound_by_other(port: u16, expected_pid: u32) -> bool {
    if verify_loopback_tcp_port_owner(port, expected_pid).unwrap_or(false) {
        return false;
    }
    TcpListener::bind(("127.0.0.1", port)).is_err()
}

fn generate_random_secret_hex() -> String {
    let mut bytes = [0u8; 32];
    rand::rng().fill_bytes(&mut bytes);
    hex::encode(bytes)
}
