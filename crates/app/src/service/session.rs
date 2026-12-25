use super::*;

#[derive(Debug, serde::Serialize)]
pub struct ProbeBatch {
    pub delays: Vec<Option<u32>>,
    pub countries: Vec<Option<&'static str>>,
}

impl AppService {
    pub async fn probe_nodes(
        &self,
        sid: String,
        members: Vec<String>,
    ) -> Result<ProbeBatch, AppError> {
        let validate = |inner: &AppInner| {
            let state = inner.coordinator.state();
            if state.phase != ConnectionPhase::Connected
                || state.active_session_id.as_ref() != Some(&sid)
                || !inner.control_api_healthy
            {
                return Err(AppError::new(
                    ErrorCode::OperationCancelled,
                    ErrorStage::ControlApi,
                    "请先连接成功后再测速",
                ));
            }
            let valid = inner.running.as_ref().is_some_and(|profile| {
                members.iter().all(|tag| {
                    profile.nodes.iter().any(|n| {
                        n.tag == *tag
                            && matches!(n.protocol.as_str(), "TUIC" | "VLESS" | "HYSTERIA2")
                    })
                })
            });
            if !valid || members.is_empty() || members.len() > chengliu_contract::PROBE_BATCH_LIMIT
            {
                return Err(AppError::new(
                    ErrorCode::SelectorMemberMissing,
                    ErrorStage::ControlApi,
                    "当前连接中没有这个节点，无法测速",
                ));
            }
            Ok(())
        };
        let servers: Vec<_> = {
            let inner = self.inner.lock().unwrap();
            validate(&inner)?;
            members
                .iter()
                .map(|tag| inner.running_servers.get(tag).cloned())
                .collect()
        };
        // Resolve in parallel with the kernel probe, preserving the request order.
        let (delays, countries) = tokio::join!(
            self.runtime.probe_nodes(&sid, members.clone()),
            futures_util::future::join_all(servers.into_iter().map(geo::lookup)),
        );
        let delays = delays?;
        validate(&self.inner.lock().unwrap())?;
        Ok(ProbeBatch { delays, countries })
    }

    // Translate the running revision's selection into the saved revision.
    fn remember_node(&self, inner: &mut AppInner, tag: &str) -> Result<(), AppError> {
        let Some(id) = inner.index.active_profile_id.as_ref() else {
            return Ok(());
        };
        let Some(saved) = inner.summaries.get(id) else {
            return Ok(());
        };
        let source = inner.running.as_ref().unwrap_or(saved);
        let Some(node) = source.nodes.iter().find(|node| node.tag == tag) else {
            return Ok(());
        };
        let identity = node.portal.as_ref().map(|n| n.profile_id.clone());
        if identity.is_none()
            && !saved
                .nodes
                .iter()
                .any(|n| n.tag == tag && n.portal.is_none())
        {
            return Ok(());
        }
        let mut index = inner.index.clone();
        let Some(record) = index.profiles.iter_mut().find(|r| &r.id == id) else {
            return Ok(());
        };
        if identity.is_some() && record.preferred_profile_id == identity
            || identity.is_none() && record.preferred_node.as_deref() == Some(tag)
        {
            return Ok(());
        }
        record.preferred_profile_id = identity;
        record.preferred_node = Some(tag.to_owned());
        profiles::remap_preference(record);
        self.store.save_index(&index)?;
        inner.index = index;
        Ok(())
    }

    pub async fn select_node(
        &self,
        session_id: Option<String>,
        group_tag: String,
        member_tag: String,
    ) -> Result<AppSnapshot, AppError> {
        let _permit = self.lifecycle.lock().await;
        let connected_sid = {
            let mut inner = self.inner.lock().unwrap();
            let active_pid = inner.index.active_profile_id.clone().ok_or_else(|| {
                AppError::new(
                    ErrorCode::ProfileNotFound,
                    ErrorStage::ControlApi,
                    "请先选择并启用一份配置",
                )
            })?;
            let state = inner.coordinator.state();
            if state.active_session_id != session_id
                || state.active_session_id.is_some() && state.phase != ConnectionPhase::Connected
            {
                return Err(AppError::new(
                    ErrorCode::OperationCancelled,
                    ErrorStage::ControlApi,
                    "连接状态已变化，请重新选择节点",
                ));
            }
            let analyzed = inner
                .running
                .as_ref()
                .or_else(|| inner.summaries.get(&active_pid))
                .ok_or_else(|| {
                    AppError::new(
                        ErrorCode::ProfileNotFound,
                        ErrorStage::ControlApi,
                        "当前配置不可用",
                    )
                })?;
            if !analyzed.nodes.iter().any(|n| n.tag == member_tag) {
                return Err(AppError::new(
                    ErrorCode::SelectorMemberMissing,
                    ErrorStage::ControlApi,
                    format!("当前配置中没有找到节点「{member_tag}」"),
                ));
            }

            if inner.coordinator.state().phase == ConnectionPhase::Connected {
                inner.control_epoch = inner.control_epoch.wrapping_add(1);
                inner.coordinator.state().active_session_id.clone()
            } else {
                self.remember_node(&mut inner, &member_tag)?;
                None
            }
        };

        if let Some(sid) = connected_sid {
            match self
                .runtime
                .select_node(&sid, &group_tag, &member_tag)
                .await
            {
                Ok(sel) => {
                    {
                        let mut inner = self.inner.lock().unwrap();
                        inner.control_epoch = inner.control_epoch.wrapping_add(1);
                        inner.active_node = Some(sel.active_node.clone());
                        if let Some(running) = inner.running.as_mut() {
                            running.preferred_node = Some(sel.active_node.clone());
                        }
                        if let Err(err) = self.remember_node(&mut inner, &sel.active_node) {
                            inner.last_error = Some(err);
                        }
                    }
                    self.push_log(LogLevel::Info, "已成功切换节点");
                    self.emit_snapshot();
                }
                Err(e) => {
                    // On failure, re-sync actual node from kernel so UI stays truthful (01-product.md & W02),
                    // skipping futile queries when the pipe is already gone or membership failed locally.
                    if !matches!(
                        e.code,
                        ErrorCode::IpcDisconnected
                            | ErrorCode::SelectorMemberMissing
                            | ErrorCode::OperationCancelled
                    ) {
                        if let Ok(status) = self.runtime.query_status(&sid).await {
                            let mut inner = self.inner.lock().unwrap();
                            inner.control_epoch = inner.control_epoch.wrapping_add(1);
                            if let Some(actual) = status.active_node {
                                inner.active_node = Some(actual);
                            }
                        }
                    }
                    self.push_log(LogLevel::Warn, Diagnostic::SwitchFailure(e.code));
                    self.emit_snapshot();
                    return Err(e);
                }
            }
        } else {
            self.push_log(LogLevel::Info, "已记住首选节点，下次连接时自动使用");
            self.emit_snapshot();
        }

        Ok(self.get_snapshot())
    }

    pub async fn set_routing_mode(
        &self,
        mode: LocalProxyRoutingMode,
    ) -> Result<AppSnapshot, AppError> {
        let _permit = self.lifecycle.lock().await;
        let connected_sid = {
            let mut inner = self.inner.lock().unwrap();
            let state = inner.coordinator.state();
            match state.phase {
                ConnectionPhase::Connected => {
                    if inner.active_proxy_mode != Some(ProxyMode::LocalProxy) {
                        return Err(AppError::new(
                            ErrorCode::ValidationFailed,
                            ErrorStage::ControlApi,
                            "当前正在使用全局网卡（TUN）模式，规则/全局快速切换仅在本地代理模式下可用",
                        ));
                    }
                    let sid = state.active_session_id.clone();
                    inner.control_epoch = inner.control_epoch.wrapping_add(1);
                    sid
                }
                ConnectionPhase::ControlApiLost => {
                    return Err(AppError::new(
                        ErrorCode::ControlApiLost,
                        ErrorStage::ControlApi,
                        "与代理核心暂时失去联系，请先点击「重新同步」后再切换分流模式",
                    ));
                }
                ConnectionPhase::Preparing
                | ConnectionPhase::AwaitingElevation
                | ConnectionPhase::Starting
                | ConnectionPhase::Disconnecting => {
                    return Err(lifecycle_busy());
                }
                _ => {
                    if inner.preferences.local_proxy_routing_mode != mode {
                        let mut prefs = inner.preferences.clone();
                        prefs.local_proxy_routing_mode = mode;
                        self.store.save_preferences(&prefs)?;
                        inner.preferences = prefs;
                    }
                    None
                }
            }
        };

        if let Some(sid) = connected_sid {
            match self.runtime.set_routing_mode(&sid, mode).await {
                Ok(confirmed) => {
                    {
                        let mut inner = self.inner.lock().unwrap();
                        inner.control_epoch = inner.control_epoch.wrapping_add(1);
                        inner.active_routing_mode = Some(confirmed);
                        if inner.preferences.local_proxy_routing_mode != confirmed {
                            let mut prefs = inner.preferences.clone();
                            prefs.local_proxy_routing_mode = confirmed;
                            match self.store.save_preferences(&prefs) {
                                Ok(()) => inner.preferences = prefs,
                                Err(e) => inner.last_error = Some(e),
                            }
                        }
                    }
                    self.push_log(LogLevel::Info, Diagnostic::RoutingModeChanged(confirmed));
                    self.emit_snapshot();
                }
                Err(e) => {
                    if let Ok(status) = self.runtime.query_status(&sid).await {
                        let mut inner = self.inner.lock().unwrap();
                        if let Some(actual) = status.routing_mode {
                            inner.active_routing_mode = Some(actual);
                        }
                    }
                    self.push_log(LogLevel::Warn, Diagnostic::RoutingModeFailure(e.code));
                    self.emit_snapshot();
                    return Err(e);
                }
            }
        } else {
            self.push_log(
                LogLevel::Info,
                match mode {
                    LocalProxyRoutingMode::Rule => "已设为规则模式（国内直连，海外走代理），下次连接生效",
                    LocalProxyRoutingMode::Global => "已设为全局模式（全部流量走代理），下次连接生效",
                    LocalProxyRoutingMode::Direct => "已设为直连模式（本地代理流量全部直连），下次连接生效",
                },
            );
            self.emit_snapshot();
        }

        Ok(self.get_snapshot())
    }

    pub async fn set_system_proxy(&self, enabled: bool) -> Result<AppSnapshot, AppError> {
        let _permit = self.lifecycle.lock().await;
        let connected_sid = {
            let mut inner = self.inner.lock().unwrap();
            let state = inner.coordinator.state();
            match state.phase {
                ConnectionPhase::Connected => {
                    if inner.active_proxy_mode != Some(ProxyMode::LocalProxy) {
                        return Err(AppError::new(
                            ErrorCode::ValidationFailed,
                            ErrorStage::ControlApi,
                            "当前正在使用全局网卡（TUN）模式，已自动接管全机流量，无需开启系统代理",
                        ));
                    }
                    let sid = state.active_session_id.clone();
                    inner.control_epoch = inner.control_epoch.wrapping_add(1);
                    sid
                }
                ConnectionPhase::ControlApiLost => {
                    return Err(AppError::new(
                        ErrorCode::ControlApiLost,
                        ErrorStage::ControlApi,
                        "与代理核心暂时失去联系，请先点击「重新同步」后再调整系统代理",
                    ));
                }
                ConnectionPhase::Preparing
                | ConnectionPhase::AwaitingElevation
                | ConnectionPhase::Starting
                | ConnectionPhase::Disconnecting => {
                    return Err(lifecycle_busy());
                }
                _ => {
                    if inner.preferences.auto_set_system_proxy != enabled {
                        let mut prefs = inner.preferences.clone();
                        prefs.auto_set_system_proxy = enabled;
                        self.store.save_preferences(&prefs)?;
                        inner.preferences = prefs;
                    }
                    None
                }
            }
        };

        if let Some(sid) = connected_sid {
            match self.runtime.set_system_proxy(&sid, enabled).await {
                Ok(actual) => {
                    {
                        let mut inner = self.inner.lock().unwrap();
                        inner.control_epoch = inner.control_epoch.wrapping_add(1);
                        inner.system_proxy_active = actual;
                        if inner.preferences.auto_set_system_proxy != actual {
                            let mut prefs = inner.preferences.clone();
                            prefs.auto_set_system_proxy = actual;
                            match self.store.save_preferences(&prefs) {
                                Ok(()) => inner.preferences = prefs,
                                Err(e) => inner.last_error = Some(e),
                            }
                        }
                    }
                    self.push_log(
                        LogLevel::Info,
                        if actual {
                            "已开启 Windows 系统代理"
                        } else {
                            "已关闭 Windows 系统代理并还原原设置"
                        },
                    );
                    self.emit_snapshot();
                }
                Err(e) => {
                    if let Ok(status) = self.runtime.query_status(&sid).await {
                        let mut inner = self.inner.lock().unwrap();
                        inner.system_proxy_active = status.system_proxy_active;
                    }
                    self.push_log(LogLevel::Warn, Diagnostic::SystemProxyFailure(e.code));
                    self.emit_snapshot();
                    return Err(e);
                }
            }
        } else {
            self.push_log(
                LogLevel::Info,
                if enabled {
                    "已开启：使用本地代理时自动打开 Windows 系统代理"
                } else {
                    "已关闭：使用本地代理时不自动修改 Windows 系统代理"
                },
            );
            self.emit_snapshot();
        }

        Ok(self.get_snapshot())
    }

    pub async fn disconnect(&self, session_id: Option<String>) -> Result<AppSnapshot, AppError> {
        let _permit = self.lifecycle.lock().await;
        self.disconnect_locked(session_id).await
    }

    // Logout keeps the lifecycle permit until the active profile is unpublished.
    pub(super) async fn disconnect_locked(
        &self,
        session_id: Option<String>,
    ) -> Result<AppSnapshot, AppError> {
        let (target_sid, was_local_proxy) = {
            let mut inner = self.inner.lock().unwrap();
            let current = inner.coordinator.state().active_session_id.clone();
            let sid = match (session_id, current) {
                (Some(req), Some(cur)) if req == cur => cur,
                (Some(_), _) => {
                    // Stale session disconnect is an idempotent no-op!
                    return Ok(build_snapshot(&inner));
                }
                (None, Some(cur)) => cur,
                (None, None) => {
                    return Ok(build_snapshot(&inner));
                }
            };
            if !inner.coordinator.begin_disconnect(&sid)? {
                return Ok(build_snapshot(&inner));
            }
            (sid, inner.active_proxy_mode == Some(ProxyMode::LocalProxy))
        };

        self.emit_snapshot();

        let stop_res = self
            .runtime
            .stop_session(&target_sid, "user_disconnect")
            .await;

        let (network_clean, residuals, graceful) = match stop_res {
            Ok(info) => (info.network_clean, info.residual_items, info.graceful),
            Err(_) => (
                false,
                vec![RecoveryItem {
                    category: if was_local_proxy {
                        "system_proxy"
                    } else {
                        "network"
                    }
                    .to_string(),
                    identifier: "disconnect".to_string(),
                    description: if was_local_proxy {
                        "断开时与后台助手通信异常，请检查 Windows 系统代理是否已关闭"
                    } else {
                        "断开时与后台助手通信异常，请检查虚拟网卡、路由和 DNS 是否已恢复"
                    }
                    .to_string(),
                    owned_by_session: true,
                    modified_externally: false,
                }],
                false,
            ),
        };

        let now = Utc::now().timestamp_millis();
        {
            let mut inner = self.inner.lock().unwrap();
            inner.clear_live();
            inner.recovery_items = residuals;
            inner.recovery_checked_at_ms = Some(now);
            inner
                .coordinator
                .finish_disconnect(&target_sid, network_clean);
            recompute_prerequisites(&mut inner);
        }

        if network_clean {
            self.push_log(
                LogLevel::Info,
                match (was_local_proxy, graceful) {
                    (true, true) => "已断开本地代理，Windows 系统代理已恢复",
                    (true, false) => "已强制停止本地代理，Windows 系统代理已恢复",
                    (false, true) => "已断开全局网卡（TUN），网络设置已恢复正常",
                    (false, false) => "已强制停止代理核心，网络设置已恢复正常",
                },
            );
        } else {
            self.push_log(
                LogLevel::Warn,
                "断开后检测到网络设置尚未完全还原，请点击查看并修复",
            );
        }

        self.emit_snapshot();
        Ok(self.get_snapshot())
    }

    pub async fn cancel_operation(&self, operation_id: String) -> Result<AppSnapshot, AppError> {
        let cancelled = {
            let mut inner = self.inner.lock().unwrap();
            let result = inner.coordinator.cancel(&operation_id);
            if result {
                inner.clear_live();
            }
            result
        };
        if cancelled {
            let _permit = self.lifecycle.lock().await;
            self.push_log(LogLevel::Info, "已取消本次连接");
            self.emit_snapshot();
        }
        Ok(self.get_snapshot())
    }

    pub async fn resync_session(&self) -> Result<AppSnapshot, AppError> {
        let _permit = self.lifecycle.lock().await;
        let sid = {
            let mut inner = self.inner.lock().unwrap();
            inner.control_epoch = inner.control_epoch.wrapping_add(1);
            inner.coordinator.state().active_session_id.clone()
        };
        let Some(sid) = sid else {
            return Ok(self.get_snapshot());
        };
        let status = self.runtime.query_status(&sid).await?;
        {
            let mut inner = self.inner.lock().unwrap();
            inner.control_epoch = inner.control_epoch.wrapping_add(1);
            if status.alive && status.control_api_healthy && status.network_healthy {
                inner.coordinator.mark_control_api_recovered(&sid);
                inner.control_api_healthy = true;
                inner.reachability = ReachabilityState::Available;
                if let Some(node) = status.active_node {
                    inner.active_node = Some(node);
                }
                if let Some(mode) = status.routing_mode {
                    inner.active_routing_mode = Some(mode);
                }
                inner.system_proxy_active = status.system_proxy_active;
            } else if status.alive {
                inner.coordinator.mark_control_api_lost(&sid);
                inner.control_api_healthy = false;
                inner.reachability = ReachabilityState::Unreachable;
            }
        }
        self.emit_snapshot();
        Ok(self.get_snapshot())
    }

    pub async fn recheck_recovery(&self) -> Result<AppSnapshot, AppError> {
        self.recovery(false).await
    }
    pub async fn inspect_recovery(&self) -> Result<AppSnapshot, AppError> {
        self.recovery(true).await
    }
    async fn recovery(&self, passive: bool) -> Result<AppSnapshot, AppError> {
        let _permit = self.lifecycle.lock().await;
        let allow_elevation = {
            let inner = self.inner.lock().unwrap();
            if inner.coordinator.state().active_session_id.is_some() {
                return Ok(build_snapshot(&inner));
            }
            inner.recovery_items.iter().any(|item| {
                matches!(
                    item.category.as_str(),
                    "tun_ledger" | "adapter" | "route" | "dns" | "network" | "process"
                )
            })
        };
        let (pending, checked_at_ms, items) = if passive {
            self.runtime.check_recovery().await?
        } else {
            self.runtime.verify_recovery(allow_elevation).await?
        };
        let service_installed = self.runtime.tun_service_installed_async().await;
        {
            let mut inner = self.inner.lock().unwrap();
            inner.capabilities.tun_service_installed = service_installed;
            inner.recovery_items = items;
            inner.recovery_checked_at_ms = Some(checked_at_ms);
            inner.coordinator.mark_recovery_pending(pending);
            recompute_prerequisites(&mut inner);
        }
        self.push_log(
            if pending {
                LogLevel::Warn
            } else {
                LogLevel::Info
            },
            if pending {
                "网络检查仍发现未还原的设置，请点击查看详情"
            } else {
                "网络检查通过，所有代理和网卡设置已恢复正常"
            },
        );
        self.emit_snapshot();
        Ok(self.get_snapshot())
    }
}
