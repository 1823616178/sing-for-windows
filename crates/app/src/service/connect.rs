use super::*;

impl AppService {
    /// Initiate a connection for `(profile_id, expected_revision)`.
    /// Idempotent while a start is already in flight; late callbacks after cancel are dropped.
    pub async fn connect(
        self: &Arc<Self>,
        profile_id: String,
        expected_revision: u64,
    ) -> Result<String, AppError> {
        let new_op = format!("op-{}", Uuid::new_v4().simple());
        let new_sid = format!("ses-{}", Uuid::new_v4().simple());

        let check_quota = {
            let inner = self.inner.lock().unwrap();
            if let Some(op) = &inner.coordinator.state().active_operation_id {
                return Ok(op.clone());
            }
            inner.index.active_profile_id.as_ref() == Some(&profile_id)
                && inner.index.profiles.iter().any(|p| {
                    p.id == profile_id && p.source_kind == ProfileSourceKind::SbmPortal
                })
        };
        if check_quota {
            self.check_portal_quota(&profile_id).await?;
        }
        // Hold the permit across the spawned task, including cleanup of a late start.
        let permit = self.lifecycle.clone().lock_owned().await;
        let (op_id, start_args, handoff) = {
            let mut inner = self.inner.lock().unwrap();
            recompute_prerequisites(&mut inner);

            if inner.index.active_profile_id.as_ref() != Some(&profile_id) {
                return Err(AppError::new(
                    ErrorCode::RevisionConflict,
                    ErrorStage::Launch,
                    "当前配置已更新，请重新点击连接",
                ));
            }
            if inner
                .index
                .profiles
                .iter()
                .any(|p| p.id == profile_id && p.source_kind == ProfileSourceKind::SbmPortal)
            {
                if inner.index.profiles.iter().any(|p| {
                    p.id == profile_id
                        && p.preferred_profile_id.is_some()
                        && p.preferred_node.is_none()
                }) {
                    return Err(AppError::new(
                        ErrorCode::SelectorMemberMissing,
                        ErrorStage::Launch,
                        "首选节点已不在当前配置中，请重新选择节点",
                    ));
                }
                let session = self.ensure_portal_login(&inner, &profile_id)?;
                if let Some(block) = session.block() {
                    return Err(AppError::new(
                        ErrorCode::ValidationFailed,
                        ErrorStage::Launch,
                        block.message(),
                    ));
                }
            }
            let (op_id, started_new) = inner.coordinator.begin_connect(new_op, new_sid.clone())?;
            if !started_new {
                return Ok(op_id);
            }

            let args =
                match self.prepare_start_args(&mut inner, profile_id, expected_revision, new_sid) {
                    Ok(args) => args,
                    Err(err) => {
                        let mode = inner.preferences.proxy_mode;
                        inner.coordinator.mark_failed(Some(&op_id), false);
                        inner.last_error = Some(err.clone());
                        // Recording acquires the log lock and performs disk I/O.
                        drop(inner);
                        self.record_start_failure(mode, &err);
                        self.emit_snapshot();
                        return Err(err);
                    }
                };
            (op_id, args.0, args.1)
        };

        let service_ready = self.runtime.tun_service_installed_async().await;
        self.push_log(
            LogLevel::Info,
            match start_args.proxy_mode {
                ProxyMode::Tun if service_ready => {
                    "正在通过后台服务开启全局网卡（TUN）连接…"
                }
                ProxyMode::Tun if cfg!(windows) => {
                    "正在申请管理员权限并开启全局网卡（TUN）连接…"
                }
                ProxyMode::Tun => "正在开启全局网卡（TUN）连接…",
                ProxyMode::LocalProxy => "正在启动本地代理连接…",
            },
        );
        self.emit_snapshot();

        let svc = Arc::clone(self);
        let op_clone = op_id.clone();
        tokio::spawn(async move {
            let _permit = permit;
            svc.execute_connect_flow(op_clone, start_args, handoff).await;
        });

        Ok(op_id)
    }

    fn prepare_start_args(
        &self,
        inner: &mut AppInner,
        profile_id: String,
        expected_revision: u64,
        new_sid: String,
    ) -> Result<(StartSessionArgs, EphemeralHandoffFile), AppError> {
        let rec = inner
            .index
            .profiles
            .iter()
            .find(|p| p.id == profile_id)
            .cloned();
        let Some(rec) = rec else {
            return Err(AppError::new(
                ErrorCode::ProfileNotFound,
                ErrorStage::Launch,
                "找不到要连接的配置，请先重新导入或选择配置",
            ));
        };

        if rec.current_revision != expected_revision {
            return Err(AppError::new(
                ErrorCode::RevisionConflict,
                ErrorStage::Launch,
                "配置内容已更新，请重新确认后再连接",
            ));
        }

        let Some(rev_rec) = rec
            .revisions
            .iter()
            .find(|r| r.revision == expected_revision)
            .cloned()
        else {
            return Err(AppError::new(
                ErrorCode::ProfileNotFound,
                ErrorStage::Launch,
                "找不到对应的配置版本记录，请重新导入或同步配置",
            ));
        };

        if !rev_rec.rules_ready || !rev_rec.check_passed {
            return Err(AppError::new(
                ErrorCode::WhitelistBlocked,
                ErrorStage::Check,
                "当前配置尚未完成分流规则下载和可用性检查，请先刷新配置",
            ));
        }

        let raw_bytes = self.store.read_raw_config(&profile_id, expected_revision)?;

        let handoff = self
            .store
            .write_ephemeral_handoff_file(&format!("raw-{new_sid}.json"), &raw_bytes)?;
        let handoff_path = handoff.path().to_path_buf();

        let mut staged_rules = Vec::with_capacity(rev_rec.rule_hashes.len());
        for rh in &rev_rec.rule_hashes {
            let p = self.store.staged_rule_path(&rh.sha256);
            if !p.is_file() {
                return Err(AppError::new(
                    ErrorCode::RuleSetPartialFailure,
                    ErrorStage::RuleStage,
                    "缺少本地分流规则缓存，请点击刷新配置重新下载规则",
                ));
            }
            staged_rules.push(StagedRuleFile {
                tag: rh.tag.clone(),
                format: "binary".to_string(),
                staged_path: p.to_string_lossy().into_owned(),
                expected_sha256: rh.sha256.clone(),
                expected_size: rh.size_bytes,
            });
        }

        let manifest = current_manifest();
        let staged_zip = self.store.core_zip_staging_path(manifest.zip_name);
        let core_zip_source = if staged_zip.is_file() {
            Some(staged_zip)
        } else {
            self.find_bundled_core_zip(manifest)
        };
        let staged_core = core_zip_source.map(|zip_path| crate::runtime_trait::StagedCore {
            zip_path,
            sha256: manifest.zip_sha256.to_string(),
            version: manifest.version.to_string(),
            arch: manifest.arch.to_string(),
        });

        inner.running = saved_summary(inner, &rec);
        inner.running_servers = geo::servers(&raw_bytes);
        inner.last_error = None;
        let local_proxy_port = if inner.preferences.local_proxy_port < MIN_LOCAL_PROXY_PORT {
            DEFAULT_LOCAL_PROXY_PORT
        } else {
            inner.preferences.local_proxy_port
        };
        Ok((StartSessionArgs {
            session_id: new_sid,
            profile_id,
            revision: expected_revision,
            core_version: manifest.version.to_string(),
            raw_config_path: handoff_path,
            raw_config_sha256: rev_rec.raw_sha256.clone(),
            staged_rules,
            preferred_node: rec.preferred_node.clone(),
            proxy_mode: inner.preferences.proxy_mode,
            routing_mode: inner.preferences.local_proxy_routing_mode,
            ip_routing: inner.preferences.ip_routing.clone(),
            app_routing: inner.preferences.app_routing.clone(),
            local_proxy_port,
            auto_set_system_proxy: inner.preferences.auto_set_system_proxy,
            bypass_local_addresses: inner.preferences.bypass_local_addresses,
            trusted_rule_origin: portal_trusted_origin(
                rec.source_kind,
                rec.source_host.as_deref(),
                rec.source_is_http,
            ),
            test_no_tun: self.cfg.test_no_tun,
            staged_core,
        }, handoff))
    }

    async fn execute_connect_flow(
        self: &Arc<Self>,
        op_id: String,
        args: StartSessionArgs,
        handoff: EphemeralHandoffFile,
    ) {
        let sid = args.session_id.clone();
        let profile_id = args.profile_id.clone();
        let revision = args.revision;
        let mode = args.proxy_mode;
        let bypass = args.bypass_local_addresses;
        let ip_routing = args.ip_routing.clone();
        let app_routing = args.app_routing.clone();

        // Advance to AwaitingElevation only when Windows TUN mode needs interactive UAC elevation.
        if cfg!(windows)
            && args.proxy_mode == ProxyMode::Tun
            && !self.runtime.tun_service_installed_async().await
        {
            {
                let mut inner = self.inner.lock().unwrap();
                if inner.coordinator.advance_to_elevation(&op_id).is_err() {
                    drop(handoff);
                    return;
                }
            }
            self.emit_snapshot();
        }

        let svc = Arc::clone(self);
        let op = op_id.clone();
        let ready = Box::new(move || {
            let changed = {
                let mut inner = svc.inner.lock().unwrap();
                let changed = inner.coordinator.state().phase != ConnectionPhase::Starting;
                inner.coordinator.advance_to_starting(&op)?;
                changed
            };
            if changed {
                svc.emit_snapshot();
            }
            Ok(())
        });
        let start_res = self.runtime.start_session(args, ready).await;

        drop(handoff);

        match start_res {
            Ok(started) => {
                // Check whether operation was cancelled while waiting on UAC/start!
                let cancelled = {
                    let mut inner = self.inner.lock().unwrap();
                    inner.coordinator.mark_connected(&op_id, &sid).is_err()
                };
                if cancelled {
                    // Late start after user cancelled -> immediately stop kernel!
                    let result = self.runtime.stop_session(&sid, "cancelled").await;
                    let clean = result.as_ref().is_ok_and(|s| s.network_clean);
                    {
                        let mut inner = self.inner.lock().unwrap();
                        inner.clear_live();
                        inner.recovery_items = result
                            .map(|s| s.residual_items)
                            .unwrap_or_else(|_| vec![cleanup_error()]);
                        inner.coordinator.mark_cleanup_finished(clean);
                    }
                    self.push_log(
                        LogLevel::Warn,
                        if clean {
                            "已自动停止取消前的旧连接"
                        } else {
                            "取消连接后检测到网络未完全还原，请点击检查恢复"
                        },
                    );
                    self.emit_snapshot();
                    return;
                }

                let now = Utc::now().timestamp_millis();
                {
                    let mut inner = self.inner.lock().unwrap();
                    inner.active_group = Some(started.active_group.clone());
                    inner.active_node = Some(started.active_node.clone());
                    inner.active_proxy_mode = Some(started.proxy_mode);
                    inner.active_routing_mode = started.routing_mode;
                    inner.active_local_proxy_port = started.local_proxy_port;
                    inner.active_bypass_local_addresses =
                        (mode == ProxyMode::LocalProxy).then_some(bypass);
                    inner.active_ip_routing = Some(ip_routing);
                    inner.active_app_routing = Some(app_routing);
                    inner.system_proxy_active = started.system_proxy_active;
                    inner.control_api_healthy = true;
                    inner.reachability = if cfg!(target_os = "linux") {
                        ReachabilityState::Unchecked
                    } else {
                        ReachabilityState::Available
                    };
                    inner.connected_since_ms = Some(now);
                    inner.elapsed_secs = 0;
                    inner.traffic_history.clear();
                    inner.traffic_totals = Default::default();
                    inner.last_error = None;
                    // Only a ready tunnel can become a rollback target; avoid redundant SSD writes.
                    if inner
                        .index
                        .profiles
                        .iter()
                        .find(|p| p.id == profile_id)
                        .is_some_and(|p| p.last_good_revision != Some(revision))
                    {
                        let mut index = inner.index.clone();
                        if let Some(rec) = index.profiles.iter_mut().find(|p| p.id == profile_id) {
                            rec.last_good_revision = Some(revision);
                            match self.store.save_index(&index) {
                                Ok(()) => inner.index = index,
                                Err(e) => inner.last_error = Some(e),
                            }
                        }
                    }
                }

                if started.proxy_mode == ProxyMode::Tun
                    && started.stripped_fields.iter().any(|field| {
                        field.contains(chengliu_domain::TUN_IPV6_SKIPPED_NO_HOST_ROUTE_TAG)
                    })
                {
                    self.push_log(
                        LogLevel::Info,
                        "当前物理网络未检测到 IPv6 默认路由，TUN 已自动仅启用 IPv4 模式",
                    );
                }
                self.push_log(
                    LogLevel::Info,
                    match started.proxy_mode {
                        ProxyMode::Tun => "全局网卡（TUN）已连接，网络正常运行",
                        ProxyMode::LocalProxy => "本地代理已连接，网络正常运行",
                    },
                );
                self.emit_snapshot();

                // Spawn 1 Hz status & traffic poller for this session.
                let svc_poll = Arc::clone(self);
                let sid_poll = sid.clone();
                tokio::spawn(async move {
                    svc_poll.poll_active_session(sid_poll).await;
                });
            }
            Err(err) => {
                let is_elevation_denied = err.code == ErrorCode::ElevationDenied;
                let was_cancelled = {
                    let mut inner = self.inner.lock().unwrap();
                    inner.clear_live();
                    if inner.coordinator.state().active_operation_id.as_ref() != Some(&op_id) {
                        true
                    } else {
                        if is_elevation_denied {
                            // User cancelled UAC: return cleanly to Disconnected (01-product.md).
                            inner.coordinator.cancel(&op_id);
                            inner.last_error = Some(err.clone());
                        } else {
                            inner.coordinator.mark_failed(Some(&op_id), true);
                            inner.last_error = Some(err.clone());
                        }
                        false
                    }
                };
                if was_cancelled {
                    let stop_info = self
                        .runtime
                        .stop_session(&sid, "cancelled_failed_cleanup")
                        .await
                        .ok();
                    let mut residuals = merge_residuals(
                        &err.residual_items,
                        stop_info
                            .as_ref()
                            .map(|s| s.residual_items.as_slice())
                            .unwrap_or(&[]),
                    );
                    let clean = residuals.is_empty()
                        && stop_info.as_ref().is_some_and(|s| s.network_clean)
                        && !matches!(
                            err.code,
                            ErrorCode::IpcDisconnected | ErrorCode::RecoveryPending
                        );
                    if !clean {
                        if residuals.is_empty() {
                            residuals.push(fallback_cleanup_item(mode));
                        }
                        {
                            let mut inner = self.inner.lock().unwrap();
                            inner.recovery_items = residuals;
                            inner.coordinator.mark_recovery_pending(true);
                        }
                        self.push_log(LogLevel::Warn, "取消启动后检测到网络设置残留，请点击检查并恢复");
                        self.emit_snapshot();
                    }
                    return;
                }
                if is_elevation_denied {
                    self.push_log(LogLevel::Info, "已取消管理员授权，全局网卡（TUN）未启动");
                } else {
                    self.record_start_failure(mode, &err);
                }
                self.emit_snapshot();

                if !is_elevation_denied {
                    let stop_info = self
                        .runtime
                        .stop_session(&sid, "startup_failed_cleanup")
                        .await
                        .ok();
                    let mut residuals = merge_residuals(
                        &err.residual_items,
                        stop_info
                            .as_ref()
                            .map(|s| s.residual_items.as_slice())
                            .unwrap_or(&[]),
                    );
                    let clean = residuals.is_empty()
                        && stop_info.as_ref().is_some_and(|s| s.network_clean)
                        && !matches!(
                            err.code,
                            ErrorCode::IpcDisconnected | ErrorCode::RecoveryPending
                        );
                    if !clean && residuals.is_empty() {
                        residuals.push(fallback_cleanup_item(mode));
                    }
                    {
                        let mut inner = self.inner.lock().unwrap();
                        inner.recovery_items = residuals;
                        inner.coordinator.mark_cleanup_finished(clean);
                    }
                    self.emit_snapshot();
                }
            }
        }
    }
}

fn merge_residuals(primary: &[RecoveryItem], secondary: &[RecoveryItem]) -> Vec<RecoveryItem> {
    let mut merged: Vec<RecoveryItem> = primary.to_vec();
    for item in secondary {
        if !merged
            .iter()
            .any(|m| m.category == item.category && m.identifier == item.identifier)
        {
            merged.push(item.clone());
        }
    }
    merged
}
