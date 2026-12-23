use super::*;
use crate::win_net::loopback_listener_pid;
use chengliu_contract::{ReadinessReport, ReadinessStep, SlowStartupTask};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

// The kernel may still be opening Wintun or configuring Windows routes/DNS.
// Allow one bounded +15s extension when TUN startup shows concrete progress:
// either sing-box reported a slow TUN/inbound task, or Clash API is already
// live and the session-owned adapter exists while Windows finishes routes/DNS.
fn slow_tun_grace(
    limit: Duration,
    mode: ProxyMode,
    step: ReadinessStep,
    task: Option<SlowStartupTask>,
    active_adapter: impl FnOnce() -> Option<u64>,
) -> Option<(Duration, Option<u64>)> {
    if limit != STARTUP_READINESS_TIMEOUT || mode != ProxyMode::Tun {
        return None;
    }
    let extended = limit + Duration::from_secs(15);
    match step {
        ReadinessStep::ControlPort => match task {
            Some(SlowStartupTask::TunOpen) => Some((extended, active_adapter())),
            Some(
                SlowStartupTask::TunInterface
                | SlowStartupTask::TunStack
                | SlowStartupTask::Inbound,
            ) => Some((extended, Some(active_adapter()?))),
            _ => None,
        },
        ReadinessStep::AdapterDown | ReadinessStep::RouteMissing | ReadinessStep::DnsMissing => {
            Some((extended, Some(active_adapter()?)))
        }
        _ => None,
    }
}

/// Wait briefly for a just-closed Wintun adapter with the target name to finish
/// disappearing from Windows IP Helper before capturing the network baseline, so
/// a rapid TUN restart does not poison `owned_adapter_luid()` with its own dying adapter.
async fn capture_clean_tun_baseline(adapter_name: Option<&str>) -> Result<NetworkBaseline, AppError> {
    let deadline = Instant::now() + TUN_BASELINE_CLEAR_WAIT;
    loop {
        let baseline = capture_network_baseline()?;
        let lingering = adapter_name.is_some_and(|name| {
            baseline
                .adapters
                .values()
                .any(|adapter| adapter.friendly_name.eq_ignore_ascii_case(name))
        });
        if !lingering || Instant::now() >= deadline {
            return Ok(baseline);
        }
        tokio::time::sleep(Duration::from_millis(150)).await;
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct TunExpectConfig {
    expect_auto_route: bool,
    expect_ipv4: bool,
    expect_ipv6: bool,
    custom_routes: bool,
    expected_dns_ips: Vec<String>,
}

fn derive_tun_peer_ip(cidr: &str) -> Option<(IpAddr, u8, Option<String>)> {
    let (ip_str, len_str) = cidr.split_once('/')?;
    let ip: IpAddr = ip_str.trim().parse().ok()?;
    let prefix_len: u8 = len_str.trim().parse().ok()?;
    let peer = match ip {
        IpAddr::V4(v4)
            if prefix_len < 32 && v4.to_bits().trailing_ones() < u32::from(32 - prefix_len) =>
        {
            let next = u32::from(v4).checked_add(1)?;
            Some(Ipv4Addr::from(next).to_string())
        }
        IpAddr::V6(v6)
            if prefix_len < 128 && v6.to_bits().trailing_ones() < u32::from(128 - prefix_len) =>
        {
            let next = u128::from(v6).checked_add(1)?;
            Some(Ipv6Addr::from(next).to_string())
        }
        _ => None,
    };
    Some((ip, prefix_len, peer))
}

fn extract_tun_expectation(materialized_json: &str) -> TunExpectConfig {
    let mut expect_auto_route = false;
    let mut expect_ipv4 = false;
    let mut expect_ipv6 = false;
    let mut custom_routes = false;
    let mut expected_dns_ips = Vec::new();

    if let Ok(root) = serde_json::from_str::<serde_json::Value>(materialized_json) {
        if let Some(inbounds) = root.get("inbounds").and_then(|v| v.as_array()) {
            if let Some(tun) = inbounds
                .iter()
                .find(|item| item.get("type").and_then(|v| v.as_str()) == Some("tun"))
            {
                expect_auto_route = tun
                    .get("auto_route")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);

                let mut cidrs: Vec<&str> = Vec::new();
                for field in ["address", "inet4_address", "inet6_address"] {
                    match tun.get(field) {
                        Some(serde_json::Value::String(s)) => cidrs.push(s.as_str()),
                        Some(serde_json::Value::Array(arr)) => {
                            for entry in arr {
                                if let Some(s) = entry.as_str() {
                                    cidrs.push(s);
                                }
                            }
                        }
                        _ => {}
                    }
                }
                for cidr in cidrs {
                    if let Some((ip, _plen, peer)) = derive_tun_peer_ip(cidr) {
                        // sing-tun derives at most one DNS peer per address family.
                        let seen = if ip.is_ipv4() {
                            &mut expect_ipv4
                        } else {
                            &mut expect_ipv6
                        };
                        if !*seen {
                            *seen = true;
                            expected_dns_ips.extend(peer);
                        }
                    }
                }
                custom_routes = [
                    "route_address",
                    "route_exclude_address",
                    "route_address_set",
                    "route_exclude_address_set",
                    "inet4_route_address",
                    "inet6_route_address",
                    "inet4_route_exclude_address",
                    "inet6_route_exclude_address",
                ]
                .iter()
                .any(|key| {
                    tun.get(key).is_some_and(|v| {
                        v.as_str().is_some_and(|s| !s.is_empty())
                            || v.as_array().is_some_and(|a| !a.is_empty())
                    })
                });
                if let Some(dns) = tun.get("dns_address") {
                    let explicit: Vec<_> = dns
                        .as_str()
                        .into_iter()
                        .chain(
                            dns.as_array()
                                .into_iter()
                                .flatten()
                                .filter_map(|v| v.as_str()),
                        )
                        .filter_map(|s| s.parse::<IpAddr>().ok())
                        .map(|ip| ip.to_string())
                        .collect();
                    if !explicit.is_empty() {
                        expected_dns_ips = explicit
                            .into_iter()
                            .filter(|s| {
                                if s.contains(':') {
                                    expect_ipv6
                                } else {
                                    expect_ipv4
                                }
                            })
                            .collect();
                    }
                }
                let mode = tun
                    .get("dns_mode")
                    .and_then(|v| v.as_str())
                    .unwrap_or_default();
                if mode == "disabled" || (mode.is_empty() && !expect_auto_route) {
                    expected_dns_ips.clear();
                }
            }
        }
    }

    if !expect_ipv4 && !expect_ipv6 {
        expect_ipv4 = true;
    }

    TunExpectConfig {
        expect_auto_route,
        expect_ipv4,
        expect_ipv6,
        custom_routes,
        expected_dns_ips,
    }
}

impl HelperController {
    fn cleanup_session_dir_only(&self, session_dir: &Path, original_err: AppError) -> AppError {
        remove_dir_forcing_writable(session_dir);
        if session_dir.try_exists().unwrap_or(true) {
            return AppError::new(
                ErrorCode::RecoveryPending,
                ErrorStage::Recovery,
                "启动失败且临时会话目录未能清理，请核查恢复状态",
            )
            .with_residuals(vec![RecoveryItem {
                category: "storage".into(),
                identifier: "session".into(),
                description: "启动失败后未能删除临时会话目录".into(),
                owned_by_session: true,
                modified_externally: false,
            }]);
        }
        original_err
    }

    #[allow(clippy::too_many_arguments)]
    fn rollback_failed_attempt(
        &self,
        process: Option<&ManagedKernelProcess>,
        ledger: &RecoveryLedger,
        baseline: &NetworkBaseline,
        runtime_config_path: &Path,
        session_dir: &Path,
        remove_session_dir: bool,
        tun_luid: Option<u64>,
        tun_dns: &[String],
        proxy_mode: ProxyMode,
        test_no_tun: bool,
        report: Option<&mut ReadinessReport>,
        original_err: AppError,
    ) -> AppError {
        let mut residuals = Vec::new();

        if let Some(ref applied) = ledger.system_proxy {
            if SystemProxyManager::windows().restore(applied).is_err() {
                residuals.push(RecoveryItem {
                    category: "system_proxy".into(),
                    identifier: applied.proxy_server.clone(),
                    description: "启动回滚时未能恢复 Windows 系统代理，请核查系统代理设置".into(),
                    owned_by_session: true,
                    modified_externally: false,
                });
            }
        }

        if let Some(proc) = process {
            proc.stop(GRACEFUL_STOP_TIMEOUT);
            // Wait for background pipe reader to finish classifying trailing FATAL lines.
            proc.wait_logs_drained(LOG_DRAIN_WAIT);
            if let Some(rep) = report {
                rep.exit_code = proc.exit_code();
                rep.slow_task = proc.slow_startup_task();
                rep.error_kinds = proc.startup_error_kinds();
                for level in proc.drain_logs() {
                    match level.as_str() {
                        "WARN" => rep.warnings += 1,
                        "ERROR" => rep.errors += 1,
                        _ => {}
                    }
                }
                rep.recent_log_lines = proc.drain_log_lines();
                rep.dropped_log_lines = rep
                    .dropped_log_lines
                    .saturating_add(proc.drain_dropped_log_lines());
            }
            if proc.is_alive() {
                residuals.push(RecoveryItem {
                    category: "process".into(),
                    identifier: format!("pid:{}", proc.pid()),
                    description: "启动失败回滚后内核进程仍未退出，请核查网络与进程状态".into(),
                    owned_by_session: true,
                    modified_externally: false,
                });
            }
        }

        let _ = fs::remove_file(runtime_config_path);

        if proxy_mode == ProxyMode::Tun && !test_no_tun {
            if process.is_none_or(|proc| !proc.is_alive()) {
                super::recovery::repair_after_exit(
                    &mut residuals,
                    baseline,
                    ledger.adapter_name.as_deref(),
                    tun_luid,
                    tun_dns,
                );
            }
            match wait_network_restored(
                baseline,
                ledger.adapter_name.as_deref(),
                tun_luid,
                tun_dns,
                NETWORK_TEARDOWN_WAIT,
            ) {
                Ok(mut net_items) => {
                    let tun_clean = net_items.is_empty();
                    residuals.append(&mut net_items);
                    if tun_clean {
                        std::thread::sleep(TUN_POST_TEARDOWN_SETTLE);
                    }
                }
                Err(_) => residuals.push(RecoveryItem {
                    category: "network".into(),
                    identifier: "verify".into(),
                    description: "启动失败回滚后未能核查 Windows 网卡、路由与 DNS 状态".into(),
                    owned_by_session: false,
                    modified_externally: false,
                }),
            }
        }

        if remove_session_dir {
            remove_dir_forcing_writable(session_dir);
            if session_dir.try_exists().unwrap_or(true) {
                residuals.push(RecoveryItem {
                    category: "storage".into(),
                    identifier: "session".into(),
                    description: "启动失败回滚后未能删除临时会话目录".into(),
                    owned_by_session: true,
                    modified_externally: false,
                });
            }
        }

        if residuals.is_empty() && self.remove_ledger().is_err() {
            residuals.push(RecoveryItem {
                category: if proxy_mode == ProxyMode::Tun {
                    "tun_ledger"
                } else {
                    "ledger"
                }
                .into(),
                identifier: "recovery.json".into(),
                description: "启动失败回滚后未能删除恢复记录文件".into(),
                owned_by_session: true,
                modified_externally: false,
            });
        }

        if !residuals.is_empty() {
            let mut err = AppError::new(
                ErrorCode::RecoveryPending,
                ErrorStage::Recovery,
                "启动失败且存在未清理的网络或会话残留，请核查恢复状态",
            )
            .with_residuals(residuals);
            if let Some(rep) = original_err.readiness {
                err.readiness = Some(rep);
            }
            return err;
        }

        original_err
    }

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
        ip_routing: chengliu_contract::IpRouting,
        app_routing: chengliu_contract::AppRouting,
        local_proxy_port: u16,
        auto_set_system_proxy: bool,
        bypass_local_addresses: bool,
        trusted_rule_origin: Option<String>,
        test_no_tun: bool,
    ) -> Result<HelperResponse, AppError> {
        if self.tun_only && proxy_mode != ProxyMode::Tun {
            return Err(AppError::new(
                ErrorCode::ValidationFailed,
                ErrorStage::Privilege,
                "受限 TUN 服务仅允许处理 TUN 模式会话",
            ));
        }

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
        if let HelperResponse::RecoveryReport {
            pending: true,
            items,
            ..
        } = rec
        {
            return Err(AppError::new(
                ErrorCode::RecoveryPending,
                ErrorStage::Recovery,
                "存在未清理的上次会话恢复记录，请先检查并清理",
            )
            .with_residuals(items));
        }

        // 1. Verify trusted core binary inside protected directory.
        let arch = if cfg!(target_arch = "aarch64") {
            "arm64"
        } else if cfg!(target_arch = "x86") {
            "386"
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
        // Only portal profiles carry a trusted rule origin. Keep their DNS and
        // selector cache in the session tree, removed by stop and recovery.
        let cache_dir = if trusted_rule_origin.is_some() {
            session_dir.join("cache")
        } else {
            self.caches_dir()
                .join(format!(
                    "{}-r{}",
                    sanitize_path_component(&profile_id)?,
                    revision
                ))
                .join(format!("v{}", sanitize_path_component(&core_version)?))
        };
        fs::create_dir_all(&rules_dir).map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Privilege,
                "无法创建受保护会话规则目录",
            )
        })?;
        if fs::create_dir_all(&temp_dir).is_err() {
            return Err(self.cleanup_session_dir_only(
                &session_dir,
                AppError::new(
                    ErrorCode::Storage,
                    ErrorStage::Privilege,
                    "无法创建受保护会话临时目录",
                ),
            ));
        }
        if fs::create_dir_all(&cache_dir).is_err() {
            return Err(self.cleanup_session_dir_only(
                &session_dir,
                AppError::new(
                    ErrorCode::Storage,
                    ErrorStage::Privilege,
                    "无法创建隔离缓存目录",
                ),
            ));
        }

        let mut rule_local_paths = BTreeMap::new();
        for rf in &staged_rules {
            let src = PathBuf::from(&rf.staged_path);
            if let Err(e) = reject_reparse_points(&src) {
                return Err(self.cleanup_session_dir_only(&session_dir, e));
            }
            let safe_tag = match sanitize_path_component(&rf.tag) {
                Ok(t) => t,
                Err(e) => return Err(self.cleanup_session_dir_only(&session_dir, e)),
            };
            let ext = if rf.format == "source" { "json" } else { "srs" };
            let dest = rules_dir.join(format!("{safe_tag}.{ext}"));
            if fs::copy(&src, &dest).is_err() {
                return Err(self.cleanup_session_dir_only(
                    &session_dir,
                    AppError::new(
                        ErrorCode::RuleSetPartialFailure,
                        ErrorStage::Privilege,
                        format!("无法复制规则集 `{}` 至受保护目录", rf.tag),
                    ),
                ));
            }
            let (actual_sha, actual_size) = match sha256_file(&dest) {
                Ok(v) => v,
                Err(e) => return Err(self.cleanup_session_dir_only(&session_dir, e)),
            };
            if actual_sha != rf.expected_sha256 || actual_size != rf.expected_size {
                return Err(self.cleanup_session_dir_only(
                    &session_dir,
                    AppError::new(
                        ErrorCode::CoreIntegrityFailed,
                        ErrorStage::Privilege,
                        format!("规则集 `{}` 摘要与已确认快照不一致，已拒绝启动", rf.tag),
                    ),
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

        let mut log_terms: Vec<String> =
            analyzed.nodes.iter().map(|node| node.tag.clone()).collect();
        log_terms.extend(analyzed.selector_tag.iter().cloned());
        log_terms.extend(analyzed.primary_inbound_tag.iter().cloned());

        // 5. Capture network baseline (for TUN), generate ephemeral Clash API port/secret, and materialize config.
        let mut last_err = None;
        for attempt in 0..3 {
            let mut baseline = if proxy_mode == ProxyMode::Tun && !test_no_tun {
                match capture_clean_tun_baseline(effective_adapter_name.as_deref()).await {
                    Ok(b) => b,
                    Err(e) => return Err(self.cleanup_session_dir_only(&session_dir, e)),
                }
            } else {
                NetworkBaseline::default()
            };
            let enable_tun_ipv6 = proxy_mode == ProxyMode::Tun
                && !test_no_tun
                && baseline.has_physical_ipv6_default_route(effective_adapter_name.as_deref());
            let tun_route_excludes = if proxy_mode == ProxyMode::Tun && !test_no_tun {
                baseline.host_local_route_excludes(
                    effective_adapter_name.as_deref(),
                    enable_tun_ipv6,
                )
            } else {
                Vec::new()
            };

            let port = match allocate_loopback_port_excluding(
                (proxy_mode == ProxyMode::LocalProxy).then_some(local_proxy_port),
            ) {
                Ok(p) => p,
                Err(e) => return Err(self.cleanup_session_dir_only(&session_dir, e)),
            };
            let secret = generate_random_secret_hex();
            let cache_db_path = cache_dir.join("cache.db").to_string_lossy().into_owned();

            let materialized = match materialize_runtime_config(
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
                    ip_routing: ip_routing.clone(),
                    app_routing: app_routing.clone(),
                    local_proxy_port,
                    enable_tun_ipv6,
                    tun_route_excludes,
                    test_no_tun,
                },
            ) {
                Ok(m) => m,
                Err(e) => return Err(self.cleanup_session_dir_only(&session_dir, e)),
            };
            let tun_cfg = extract_tun_expectation(&materialized.json_text);

            let runtime_config_path = session_dir.join("runtime.json");
            if fs::write(&runtime_config_path, materialized.json_text.as_bytes()).is_err() {
                return Err(self.cleanup_session_dir_only(
                    &session_dir,
                    AppError::new(
                        ErrorCode::Storage,
                        ErrorStage::Launch,
                        "无法写入受保护运行配置",
                    ),
                ));
            }

            // 6. Pre-flight check using the exact same verified binary.
            if let Err(e) = run_kernel_check(&exe_path, &runtime_config_path) {
                return Err(self.cleanup_session_dir_only(&session_dir, e));
            }

            // 7. Persist recovery ledger before starting kernel.
            let mut ledger = RecoveryLedger {
                session_id: session_id.clone(),
                profile_id: profile_id.clone(),
                revision,
                kernel_pid: 0,
                proxy_mode,
                adapter_name: effective_adapter_name.clone(),
                adapter_luid: None,
                tun_dns_servers: if proxy_mode == ProxyMode::Tun && !test_no_tun {
                    tun_cfg.expected_dns_ips.clone()
                } else {
                    Vec::new()
                },
                network_baseline: (proxy_mode == ProxyMode::Tun && !test_no_tun)
                    .then(|| baseline.clone()),
                system_proxy: None,
                session_dir: session_dir.to_string_lossy().into_owned(),
                started_at_ms: Utc::now().timestamp_millis(),
            };
            if let Err(e) = self.write_ledger(&ledger) {
                return Err(self.cleanup_session_dir_only(&session_dir, e));
            }

            let process = match ManagedKernelProcess::spawn(
                &exe_path,
                &runtime_config_path,
                &core_dir,
                &temp_dir,
                &log_terms,
            ) {
                Ok(p) => p,
                Err(e) => {
                    return Err(self.rollback_failed_attempt(
                        None,
                        &ledger,
                        &baseline,
                        &runtime_config_path,
                        &session_dir,
                        true,
                        None,
                        &ledger.tun_dns_servers,
                        proxy_mode,
                        test_no_tun,
                        None,
                        e,
                    ));
                }
            };
            let kernel_pid = process.pid();
            ledger.kernel_pid = kernel_pid;
            if let Err(e) = self.write_ledger(&ledger) {
                return Err(self.rollback_failed_attempt(
                    Some(&process),
                    &ledger,
                    &baseline,
                    &runtime_config_path,
                    &session_dir,
                    true,
                    None,
                    &ledger.tun_dns_servers,
                    proxy_mode,
                    test_no_tun,
                    None,
                    e,
                ));
            }

            // 8. Wait for readiness: process alive + TCP port owner PID + Clash API + (TUN or mixed port).
            let clash = match ClashApiClient::new(port, secret) {
                Ok(c) => c,
                Err(e) => {
                    return Err(self.rollback_failed_attempt(
                        Some(&process),
                        &ledger,
                        &baseline,
                        &runtime_config_path,
                        &session_dir,
                        true,
                        None,
                        &ledger.tun_dns_servers,
                        proxy_mode,
                        test_no_tun,
                        None,
                        e,
                    ));
                }
            };
            let started = Instant::now();
            let mut limit = STARTUP_READINESS_TIMEOUT;
            let elapsed_ms = || started.elapsed().as_millis() as u64;
            let mut report = ReadinessReport {
                step: ReadinessStep::ControlPort,
                slow_task: None,
                elapsed_ms: 0,
                attempts: 0,
                port_ready_ms: None,
                api_ready_ms: None,
                exited: false,
                exit_code: None,
                warnings: 0,
                errors: 0,
                error_kinds: Vec::new(),
                recent_log_lines: Vec::new(),
                dropped_log_lines: 0,
            };
            let mut port_verified = false;
            let mut api_snapshot = None;
            let mut expect = TunReadinessExpectation {
                expected_name: ledger.adapter_name.clone(),
                expected_luid: None,
                expect_auto_route: tun_cfg.expect_auto_route,
                expect_ipv4: tun_cfg.expect_ipv4,
                expect_ipv6: tun_cfg.expect_ipv6,
                custom_routes: tun_cfg.custom_routes,
                expected_dns: tun_cfg.expected_dns_ips.clone(),
            };
            let mut tun_ready_confirmed = false;
            let observed_tun_dns = tun_cfg.expected_dns_ips.clone();
            let mut mixed_port_verified = proxy_mode != ProxyMode::LocalProxy;
            let mut confirmed_routing_mode: Option<LocalProxyRoutingMode> = None;
            let mut port_conflict = false;

            while process.is_alive() {
                if started.elapsed() >= limit {
                    if test_no_tun {
                        break;
                    }
                    let Some((extended, luid)) = slow_tun_grace(
                        limit,
                        proxy_mode,
                        report.step,
                        process.slow_startup_task(),
                        || {
                            let tun = check_tun_ready(&expect, &baseline).ok()?;
                            let ready_enough = match report.step {
                                ReadinessStep::AdapterDown => tun.adapter_present,
                                _ => tun.adapter_present && tun.adapter_up,
                            };
                            tun.adapter_luid.filter(|_| ready_enough)
                        },
                    ) else {
                        break;
                    };
                    limit = extended;
                    if let Some(luid) = luid {
                        expect.expected_luid = Some(luid);
                    }
                    // Probe again under the same PID, authenticated API and network checks.
                    continue;
                }
                report.attempts += 1;
                if !port_verified {
                    match loopback_listener_pid(port) {
                        Ok(Some(owner)) if owner == kernel_pid => {
                            port_verified = true;
                            report.port_ready_ms = Some(elapsed_ms());
                        }
                        Ok(Some(_)) => {
                            report.step = ReadinessStep::PortConflict;
                            port_conflict = true;
                            break;
                        }
                        Ok(None) => {
                            report.step = ReadinessStep::ControlPort;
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
                                tun_ready_confirmed = true;
                                break;
                            }
                            match check_tun_ready(&expect, &baseline) {
                                Err(_) => report.step = ReadinessStep::NetworkQuery,
                                Ok(tun) => {
                                    // Pin subsequent polls and rollback checks to this LUID.
                                    if let Some(luid) = tun.adapter_luid {
                                        expect.expected_luid = Some(luid);
                                    }
                                    if !tun.adapter_present {
                                        report.step = ReadinessStep::AdapterMissing;
                                    } else if !tun.adapter_up {
                                        report.step = ReadinessStep::AdapterDown;
                                    } else if !tun.route_present {
                                        report.step = ReadinessStep::RouteMissing;
                                    } else if !tun.dns_ready {
                                        report.step = ReadinessStep::DnsMissing;
                                    } else {
                                        baseline.record_tun(&tun, &tun_cfg.expected_dns_ips);
                                        ledger.network_baseline = Some(baseline.clone());
                                        tun_ready_confirmed = true;
                                        break;
                                    }
                                }
                            }
                        }
                        ProxyMode::LocalProxy => {
                            if !mixed_port_verified {
                                match loopback_listener_pid(local_proxy_port) {
                                    Ok(Some(owner)) if owner == kernel_pid => {
                                        mixed_port_verified = true
                                    }
                                    Ok(Some(_)) => {
                                        report.step = ReadinessStep::MixedPortConflict;
                                        break;
                                    }
                                    Ok(None) => report.step = ReadinessStep::MixedPort,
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

            let tun_luid = expect.expected_luid;
            let ready = process.is_alive()
                && port_verified
                && api_snapshot.is_some()
                && match proxy_mode {
                    ProxyMode::Tun => test_no_tun || (tun_ready_confirmed && tun_luid.is_some()),
                    ProxyMode::LocalProxy => {
                        mixed_port_verified && confirmed_routing_mode.is_some()
                    }
                };

            if ready {
                let sel = api_snapshot.unwrap();

                if proxy_mode == ProxyMode::Tun && !test_no_tun {
                    crate::win_net::flush_windows_dns_cache();
                    ledger.adapter_luid = tun_luid;
                    ledger.tun_dns_servers = observed_tun_dns.clone();
                    if let Err(e) = self.write_ledger(&ledger) {
                        return Err(self.rollback_failed_attempt(
                            Some(&process),
                            &ledger,
                            &baseline,
                            &runtime_config_path,
                            &session_dir,
                            true,
                            tun_luid,
                            &observed_tun_dns,
                            proxy_mode,
                            test_no_tun,
                            None,
                            e,
                        ));
                    }
                }

                let system_proxy_active =
                    proxy_mode == ProxyMode::LocalProxy && auto_set_system_proxy;
                let mut proxy_guard = None;
                if system_proxy_active && !test_no_tun {
                    if let Err(e) = ledger.set_proxy(
                        &self.protected_root,
                        &mut proxy_guard,
                        Some((local_proxy_port, bypass_local_addresses)),
                    ) {
                        return Err(self.rollback_failed_attempt(
                            Some(&process),
                            &ledger,
                            &baseline,
                            &runtime_config_path,
                            &session_dir,
                            true,
                            tun_luid,
                            &observed_tun_dns,
                            proxy_mode,
                            test_no_tun,
                            None,
                            e,
                        ));
                    }
                }

                let traffic = Arc::new(LiveTrafficState::default());
                let (tx, rx) = tokio::sync::watch::channel(false);
                let _watcher = clash.spawn_traffic_watcher(Arc::clone(&traffic), rx);

                let final_adapter_name = ledger.adapter_name.clone();
                self.active = Some(ActiveSession {
                    _lease: lease,
                    proxy_guard,
                    session_id: session_id.clone(),
                    selector_tag: materialized.selector_tag.clone(),
                    selector_members: sel.members.clone(),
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
                    adapter_name: final_adapter_name.clone(),
                    adapter_luid: tun_luid,
                    tun_dns_servers: observed_tun_dns,
                    test_no_tun,
                    tun_readiness: expect,
                    tun_checked: Instant::now(),
                    tun_network_healthy: true,
                    session_dir,
                    runtime_config_path,
                    ledger,
                    baseline: Arc::new(baseline),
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
                    adapter_name: final_adapter_name,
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

            let will_retry_port = port_conflict && attempt + 1 < 3;
            let base_err = if port_conflict {
                AppError::new(
                    ErrorCode::PortConflict,
                    ErrorStage::Readiness,
                    "连续分配本机控制端口冲突，请稍后重试",
                )
                .retryable(true)
            } else if report.step == ReadinessStep::MixedPortConflict {
                AppError::new(
                    ErrorCode::PortConflict,
                    ErrorStage::Readiness,
                    "启动期间本地代理端口被其他程序占用，请在设置中更换端口后重试",
                )
                .retryable(true)
            } else {
                let msg = if report.exited {
                    "代理核心启动中途意外退出，请查看故障记录了解原因"
                } else if !port_verified && limit > STARTUP_READINESS_TIMEOUT && tun_luid.is_some()
                {
                    "TUN 网卡已启用，但等待控制端口超时，已停止本次连接，请稍后重试"
                } else if !port_verified && limit > STARTUP_READINESS_TIMEOUT {
                    "等待 TUN 网卡初始化超时，已停止本次连接，请稍后重试"
                } else if !port_verified {
                    "代理核心未能正常启动，连接已停止，请查看故障记录"
                } else if api_snapshot.is_none() {
                    "代理核心响应超时，已自动停止本次连接，请重试"
                } else if proxy_mode == ProxyMode::LocalProxy && !mixed_port_verified {
                    "本地代理端口未能及时开启，已停止本次连接，请重试或更换端口"
                } else if proxy_mode == ProxyMode::LocalProxy {
                    "代理分流模式未能生效，已停止本次连接，请重试"
                } else if report.step == ReadinessStep::DnsMissing {
                    "全局网卡（TUN）已创建，但系统 DNS 未接管成功，已自动停止本次连接"
                } else {
                    "全局网卡（TUN）或系统路由未能生效，已自动停止本次连接"
                };
                AppError::new(ErrorCode::ReadinessTimeout, ErrorStage::Readiness, msg)
                    .retryable(true)
            };

            let rolled = self.rollback_failed_attempt(
                Some(&process),
                &ledger,
                &baseline,
                &runtime_config_path,
                &session_dir,
                !will_retry_port,
                tun_luid,
                &observed_tun_dns,
                proxy_mode,
                test_no_tun,
                Some(&mut report),
                base_err,
            );
            let final_err = rolled.with_readiness(report);
            if final_err.code == ErrorCode::RecoveryPending {
                return Err(final_err);
            }
            if will_retry_port {
                last_err = Some(final_err);
                continue;
            }
            return Err(final_err);
        }

        let fallback = last_err.unwrap_or_else(|| {
            AppError::new(
                ErrorCode::PortConflict,
                ErrorStage::Readiness,
                "连续分配本机控制端口冲突，请稍后重试",
            )
            .retryable(true)
        });
        Err(self.cleanup_session_dir_only(&session_dir, fallback))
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

fn generate_random_secret_hex() -> String {
    let mut bytes = [0u8; 32];
    rand::rng().fill_bytes(&mut bytes);
    hex::encode(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn slow_tun_interface_gets_one_bounded_grace_period() {
        let slow = Some(SlowStartupTask::TunInterface);
        let extend =
            |limit, mode, step, task, adapter| slow_tun_grace(limit, mode, step, task, || adapter);
        let base = STARTUP_READINESS_TIMEOUT;
        let port = ReadinessStep::ControlPort;
        let tun = ProxyMode::Tun;
        let active = Some(42);
        let (limit, luid) = extend(base, tun, port, slow, active).unwrap();
        assert_eq!(limit, Duration::from_secs(35));
        assert_eq!(luid, Some(42));
        // Never extends twice.
        assert!(extend(limit, tun, port, slow, active).is_none());
        // TunStack and Inbound extend when the adapter is already live.
        assert_eq!(
            extend(base, tun, port, Some(SlowStartupTask::TunStack), active),
            Some((Duration::from_secs(35), Some(42)))
        );
        assert_eq!(
            extend(base, tun, port, Some(SlowStartupTask::Inbound), active),
            Some((Duration::from_secs(35), Some(42)))
        );
        // TunOpen may still be opening Wintun before the adapter appears.
        assert_eq!(
            extend(base, tun, port, Some(SlowStartupTask::TunOpen), None),
            Some((Duration::from_secs(35), None))
        );
        assert_eq!(
            extend(base, tun, port, Some(SlowStartupTask::TunOpen), active),
            Some((Duration::from_secs(35), Some(42)))
        );
        // Post-API adapter/route/DNS steps extend once when the owned adapter exists.
        for step in [
            ReadinessStep::AdapterDown,
            ReadinessStep::RouteMissing,
            ReadinessStep::DnsMissing,
        ] {
            assert_eq!(
                extend(base, tun, step, None, active),
                Some((Duration::from_secs(35), Some(42)))
            );
            assert!(extend(base, tun, step, None, None).is_none());
        }
        // Unrelated or stalled states still fail fast at 20s.
        assert!(extend(base, tun, port, slow, None).is_none());
        assert!(extend(base, tun, port, None, active).is_none());
        assert!(extend(base, ProxyMode::LocalProxy, port, slow, active).is_none());
        assert!(extend(base, tun, ReadinessStep::PortLookup, slow, active).is_none());
        assert!(extend(base, tun, ReadinessStep::AdapterMissing, None, active).is_none());
        assert!(extend(base, tun, port, Some(SlowStartupTask::ClashServer), active).is_none());
    }

    #[test]
    fn respects_explicit_dns_and_only_uses_first_address_in_each_family() {
        let mut config = serde_json::json!({"inbounds": [{"type":"tun","auto_route":true,
            "address":["172.19.0.1/30","172.20.0.1/30"],"route_address":["10.0.0.0/8"]}]});
        let exp = extract_tun_expectation(&config.to_string());
        assert!(exp.custom_routes);
        assert_eq!(exp.expected_dns_ips, ["172.19.0.2"]);
        config["inbounds"][0]["dns_address"] = serde_json::json!(["1.1.1.1", "fd00::1"]);
        assert_eq!(
            extract_tun_expectation(&config.to_string()).expected_dns_ips,
            ["1.1.1.1"]
        );
        config["inbounds"][0]["dns_mode"] = serde_json::json!("disabled");
        assert!(extract_tun_expectation(&config.to_string())
            .expected_dns_ips
            .is_empty());
    }

    #[test]
    fn extracts_tun_route_and_dns_expectations_from_materialized_config() {
        let v4 = serde_json::json!({
            "inbounds": [{
                "type": "tun",
                "address": ["172.19.0.1/30"],
                "auto_route": true
            }]
        })
        .to_string();
        let exp = extract_tun_expectation(&v4);
        assert!(exp.expect_auto_route);
        assert!(exp.expect_ipv4);
        assert!(!exp.expect_ipv6);
        assert!(!exp.custom_routes);
        assert_eq!(exp.expected_dns_ips, vec!["172.19.0.2"]);

        let dual = serde_json::json!({
            "inbounds": [{
                "type": "tun",
                "address": ["172.19.0.1/30", "fdfe:dcba:9876::1/126"],
                "auto_route": true
            }]
        })
        .to_string();
        let exp = extract_tun_expectation(&dual);
        assert!(exp.expect_ipv4 && exp.expect_ipv6);
        assert_eq!(
            exp.expected_dns_ips,
            vec!["172.19.0.2", "fdfe:dcba:9876::2"]
        );

        let no_auto = serde_json::json!({
            "inbounds": [{
                "type": "tun",
                "address": ["172.19.0.1/32"],
                "auto_route": false
            }]
        })
        .to_string();
        let exp = extract_tun_expectation(&no_auto);
        assert!(!exp.expect_auto_route);

        assert!(exp.expected_dns_ips.is_empty());
    }

    #[tokio::test]
    async fn tun_only_service_controller_rejects_local_proxy_requests() {
        let dir = tempfile::tempdir().unwrap();
        let mut ctrl = HelperController::new_tun_service(dir.path().into()).unwrap();
        let resp = ctrl
            .handle_request(HelperRequest::StartSession {
                session_id: "s-1".into(),
                profile_id: "p-1".into(),
                revision: 1,
                core_version: chengliu_core_dist::current_manifest().version.into(),
                raw_config_path: "unused".into(),
                raw_config_sha256: "0".into(),
                staged_rules: Vec::new(),
                preferred_node: None,
                proxy_mode: ProxyMode::LocalProxy,
                routing_mode: LocalProxyRoutingMode::Rule,
                ip_routing: Default::default(),
                app_routing: Default::default(),
                local_proxy_port: 3067,
                auto_set_system_proxy: true,
                bypass_local_addresses: true,
                trusted_rule_origin: None,
                test_no_tun: true,
            })
            .await;
        assert!(matches!(
            resp,
            HelperResponse::Error {
                error: AppError {
                    code: ErrorCode::ValidationFailed,
                    ..
                }
            }
        ));
    }

    #[test]
    fn locked_session_dir_on_failed_start_escalates_to_recovery_pending() {
        use std::os::windows::fs::OpenOptionsExt;
        let dir = tempfile::tempdir().unwrap();
        let ctrl = HelperController::new(dir.path().into()).unwrap();
        let sdir = dir.path().join("sessions").join("locked");
        fs::create_dir_all(&sdir).unwrap();
        let sentinel = sdir.join("runtime.json");
        fs::write(&sentinel, b"{}").unwrap();
        let _lock = fs::OpenOptions::new()
            .read(true)
            .share_mode(0)
            .open(&sentinel)
            .unwrap();
        let ledger = RecoveryLedger {
            session_id: "locked".into(),
            profile_id: "p".into(),
            revision: 1,
            kernel_pid: 0,
            proxy_mode: ProxyMode::LocalProxy,
            adapter_name: None,
            adapter_luid: None,
            tun_dns_servers: Vec::new(),
            network_baseline: None,
            system_proxy: None,
            session_dir: sdir.to_string_lossy().into_owned(),
            started_at_ms: 0,
        };
        ctrl.write_ledger(&ledger).unwrap();
        let err = ctrl.rollback_failed_attempt(
            None,
            &ledger,
            &NetworkBaseline::default(),
            &sentinel,
            &sdir,
            true,
            None,
            &[],
            ProxyMode::LocalProxy,
            true,
            None,
            AppError::new(
                ErrorCode::ReadinessTimeout,
                ErrorStage::Readiness,
                "timeout",
            ),
        );
        assert_eq!(err.code, ErrorCode::RecoveryPending);
        assert!(err.residual_items.iter().any(|i| i.category == "storage"));
        // Ledger must stay on disk when cleanup was incomplete!
        assert!(dir.path().join("recovery.json").exists());
    }
}
