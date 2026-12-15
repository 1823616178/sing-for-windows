use super::*;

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
        test_no_tun: bool,
    ) -> Result<HelperResponse, AppError> {
        if self.active.is_some() {
            return Err(AppError::new(
                ErrorCode::Busy,
                ErrorStage::Launch,
                "助手已有活动会话，拒绝并发启动",
            ));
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
        let analyzed = analyze_config_bytes(&raw_bytes, test_no_tun)?;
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

        // 5. Generate ephemeral port, 32-byte random Clash API secret, and materialized config.
        let mut last_err = None;
        for _attempt in 0..3 {
            let port = allocate_loopback_port()?;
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
                    tun_interface_override: None,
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
                let _ = fs::remove_dir_all(&session_dir);
                return Err(e);
            }

            // 7. Capture network baseline and persist recovery ledger before starting kernel.
            let baseline = capture_network_baseline()?;
            let mut ledger = RecoveryLedger {
                session_id: session_id.clone(),
                profile_id: profile_id.clone(),
                revision,
                kernel_pid: 0,
                adapter_name: analyzed.tun_interface_name.clone(),
                adapter_luid: None,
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

            // 8. Wait for readiness: process alive + TCP port owner PID + Clash API + TUN ready.
            let clash = ClashApiClient::new(port, secret)?;
            let deadline = Instant::now() + STARTUP_READINESS_TIMEOUT;
            let mut port_verified = false;
            let mut api_snapshot = None;
            let mut tun_luid = None;
            let mut port_conflict = false;

            while Instant::now() < deadline {
                if !process.is_alive() {
                    break;
                }
                if !port_verified {
                    match verify_loopback_tcp_port_owner(port, kernel_pid) {
                        Ok(true) => port_verified = true,
                        Ok(false) => {
                            // Check if SOME OTHER PID owns the port -> port conflict!
                            if is_port_bound_by_other(port, kernel_pid) {
                                port_conflict = true;
                                break;
                            }
                            tokio::time::sleep(Duration::from_millis(120)).await;
                            continue;
                        }
                        Err(_) => {
                            tokio::time::sleep(Duration::from_millis(120)).await;
                            continue;
                        }
                    }
                }

                // Only send Bearer secret AFTER port ownership by kernel_pid is proven!
                if api_snapshot.is_none() && clash.get_version().await.is_ok() {
                    if let Ok(sel) = clash.get_selector(&materialized.selector_tag).await {
                        api_snapshot = Some(sel);
                    }
                }

                if api_snapshot.is_some() {
                    if test_no_tun {
                        break;
                    }
                    if let Ok(tun) =
                        check_tun_ready(analyzed.tun_interface_name.as_deref(), &baseline)
                    {
                        if tun.adapter_present && tun.adapter_up && tun.route_present {
                            tun_luid = tun.adapter_luid;
                            break;
                        }
                    }
                }

                tokio::time::sleep(Duration::from_millis(200)).await;
            }

            let ready = process.is_alive()
                && port_verified
                && api_snapshot.is_some()
                && (test_no_tun || tun_luid.is_some());

            if ready {
                let sel = api_snapshot.unwrap();
                if let Some(luid) = tun_luid {
                    let mut updated = ledger.clone();
                    updated.adapter_luid = Some(luid);
                    self.write_ledger(&updated)?;
                }

                let traffic = Arc::new(LiveTrafficState::default());
                let (tx, rx) = tokio::sync::watch::channel(false);
                let _watcher = clash.spawn_traffic_watcher(Arc::clone(&traffic), rx);

                self.active = Some(ActiveSession {
                    _lease: lease,
                    session_id: session_id.clone(),
                    selector_tag: materialized.selector_tag.clone(),
                    api_port: port,
                    probe_members: analyzed
                        .nodes
                        .iter()
                        .filter(|n| matches!(n.protocol.as_str(), "TUIC" | "VLESS" | "HYSTERIA2"))
                        .map(|n| n.tag.clone())
                        .collect(),
                    adapter_name: analyzed.tun_interface_name.clone(),
                    adapter_luid: tun_luid,
                    test_no_tun,
                    session_dir,
                    runtime_config_path,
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
                    adapter_name: if test_no_tun {
                        None
                    } else {
                        analyzed.tun_interface_name
                    },
                    stripped_fields: materialized.stripped_fields,
                });
            }

            let died_early = !process.is_alive();
            process.stop(GRACEFUL_STOP_TIMEOUT);
            let _ = fs::remove_file(&runtime_config_path);
            let restored = test_no_tun
                || verify_network_restored(&baseline, ledger.adapter_name.as_deref(), tun_luid)
                    .is_ok_and(|items| items.is_empty());
            if !restored || process.is_alive() {
                return Err(AppError::new(
                    ErrorCode::RecoveryPending,
                    ErrorStage::Recovery,
                    "启动失败，请重新核查网络恢复",
                ));
            }
            if port_conflict {
                last_err = Some(AppError::new(
                    ErrorCode::PortConflict,
                    ErrorStage::Readiness,
                    "本机控制端口被占用，正在重新分配端口",
                ));
                continue;
            }
            remove_dir_forcing_writable(&session_dir);
            if !session_dir.exists() {
                let _ = self.remove_ledger();
            }
            let msg = if died_early {
                "内核在就绪前异常退出"
            } else if api_snapshot.is_none() {
                "内核控制接口未在预期时间内响应，已停止本次连接"
            } else {
                "未检测到预期虚拟网卡或路由生效，已停止本次连接"
            };
            return Err(
                AppError::new(ErrorCode::ReadinessTimeout, ErrorStage::Readiness, msg)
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

fn allocate_loopback_port() -> Result<u16, AppError> {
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
    Ok(port)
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
