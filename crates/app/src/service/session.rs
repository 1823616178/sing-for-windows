use super::*;

impl AppService {
    pub async fn probe_nodes(
        &self,
        sid: String,
        members: Vec<String>,
    ) -> Result<Vec<Option<u32>>, AppError> {
        let validate = || {
            let inner = self.inner.lock().unwrap();
            let state = inner.coordinator.state();
            if state.phase != ConnectionPhase::Connected
                || state.active_session_id.as_ref() != Some(&sid)
                || !inner.control_api_healthy
            {
                return Err(AppError::new(
                    ErrorCode::OperationCancelled,
                    ErrorStage::ControlApi,
                    "请在连接正常时测试节点",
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
                    "当前连接不包含此测试节点",
                ));
            }
            Ok(())
        };
        validate()?;
        let results = self.runtime.probe_nodes(&sid, members.clone()).await?;
        validate()?;
        Ok(results)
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
                    "当前没有活动配置",
                )
            })?;
            let state = inner.coordinator.state();
            if state.active_session_id != session_id
                || state.active_session_id.is_some() && state.phase != ConnectionPhase::Connected
            {
                return Err(AppError::new(
                    ErrorCode::OperationCancelled,
                    ErrorStage::ControlApi,
                    "会话已变化，请重新选择",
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
                    format!("目标节点「{member_tag}」不在当前选择组中"),
                ));
            }

            if inner.coordinator.state().phase == ConnectionPhase::Connected {
                inner.coordinator.state().active_session_id.clone()
            } else {
                if inner
                    .index
                    .profiles
                    .iter()
                    .find(|p| p.id == active_pid)
                    .is_some_and(|p| p.preferred_node.as_deref() != Some(member_tag.as_str()))
                {
                    let mut index = inner.index.clone();
                    if let Some(r) = index.profiles.iter_mut().find(|p| p.id == active_pid) {
                        r.preferred_node = Some(member_tag.clone());
                        self.store.save_index(&index)?;
                        inner.index = index;
                    }
                }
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
                        inner.active_node = Some(sel.active_node.clone());
                        if let Some(running) = inner.running.as_mut() {
                            running.preferred_node = Some(sel.active_node.clone());
                        }
                        if let Some(active_pid) =
                            inner.index.active_profile_id.clone().filter(|id| {
                                inner.summaries.get(id).is_some_and(|p| {
                                    p.nodes.iter().any(|n| n.tag == sel.active_node)
                                })
                            })
                        {
                            if inner
                                .index
                                .profiles
                                .iter()
                                .find(|p| p.id == active_pid)
                                .is_some_and(|p| {
                                    p.preferred_node.as_deref() != Some(sel.active_node.as_str())
                                })
                            {
                                let mut index = inner.index.clone();
                                if let Some(r) =
                                    index.profiles.iter_mut().find(|p| p.id == active_pid)
                                {
                                    r.preferred_node = Some(sel.active_node.clone());
                                    match self.store.save_index(&index) {
                                        Ok(()) => inner.index = index,
                                        Err(e) => inner.last_error = Some(e),
                                    }
                                }
                            }
                        }
                    }
                    self.push_log(LogLevel::Info, "节点已切换并回读核实");
                    self.emit_snapshot();
                }
                Err(e) => {
                    // On failure, re-sync actual node from kernel so UI stays truthful (01-product.md & W02).
                    if let Ok(status) = self.runtime.query_status(&sid).await {
                        let mut inner = self.inner.lock().unwrap();
                        if let Some(actual) = status.active_node {
                            inner.active_node = Some(actual);
                        }
                    }
                    self.push_log(LogLevel::Warn, Diagnostic::SwitchFailure(e.code));
                    self.emit_snapshot();
                    return Err(e);
                }
            }
        } else {
            self.push_log(LogLevel::Info, "已保存首选节点，下次连接时生效");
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
                            "当前处于 TUN 模式，本地代理分流模式仅在本地代理模式下实时生效",
                        ));
                    }
                    state.active_session_id.clone()
                }
                ConnectionPhase::ControlApiLost => {
                    return Err(AppError::new(
                        ErrorCode::ControlApiLost,
                        ErrorStage::ControlApi,
                        "控制接口失联，请先重新同步后再切换分流模式",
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
                    LocalProxyRoutingMode::Rule => "已保存规则模式偏好，下次本地代理启动时生效",
                    LocalProxyRoutingMode::Global => "已保存全局模式偏好，下次本地代理启动时生效",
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
                            "当前处于 TUN 模式，无需单独设置 Windows 系统代理",
                        ));
                    }
                    state.active_session_id.clone()
                }
                ConnectionPhase::ControlApiLost => {
                    return Err(AppError::new(
                        ErrorCode::ControlApiLost,
                        ErrorStage::ControlApi,
                        "控制接口失联，请先重新同步后再操作系统代理",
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
                            "已关闭并恢复 Windows 系统代理"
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
                    "已启用启动本地代理时自动设置 Windows 系统代理"
                } else {
                    "已关闭启动本地代理时自动设置 Windows 系统代理"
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
                        "断开时本地代理助手控制通道异常，请核对 Windows 系统代理状态"
                    } else {
                        "断开时助手控制通道异常，请核对虚拟网卡、路由与 DNS 状态"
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
                    (true, true) => "已断开本地代理，系统代理已核查恢复",
                    (true, false) => "已强制停止本地代理内核，系统代理已核查恢复",
                    (false, true) => "已断开连接，本机虚拟网卡与路由已核查恢复",
                    (false, false) => "已强制停止内核，本机网络状态已核查恢复",
                },
            );
        } else {
            self.push_log(
                LogLevel::Warn,
                "断开后检测到网络设置残留，已进入恢复待确认状态",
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
            self.push_log(LogLevel::Info, "已取消本次启动请求");
            self.emit_snapshot();
        }
        Ok(self.get_snapshot())
    }

    pub async fn resync_session(&self) -> Result<AppSnapshot, AppError> {
        let _permit = self.lifecycle.lock().await;
        let sid = {
            let inner = self.inner.lock().unwrap();
            inner.coordinator.state().active_session_id.clone()
        };
        let Some(sid) = sid else {
            return Ok(self.get_snapshot());
        };
        let status = self.runtime.query_status(&sid).await?;
        {
            let mut inner = self.inner.lock().unwrap();
            if status.alive && status.control_api_healthy && status.network_healthy {
                inner.coordinator.mark_control_api_recovered(&sid);
                inner.control_api_healthy = true;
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
            inner.tun_service_installed = service_installed;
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
                "恢复检查仍发现未清理项，请查看详情"
            } else {
                "恢复检查通过，未发现会话残留"
            },
        );
        self.emit_snapshot();
        Ok(self.get_snapshot())
    }
}
