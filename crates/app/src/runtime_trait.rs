use async_trait::async_trait;
#[cfg(windows)]
use chengliu_contract::{HelperRequest, HelperResponse};
use chengliu_contract::{
    AppError, ErrorCode, ErrorStage, KernelErrorKind, LocalProxyRoutingMode, PlatformCapabilities,
    ProxyMode, RecoveryItem, StagedRuleFile, WindowsAppEntry,
};
#[cfg(windows)]
use chengliu_core_dist::run_kernel_check;
#[cfg(windows)]
use chengliu_storage::ProfileStore;
#[cfg(windows)]
use chengliu_windows_runtime::{
    is_tun_service_available, launch_helper_with_privilege, try_connect_tun_service,
    HelperLaunchMode, LaunchedHelper,
};
use chrono::Utc;
use std::path::{Path, PathBuf};
#[cfg(windows)]
use std::sync::atomic::{AtomicUsize, Ordering};
#[cfg(windows)]
use std::sync::Arc;
use std::sync::Mutex;

#[derive(Debug, Clone)]
pub struct StartSessionArgs {
    pub session_id: String,
    pub profile_id: String,
    pub revision: u64,
    pub core_version: String,
    pub raw_config_path: PathBuf,
    pub raw_config_sha256: String,
    pub staged_rules: Vec<StagedRuleFile>,
    pub preferred_node: Option<String>,
    pub proxy_mode: ProxyMode,
    pub routing_mode: LocalProxyRoutingMode,
    pub ip_routing: chengliu_contract::IpRouting,
    pub app_routing: chengliu_contract::AppRouting,
    pub local_proxy_port: u16,
    pub auto_set_system_proxy: bool,
    pub bypass_local_addresses: bool,
    pub trusted_rule_origin: Option<String>,
    pub test_no_tun: bool,
    pub staged_core: Option<StagedCore>,
}

#[derive(Debug, Clone)]
pub struct StagedCore {
    pub zip_path: PathBuf,
    pub sha256: String,
    pub version: String,
    pub arch: String,
}

/// Called after IPC authentication and before each startup request.
/// A cancelled operation must never proceed to installation or retry.
pub type StartGate = Box<dyn Fn() -> Result<(), AppError> + Send + Sync>;

#[derive(Debug, Clone)]
pub struct StartedSessionInfo {
    pub session_id: String,
    pub kernel_pid: u32,
    pub active_group: String,
    pub active_node: String,
    pub members: Vec<String>,
    pub adapter_name: Option<String>,
    pub proxy_mode: ProxyMode,
    pub routing_mode: Option<LocalProxyRoutingMode>,
    pub local_proxy_port: Option<u16>,
    pub system_proxy_active: bool,
    pub stripped_fields: Vec<String>,
}

#[derive(Debug, Clone)]
pub struct SelectNodeInfo {
    pub group_tag: String,
    pub active_node: String,
    pub members: Vec<String>,
}

#[derive(Debug, Clone)]
pub struct SessionStatusInfo {
    pub alive: bool,
    pub control_api_healthy: bool,
    pub network_healthy: bool,
    pub active_group: Option<String>,
    pub active_node: Option<String>,
    pub members: Vec<String>,
    pub routing_mode: Option<LocalProxyRoutingMode>,
    pub system_proxy_active: bool,
    pub traffic_observed_at_ms: Option<i64>,
    pub earlier_traffic: Vec<chengliu_contract::TrafficPoint>,
    pub download_bps: Option<u64>,
    pub upload_bps: Option<u64>,
    pub elapsed_secs: u64,
    pub recent_logs: Vec<String>,
    pub recent_log_lines: Vec<String>,
    pub dropped_log_lines: u64,
    pub recent_error_kinds: Vec<KernelErrorKind>,
    pub exit_code: Option<u32>,
}

#[derive(Debug, Clone)]
pub struct StopSessionInfo {
    pub graceful: bool,
    pub network_clean: bool,
    pub residual_items: Vec<RecoveryItem>,
}

/// Platform runtime abstraction injected into `AppService` so Windows UAC/Helper IPC
/// and offline fake-kernel tests share the exact same application logic.
#[async_trait]
pub trait KernelRuntime: Send + Sync {
    async fn check_config(
        &self,
        exe_path: &Path,
        runtime_config_path: &Path,
    ) -> Result<(), AppError>;

    async fn start_session(
        &self,
        args: StartSessionArgs,
        ready: StartGate,
    ) -> Result<StartedSessionInfo, AppError>;

    async fn select_node(
        &self,
        session_id: &str,
        group_tag: &str,
        member_tag: &str,
    ) -> Result<SelectNodeInfo, AppError>;

    async fn set_routing_mode(
        &self,
        session_id: &str,
        mode: LocalProxyRoutingMode,
    ) -> Result<LocalProxyRoutingMode, AppError>;

    async fn set_system_proxy(&self, session_id: &str, enabled: bool) -> Result<bool, AppError>;

    async fn probe_nodes(
        &self,
        _sid: &str,
        _members: Vec<String>,
    ) -> Result<Vec<Option<u32>>, AppError> {
        Err(stale_session())
    }
    async fn query_status(&self, session_id: &str) -> Result<SessionStatusInfo, AppError>;
    async fn poll_status(&self, session_id: &str) -> Result<SessionStatusInfo, AppError> {
        self.query_status(session_id).await
    }

    async fn stop_session(
        &self,
        session_id: &str,
        reason: &str,
    ) -> Result<StopSessionInfo, AppError>;

    async fn check_recovery(&self) -> Result<(bool, i64, Vec<RecoveryItem>), AppError>;
    async fn verify_recovery(
        &self,
        _allow_elevation: bool,
    ) -> Result<(bool, i64, Vec<RecoveryItem>), AppError> {
        self.check_recovery().await
    }

    /// Returns true when the MSI-installed on-demand restricted Windows TUN service
    /// is verified and ready to manage TUN sessions without per-connect UAC prompts.
    fn tun_service_installed(&self) -> bool {
        false
    }

    /// Async variant that keeps the blocking probe off the runtime worker threads.
    async fn tun_service_installed_async(&self) -> bool {
        self.tun_service_installed()
    }

    /// Best-effort purge of per-profile caches in the protected helper root without
    /// triggering UAC elevation.
    async fn purge_protected_caches(&self, _profile_ids: &[String]) {}

    /// Capabilities advertised by this platform runtime to the snapshot.
    fn platform_capabilities(&self) -> PlatformCapabilities {
        #[cfg(windows)]
        {
            PlatformCapabilities {
                tun_service_installed: self.tun_service_installed(),
                ..PlatformCapabilities::windows_desktop()
            }
        }
        #[cfg(not(windows))]
        {
            PlatformCapabilities::linux_tui(false)
        }
    }

    /// Optional local application/process discovery for Per-App routing pickers.
    async fn list_local_apps(&self) -> Result<Vec<WindowsAppEntry>, AppError> {
        Ok(Vec::new())
    }
}

#[cfg(windows)]
struct PriorityGuard(Arc<AtomicUsize>);

#[cfg(windows)]
impl PriorityGuard {
    fn acquire(counter: &Arc<AtomicUsize>) -> Self {
        counter.fetch_add(1, Ordering::AcqRel);
        Self(Arc::clone(counter))
    }
}

#[cfg(windows)]
impl Drop for PriorityGuard {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}

/// Production Windows runtime managing the short-lived elevated helper over a restricted Named Pipe.
#[cfg(windows)]
pub struct WindowsKernelRuntime {
    mode: HelperLaunchMode,
    store: ProfileStore,
    active_helper: Arc<Mutex<Option<LaunchedHelper>>>,
    priority_waiters: Arc<AtomicUsize>,
}

#[cfg(windows)]
impl WindowsKernelRuntime {
    pub fn new(mode: HelperLaunchMode, store: ProfileStore) -> Self {
        Self {
            mode,
            store,
            active_helper: Default::default(),
            priority_waiters: Default::default(),
        }
    }

    async fn status(
        &self,
        session_id: &str,
        req: HelperRequest,
        priority: bool,
    ) -> Result<SessionStatusInfo, AppError> {
        let resp = self.send_on_active(session_id, req, priority).await?;
        match resp {
            HelperResponse::StatusReport {
                alive,
                control_api_healthy,
                network_healthy,
                active_group,
                active_node,
                members,
                routing_mode,
                system_proxy_active,
                traffic_observed_at_ms,
                earlier_traffic,
                download_bps,
                upload_bps,
                elapsed_secs,
                recent_logs,
                recent_log_lines,
                dropped_log_lines,
                recent_error_kinds,
                exit_code,
                ..
            } => Ok(SessionStatusInfo {
                alive,
                control_api_healthy,
                network_healthy,
                active_group,
                active_node,
                members,
                routing_mode,
                system_proxy_active,
                traffic_observed_at_ms,
                earlier_traffic,
                download_bps,
                upload_bps,
                elapsed_secs,
                recent_logs,
                recent_log_lines,
                dropped_log_lines,
                recent_error_kinds,
                exit_code,
            }),
            HelperResponse::Error { error } => Err(error),
            _ => Err(AppError::new(
                ErrorCode::ControlApiLost,
                ErrorStage::ControlApi,
                "状态查询收到非预期响应",
            )),
        }
    }

    async fn send_on_active(
        &self,
        sid: &str,
        req: HelperRequest,
        priority: bool,
    ) -> Result<HelperResponse, AppError> {
        let active = self.active_helper.clone();
        let waiters = self.priority_waiters.clone();
        let sid = sid.to_owned();
        let is_poll = matches!(req, HelperRequest::PollStatus { .. });
        let yielded_err = move || {
            if is_poll {
                AppError::new(
                    ErrorCode::Busy,
                    ErrorStage::ControlApi,
                    "控制命令优先执行，跳过本轮心跳查询",
                )
            } else {
                AppError::new(
                    ErrorCode::OperationCancelled,
                    ErrorStage::ControlApi,
                    "正在执行节点切换或连接操作，已暂停本批测速",
                )
            }
        };
        if !priority && waiters.load(Ordering::Acquire) > 0 {
            return Err(yielded_err());
        }
        let guard = priority.then(|| PriorityGuard::acquire(&waiters));
        tokio::task::spawn_blocking(move || {
            let _priority = guard;
            let mut slot = active.lock().unwrap();
            if !priority && waiters.load(Ordering::Acquire) > 0 {
                return Err(yielded_err());
            }
            let helper = slot
                .as_mut()
                .filter(|h| h.session_id == sid)
                .ok_or_else(stale_session)?;
            helper.client.send_request(&req)
        })
        .await
        .map_err(|_| stale_session())?
    }
}

#[cfg(windows)]
fn tun_recovery_item() -> RecoveryItem {
    RecoveryItem {
        category: "tun_ledger".to_string(),
        identifier: "recovery.json".to_string(),
        description: "检测到上次 TUN 会话异常退出残留记录，请核对网卡与路由状态".to_string(),
        owned_by_session: true,
        modified_externally: false,
    }
}

fn stale_session() -> AppError {
    AppError::new(
        ErrorCode::OperationCancelled,
        ErrorStage::ControlApi,
        "助手会话已结束或已变更",
    )
}

#[cfg(windows)]
fn start_on_same_helper(
    request: &HelperRequest,
    staged: Option<StagedCore>,
    ready: StartGate,
    mut send: impl FnMut(&HelperRequest) -> Result<HelperResponse, AppError>,
) -> Result<HelperResponse, AppError> {
    ready()?;
    let first = send(request)?;
    if !matches!(&first, HelperResponse::Error { error } if error.code == ErrorCode::CoreMissing) {
        return Ok(first);
    }
    let Some(core) = staged else { return Ok(first) };
    ready()?;
    match send(&HelperRequest::InstallCore {
        zip_path: core.zip_path.to_string_lossy().into_owned(),
        expected_zip_sha256: core.sha256,
        expected_version: core.version,
        expected_arch: core.arch,
    })? {
        HelperResponse::CoreInstalled { .. } => {
            ready()?;
            send(request)
        }
        HelperResponse::Error { error } => Err(error),
        _ => Err(AppError::new(
            ErrorCode::CoreIntegrityFailed,
            ErrorStage::Core,
            "助手返回了非预期的内核安装响应",
        )),
    }
}

#[cfg(windows)]
#[async_trait]
impl KernelRuntime for WindowsKernelRuntime {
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
        let mode = self.mode.clone();
        let store = self.store.clone();
        let sid = args.session_id.clone();
        let elevate = args.proxy_mode == ProxyMode::Tun;

        let (launched, resp) = tokio::task::spawn_blocking(move || {
            let mut launched = launch_helper_with_privilege(&mode, &store, &sid, elevate)?;
            let req = HelperRequest::StartSession {
                session_id: args.session_id,
                profile_id: args.profile_id,
                revision: args.revision,
                core_version: args.core_version,
                raw_config_path: args.raw_config_path.to_string_lossy().into_owned(),
                raw_config_sha256: args.raw_config_sha256,
                staged_rules: args.staged_rules,
                preferred_node: args.preferred_node,
                proxy_mode: args.proxy_mode,
                routing_mode: args.routing_mode,
                ip_routing: args.ip_routing,
                app_routing: args.app_routing,
                local_proxy_port: args.local_proxy_port,
                auto_set_system_proxy: args.auto_set_system_proxy,
                bypass_local_addresses: args.bypass_local_addresses,
                trusted_rule_origin: args.trusted_rule_origin,
                test_no_tun: args.test_no_tun,
            };
            let resp = start_on_same_helper(&req, args.staged_core, ready, |request| {
                launched.client.send_request(request)
            })?;
            Ok::<_, AppError>((launched, resp))
        })
        .await
        .map_err(|_| {
            AppError::new(
                ErrorCode::Internal,
                ErrorStage::Launch,
                "启动会话任务意外中断",
            )
        })??;

        match resp {
            HelperResponse::SessionStarted {
                session_id,
                kernel_pid,
                active_group,
                active_node,
                members,
                adapter_name,
                proxy_mode,
                routing_mode,
                local_proxy_port,
                system_proxy_active,
                stripped_fields,
            } => {
                let orphaned = {
                    let mut slot = self.active_helper.lock().unwrap();
                    if slot.is_some() || launched.session_id != session_id {
                        Some(launched)
                    } else {
                        *slot = Some(launched);
                        None
                    }
                };
                if let Some(mut orphaned) = orphaned {
                    // Best-effort explicit stop on the orphaned helper before returning stale error.
                    let sid_stop = session_id;
                    let _ = tokio::task::spawn_blocking(move || {
                        let _ = orphaned.client.send_request(&HelperRequest::StopSession {
                            session_id: sid_stop,
                            reason: "stale_slot_conflict".into(),
                        });
                    })
                    .await;
                    return Err(stale_session());
                }
                Ok(StartedSessionInfo {
                    session_id,
                    kernel_pid,
                    active_group,
                    active_node,
                    members,
                    adapter_name,
                    proxy_mode,
                    routing_mode,
                    local_proxy_port,
                    system_proxy_active,
                    stripped_fields,
                })
            }
            HelperResponse::Error { error } => Err(error),
            _ => Err(AppError::new(
                ErrorCode::Internal,
                ErrorStage::Launch,
                "助手返回了非预期的启动响应",
            )),
        }
    }

    async fn select_node(
        &self,
        session_id: &str,
        group_tag: &str,
        member_tag: &str,
    ) -> Result<SelectNodeInfo, AppError> {
        let req = HelperRequest::SelectNode {
            session_id: session_id.to_string(),
            group_tag: group_tag.to_string(),
            member_tag: member_tag.to_string(),
        };
        let resp = self.send_on_active(session_id, req, true).await?;
        match resp {
            HelperResponse::NodeSelected {
                group_tag,
                active_node,
                members,
                ..
            } => Ok(SelectNodeInfo {
                group_tag,
                active_node,
                members,
            }),
            HelperResponse::Error { error } => Err(error),
            _ => Err(AppError::new(
                ErrorCode::ControlApiLost,
                ErrorStage::ControlApi,
                "切换节点收到非预期响应",
            )),
        }
    }

    async fn set_routing_mode(
        &self,
        session_id: &str,
        mode: LocalProxyRoutingMode,
    ) -> Result<LocalProxyRoutingMode, AppError> {
        let req = HelperRequest::SetRoutingMode {
            session_id: session_id.to_string(),
            mode,
        };
        match self.send_on_active(session_id, req, true).await? {
            HelperResponse::RoutingModeSet { mode, .. } => Ok(mode),
            HelperResponse::Error { error } => Err(error),
            _ => Err(AppError::new(
                ErrorCode::ControlApiLost,
                ErrorStage::ControlApi,
                "切换分流模式收到非预期响应",
            )),
        }
    }

    async fn set_system_proxy(&self, session_id: &str, enabled: bool) -> Result<bool, AppError> {
        let req = HelperRequest::SetSystemProxy {
            session_id: session_id.to_string(),
            enabled,
        };
        match self.send_on_active(session_id, req, true).await? {
            HelperResponse::SystemProxyUpdated { enabled, .. } => Ok(enabled),
            HelperResponse::Error { error } => Err(error),
            _ => Err(AppError::new(
                ErrorCode::ControlApiLost,
                ErrorStage::ControlApi,
                "修改系统代理收到非预期响应",
            )),
        }
    }

    async fn probe_nodes(
        &self,
        sid: &str,
        members: Vec<String>,
    ) -> Result<Vec<Option<u32>>, AppError> {
        let size = members.len();
        match self
            .send_on_active(
                sid,
                HelperRequest::ProbeNodes {
                    session_id: sid.to_owned(),
                    members,
                },
                false,
            )
            .await?
        {
            HelperResponse::NodeDelays { session_id, delays }
                if session_id == sid && delays.len() == size =>
            {
                Ok(delays)
            }
            HelperResponse::Error { error } => Err(error),
            _ => Err(stale_session()),
        }
    }

    async fn query_status(&self, session_id: &str) -> Result<SessionStatusInfo, AppError> {
        self.status(
            session_id,
            HelperRequest::QueryStatus {
                session_id: session_id.into(),
            },
            true,
        )
        .await
    }

    async fn poll_status(&self, session_id: &str) -> Result<SessionStatusInfo, AppError> {
        self.status(
            session_id,
            HelperRequest::PollStatus {
                session_id: session_id.into(),
            },
            false,
        )
        .await
    }

    async fn stop_session(
        &self,
        session_id: &str,
        reason: &str,
    ) -> Result<StopSessionInfo, AppError> {
        let _priority = PriorityGuard::acquire(&self.priority_waiters);
        let helper_opt = {
            let mut slot = self.active_helper.lock().unwrap();
            if slot.as_ref().is_some_and(|h| h.session_id != session_id) {
                return Err(stale_session());
            }
            slot.take()
        };
        let Some(mut helper) = helper_opt else {
            // Never fabricate `network_clean: true` when no helper handle is held
            // (e.g. after a failed or dropped startup); truthfully verify ledgers on disk.
            return match self.check_recovery().await {
                Ok((pending, _, items)) => Ok(StopSessionInfo {
                    graceful: true,
                    network_clean: !pending && items.is_empty(),
                    residual_items: items,
                }),
                Err(_) => Ok(StopSessionInfo {
                    graceful: false,
                    network_clean: false,
                    residual_items: vec![RecoveryItem {
                        category: "network".into(),
                        identifier: "verify".into(),
                        description: "停止清理期间未能核查恢复记录，请重新检查网络状态".into(),
                        owned_by_session: true,
                        modified_externally: false,
                    }],
                }),
            };
        };

        let sid = session_id.to_string();
        let reason = reason.to_string();
        tokio::task::spawn_blocking(move || {
            let resp = helper.client.send_request(&HelperRequest::StopSession {
                session_id: sid,
                reason,
            })?;
            drop(helper);
            match resp {
                HelperResponse::SessionStopped {
                    graceful,
                    network_clean,
                    residual_items,
                    ..
                } => Ok(StopSessionInfo {
                    graceful,
                    network_clean,
                    residual_items,
                }),
                HelperResponse::Error { error } => Err(error),
                _ => Ok(StopSessionInfo {
                    graceful: false,
                    network_clean: false,
                    residual_items: vec![RecoveryItem {
                        category: "ipc".to_string(),
                        identifier: "stop".to_string(),
                        description: "停止会话返回非预期结果，请核查网络状态".to_string(),
                        owned_by_session: true,
                        modified_externally: false,
                    }],
                }),
            }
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
        match &self.mode {
            HelperLaunchMode::DirectForTests { protected_root, .. } => {
                let ledger_path = protected_root.join("recovery.json");
                if matches!(ledger_path.try_exists(), Ok(false)) {
                    return Ok((false, now, Vec::new()));
                }
                Ok((
                    true,
                    now,
                    vec![RecoveryItem {
                        category: "ledger".to_string(),
                        identifier: "recovery.json".to_string(),
                        description: "检测到上次异常退出残留的恢复记录，请核对网络与代理状态"
                            .to_string(),
                        owned_by_session: true,
                        modified_externally: false,
                    }],
                ))
            }
            HelperLaunchMode::ElevatedUac { .. } => {
                let mut items = Vec::new();
                let local_ledger = self.store.root().join("recovery.json");
                // LocalProxy recovery needs no UAC — recover automatically if an orphan ledger exists.
                if !matches!(local_ledger.try_exists(), Ok(false))
                    && self.active_helper.lock().unwrap().is_none()
                {
                    let mode = self.mode.clone();
                    let store = self.store.clone();
                    let local_res = tokio::task::spawn_blocking(move || {
                        let sid = format!("local-rec-{}", uuid::Uuid::new_v4().simple());
                        let mut helper = launch_helper_with_privilege(&mode, &store, &sid, false)?;
                        helper.client.send_request(&HelperRequest::CheckRecovery)
                    })
                    .await
                    .ok()
                    .and_then(Result::ok);
                    match local_res {
                        Some(HelperResponse::RecoveryReport { pending: false, .. }) => {}
                        Some(HelperResponse::RecoveryReport { items: mut rem, .. })
                            if !rem.is_empty() =>
                        {
                            items.append(&mut rem)
                        }
                        _ => items.push(RecoveryItem {
                            category: "system_proxy".to_string(),
                            identifier: "local-recovery.json".to_string(),
                            description:
                                "检测到上次本地代理异常退出残留记录，请核对 Windows 系统代理设置"
                                    .to_string(),
                            owned_by_session: true,
                            modified_externally: false,
                        }),
                    }
                }

                let pd = std::env::var("ProgramData").unwrap_or_else(|_| r"C:\ProgramData".into());
                let tun_ledger = PathBuf::from(pd).join("Chengliu").join("recovery.json");
                if !matches!(tun_ledger.try_exists(), Ok(false)) {
                    let mut handled_via_service = false;
                    let service_ready = self.tun_service_installed_async().await;
                    if self.active_helper.lock().unwrap().is_none() && service_ready {
                        let mode = self.mode.clone();
                        let svc_res = tokio::task::spawn_blocking(move || {
                            let sid = format!("svc-rec-{}", uuid::Uuid::new_v4().simple());
                            let Some(mut helper) = try_connect_tun_service(&mode, &sid)? else {
                                return Ok::<Option<HelperResponse>, AppError>(None);
                            };
                            Ok(Some(helper.client.send_request(&HelperRequest::CheckRecovery)?))
                        })
                        .await
                        .ok()
                        .and_then(Result::ok)
                        .flatten();
                        match svc_res {
                            Some(HelperResponse::RecoveryReport { pending: false, .. }) => {
                                handled_via_service = true;
                            }
                            Some(HelperResponse::RecoveryReport {
                                items: mut rem, ..
                            }) if !rem.is_empty() => {
                                for item in &mut rem {
                                    if item.category == "ledger" {
                                        item.category = "tun_ledger".into();
                                    }
                                }
                                items.append(&mut rem);
                                handled_via_service = true;
                            }
                            _ => {}
                        }
                    }
                    if !handled_via_service {
                        items.push(tun_recovery_item());
                    }
                }

                Ok((!items.is_empty(), now, items))
            }
        }
    }
    async fn verify_recovery(
        &self,
        allow_elevation: bool,
    ) -> Result<(bool, i64, Vec<RecoveryItem>), AppError> {
        if self.active_helper.lock().unwrap().is_some() {
            return Err(stale_session());
        }
        let now = Utc::now().timestamp_millis();
        match &self.mode {
            HelperLaunchMode::DirectForTests { protected_root, .. } => {
                let ledger_path = protected_root.join("recovery.json");
                if matches!(ledger_path.try_exists(), Ok(false)) {
                    return Ok((false, now, Vec::new()));
                }
                let mode = self.mode.clone();
                let store = self.store.clone();
                tokio::task::spawn_blocking(move || {
                    let sid = format!("recovery-{}", uuid::Uuid::new_v4().simple());
                    let mut helper = launch_helper_with_privilege(&mode, &store, &sid, false)?;
                    match helper.client.send_request(&HelperRequest::CheckRecovery)? {
                        HelperResponse::RecoveryReport {
                            pending,
                            checked_at_ms,
                            items,
                        } => Ok((pending, checked_at_ms, items)),
                        HelperResponse::Error { error } => Err(error),
                        _ => Err(stale_session()),
                    }
                })
                .await
                .map_err(|_| stale_session())?
            }
            HelperLaunchMode::ElevatedUac { .. } => {
                let mut all_items = Vec::new();
                let local_ledger = self.store.root().join("recovery.json");
                if !matches!(local_ledger.try_exists(), Ok(false)) {
                    let mode = self.mode.clone();
                    let store = self.store.clone();
                    let (_, _, mut local_items) = tokio::task::spawn_blocking(move || {
                        let sid = format!("recovery-local-{}", uuid::Uuid::new_v4().simple());
                        let mut helper = launch_helper_with_privilege(&mode, &store, &sid, false)?;
                        match helper.client.send_request(&HelperRequest::CheckRecovery)? {
                            HelperResponse::RecoveryReport {
                                pending,
                                checked_at_ms,
                                items,
                            } => Ok((pending, checked_at_ms, items)),
                            HelperResponse::Error { error } => Err(error),
                            _ => Err(stale_session()),
                        }
                    })
                    .await
                    .map_err(|_| stale_session())??;
                    all_items.append(&mut local_items);
                }

                let pd = std::env::var("ProgramData").unwrap_or_else(|_| r"C:\ProgramData".into());
                let tun_ledger = PathBuf::from(pd).join("Chengliu").join("recovery.json");
                if !matches!(tun_ledger.try_exists(), Ok(false)) {
                    let service_ready = self.tun_service_installed_async().await;
                    // A new ledger may appear after the UI last inspected recovery.
                    // Without the verified TUN service, report it first so a plain recheck
                    // never unexpectedly raises UAC.
                    if !allow_elevation && !service_ready {
                        all_items.push(tun_recovery_item());
                        return Ok((true, now, all_items));
                    }
                    let mode = self.mode.clone();
                    let store = self.store.clone();
                    let (_, _, mut tun_items) = tokio::task::spawn_blocking(move || {
                        let sid = format!("recovery-tun-{}", uuid::Uuid::new_v4().simple());
                        let mut helper = if !allow_elevation {
                            match try_connect_tun_service(&mode, &sid)? {
                                Some(h) => h,
                                None => return Ok((true, now, vec![tun_recovery_item()])),
                            }
                        } else {
                            launch_helper_with_privilege(&mode, &store, &sid, true)?
                        };
                        match helper.client.send_request(&HelperRequest::CheckRecovery)? {
                            HelperResponse::RecoveryReport {
                                pending,
                                checked_at_ms,
                                items,
                            } => Ok((pending, checked_at_ms, items)),
                            HelperResponse::Error { error } => Err(error),
                            _ => Err(stale_session()),
                        }
                    })
                    .await
                    .map_err(|_| stale_session())??;
                    for item in &mut tun_items {
                        if item.category == "ledger" {
                            item.category = "tun_ledger".into();
                        }
                    }
                    all_items.append(&mut tun_items);
                }

                Ok((!all_items.is_empty(), now, all_items))
            }
        }
    }

    fn tun_service_installed(&self) -> bool {
        is_tun_service_available(&self.mode)
    }

    async fn tun_service_installed_async(&self) -> bool {
        let mode = self.mode.clone();
        tokio::task::spawn_blocking(move || is_tun_service_available(&mode))
            .await
            .unwrap_or(false)
    }

    async fn purge_protected_caches(&self, profile_ids: &[String]) {
        if profile_ids.is_empty() || self.active_helper.lock().unwrap().is_some() {
            return;
        }
        match &self.mode {
            HelperLaunchMode::DirectForTests { protected_root, .. } => {
                let caches = protected_root.join("caches");
                let ids = profile_ids.to_vec();
                let _ = tokio::task::spawn_blocking(move || {
                    let _ = chengliu_windows_runtime::purge_profile_caches_in_dir(&caches, &ids);
                })
                .await;
            }
            HelperLaunchMode::ElevatedUac { .. } => {
                if !self.tun_service_installed_async().await {
                    return;
                }
                let mode = self.mode.clone();
                let ids = profile_ids.to_vec();
                let _ = tokio::task::spawn_blocking(move || {
                    let sid = format!("svc-purge-{}", uuid::Uuid::new_v4().simple());
                    if let Ok(Some(mut helper)) = try_connect_tun_service(&mode, &sid) {
                        let _ = helper
                            .client
                            .send_request(&HelperRequest::PurgeCaches { profile_ids: ids });
                    }
                })
                .await;
            }
        }
    }
}

/// Deterministic offline fake kernel runtime for unit/integration testing M1/M2 workflows.
#[derive(Default)]
pub struct FakeKernelRuntime {
    pub fail_check: Mutex<Option<AppError>>,
    pub fail_start: Mutex<Option<AppError>>,
    pub fail_select: Mutex<Option<AppError>>,
    pub fail_routing_mode: Mutex<Option<AppError>>,
    pub fail_system_proxy: Mutex<Option<AppError>>,
    pub force_api_lost: Mutex<bool>,
    pub force_pipe_loss: Mutex<bool>,
    pub force_network_unhealthy: Mutex<bool>,
    pub residual_on_stop: Mutex<Vec<RecoveryItem>>,
    pub current_group: Mutex<String>,
    pub current_node: Mutex<String>,
    pub members: Mutex<Vec<String>>,
    pub current_proxy_mode: Mutex<Option<ProxyMode>>,
    pub current_routing_mode: Mutex<Option<LocalProxyRoutingMode>>,
    pub current_local_proxy_port: Mutex<Option<u16>>,
    pub current_system_proxy_active: Mutex<bool>,
    pub running_session: Mutex<Option<String>>,
    pub start_delay_ms: Mutex<u64>,
    pub poll_delay_ms: Mutex<u64>,
    pub poll_busy_once: Mutex<bool>,
    pub probe_results: Mutex<std::collections::HashMap<String, u32>>,
    pub last_start_core_version: Mutex<Option<String>>,
    pub last_staged_core_zip: Mutex<Option<PathBuf>>,
}

impl FakeKernelRuntime {
    pub fn new() -> Self {
        Self::default()
    }
}

#[async_trait]
impl KernelRuntime for FakeKernelRuntime {
    async fn check_config(
        &self,
        _exe_path: &Path,
        runtime_config_path: &Path,
    ) -> Result<(), AppError> {
        if let Some(err) = self.fail_check.lock().unwrap().clone() {
            return Err(err);
        }
        let bytes = std::fs::read(runtime_config_path).map_err(|_| {
            AppError::new(
                ErrorCode::KernelCheckFailed,
                ErrorStage::Check,
                "假内核无法读取待检配置",
            )
        })?;
        serde_json::from_slice::<serde_json::Value>(&bytes).map_err(|_| {
            AppError::new(
                ErrorCode::KernelCheckFailed,
                ErrorStage::Check,
                "假内核检查失败：非有效 JSON",
            )
        })?;
        Ok(())
    }

    async fn start_session(
        &self,
        args: StartSessionArgs,
        ready: StartGate,
    ) -> Result<StartedSessionInfo, AppError> {
        // Local proxy has no authorization wait. For TUN the injected delay
        // models an outstanding UAC prompt, including denial or cancellation.
        if args.proxy_mode == ProxyMode::LocalProxy {
            ready()?;
        }
        let delay = *self.start_delay_ms.lock().unwrap();
        if delay > 0 {
            tokio::time::sleep(std::time::Duration::from_millis(delay)).await;
        }
        if let Some(err) = self.fail_start.lock().unwrap().clone() {
            return Err(err);
        }
        if args.proxy_mode == ProxyMode::Tun {
            ready()?;
        }
        let raw = std::fs::read(&args.raw_config_path).map_err(|_| {
            AppError::new(ErrorCode::ValidationFailed, ErrorStage::Launch, "缺少配置")
        })?;
        let analyzed = chengliu_domain::analyze_config_bytes_with_trusted_origin(
            &raw,
            true,
            args.trusted_rule_origin.as_deref(),
        )?;
        let group = analyzed.selector_tag.unwrap_or_else(|| "pick".to_string());
        let members: Vec<String> = analyzed.nodes.iter().map(|n| n.tag.clone()).collect();
        let active = args
            .preferred_node
            .filter(|p| members.contains(p))
            .or(analyzed.default_node)
            .or_else(|| members.first().cloned())
            .unwrap_or_default();

        let routing_mode = (args.proxy_mode == ProxyMode::LocalProxy).then_some(args.routing_mode);
        let local_port =
            (args.proxy_mode == ProxyMode::LocalProxy).then_some(args.local_proxy_port);
        let sys_proxy = args.proxy_mode == ProxyMode::LocalProxy && args.auto_set_system_proxy;

        *self.current_group.lock().unwrap() = group.clone();
        *self.current_node.lock().unwrap() = active.clone();
        *self.members.lock().unwrap() = members.clone();
        *self.current_proxy_mode.lock().unwrap() = Some(args.proxy_mode);
        *self.current_routing_mode.lock().unwrap() = routing_mode;
        *self.current_local_proxy_port.lock().unwrap() = local_port;
        *self.current_system_proxy_active.lock().unwrap() = sys_proxy;
        *self.running_session.lock().unwrap() = Some(args.session_id.clone());
        *self.last_start_core_version.lock().unwrap() = Some(args.core_version.clone());
        *self.last_staged_core_zip.lock().unwrap() =
            args.staged_core.as_ref().map(|c| c.zip_path.clone());

        Ok(StartedSessionInfo {
            session_id: args.session_id,
            kernel_pid: 42424,
            active_group: group,
            active_node: active,
            members,
            adapter_name: (args.proxy_mode == ProxyMode::Tun)
                .then_some(analyzed.tun_interface_name)
                .flatten(),
            proxy_mode: args.proxy_mode,
            routing_mode,
            local_proxy_port: local_port,
            system_proxy_active: sys_proxy,
            stripped_fields: analyzed.stripped_fields,
        })
    }

    async fn select_node(
        &self,
        session_id: &str,
        group_tag: &str,
        member_tag: &str,
    ) -> Result<SelectNodeInfo, AppError> {
        if self.running_session.lock().unwrap().as_deref() != Some(session_id) {
            return Err(AppError::new(
                ErrorCode::OperationCancelled,
                ErrorStage::ControlApi,
                "会话已结束",
            ));
        }
        if let Some(err) = self.fail_select.lock().unwrap().clone() {
            return Err(err);
        }
        let members = self.members.lock().unwrap().clone();
        if !members.iter().any(|m| m == member_tag) {
            return Err(AppError::new(
                ErrorCode::SelectorMemberMissing,
                ErrorStage::ControlApi,
                "目标节点不在选择组成员中",
            ));
        }
        *self.current_node.lock().unwrap() = member_tag.to_string();
        Ok(SelectNodeInfo {
            group_tag: group_tag.to_string(),
            active_node: member_tag.to_string(),
            members,
        })
    }

    async fn set_routing_mode(
        &self,
        session_id: &str,
        mode: LocalProxyRoutingMode,
    ) -> Result<LocalProxyRoutingMode, AppError> {
        if self.running_session.lock().unwrap().as_deref() != Some(session_id) {
            return Err(stale_session());
        }
        if let Some(err) = self.fail_routing_mode.lock().unwrap().clone() {
            return Err(err);
        }
        if *self.current_proxy_mode.lock().unwrap() != Some(ProxyMode::LocalProxy) {
            return Err(AppError::new(
                ErrorCode::ValidationFailed,
                ErrorStage::ControlApi,
                "仅本地代理模式支持切换规则、全局与直连模式",
            ));
        }
        *self.current_routing_mode.lock().unwrap() = Some(mode);
        Ok(mode)
    }

    async fn set_system_proxy(&self, session_id: &str, enabled: bool) -> Result<bool, AppError> {
        if self.running_session.lock().unwrap().as_deref() != Some(session_id) {
            return Err(stale_session());
        }
        if let Some(err) = self.fail_system_proxy.lock().unwrap().clone() {
            return Err(err);
        }
        if *self.current_proxy_mode.lock().unwrap() != Some(ProxyMode::LocalProxy) {
            return Err(AppError::new(
                ErrorCode::ValidationFailed,
                ErrorStage::ControlApi,
                "仅本地代理模式支持开关 Windows 系统代理",
            ));
        }
        *self.current_system_proxy_active.lock().unwrap() = enabled;
        Ok(enabled)
    }

    async fn probe_nodes(
        &self,
        sid: &str,
        members: Vec<String>,
    ) -> Result<Vec<Option<u32>>, AppError> {
        if self.running_session.lock().unwrap().as_deref() != Some(sid) {
            return Err(stale_session());
        }
        let results = self.probe_results.lock().unwrap();
        Ok(members
            .iter()
            .map(|tag| results.get(tag).copied())
            .collect())
    }

    async fn query_status(&self, session_id: &str) -> Result<SessionStatusInfo, AppError> {
        let running = self.running_session.lock().unwrap().as_deref() == Some(session_id);
        if *self.force_pipe_loss.lock().unwrap() {
            return Err(AppError::new(
                ErrorCode::IpcDisconnected,
                ErrorStage::ControlApi,
                "test pipe disconnected",
            ));
        }
        let api_lost = *self.force_api_lost.lock().unwrap();
        Ok(SessionStatusInfo {
            alive: running,
            control_api_healthy: running && !api_lost,
            network_healthy: !*self.force_network_unhealthy.lock().unwrap(),
            active_group: Some(self.current_group.lock().unwrap().clone()),
            active_node: Some(self.current_node.lock().unwrap().clone()),
            members: self.members.lock().unwrap().clone(),
            routing_mode: *self.current_routing_mode.lock().unwrap(),
            system_proxy_active: *self.current_system_proxy_active.lock().unwrap(),
            traffic_observed_at_ms: None,
            earlier_traffic: Vec::new(),
            download_bps: if running && !api_lost {
                Some(1_250_000)
            } else {
                None
            },
            upload_bps: if running && !api_lost {
                Some(240_000)
            } else {
                None
            },
            elapsed_secs: 5,
            recent_logs: Vec::new(),
            recent_log_lines: Vec::new(),
            dropped_log_lines: 0,
            recent_error_kinds: Vec::new(),
            exit_code: None,
        })
    }

    async fn poll_status(&self, session_id: &str) -> Result<SessionStatusInfo, AppError> {
        {
            let mut busy = self.poll_busy_once.lock().unwrap();
            if *busy {
                *busy = false;
                return Err(AppError::new(
                    ErrorCode::Busy,
                    ErrorStage::ControlApi,
                    "test poll yielded",
                ));
            }
        }
        // Snapshot pre-delay state so tests can exercise a slow in-flight poll
        // completing after a concurrent node switch.
        let snapshot = self.query_status(session_id).await;
        let delay = *self.poll_delay_ms.lock().unwrap();
        if delay > 0 {
            tokio::time::sleep(std::time::Duration::from_millis(delay)).await;
        }
        snapshot
    }

    async fn stop_session(
        &self,
        session_id: &str,
        _reason: &str,
    ) -> Result<StopSessionInfo, AppError> {
        let mut run = self.running_session.lock().unwrap();
        if run.as_deref() == Some(session_id) {
            *run = None;
            *self.current_proxy_mode.lock().unwrap() = None;
            *self.current_routing_mode.lock().unwrap() = None;
            *self.current_local_proxy_port.lock().unwrap() = None;
            *self.current_system_proxy_active.lock().unwrap() = false;
        }
        let residual = self.residual_on_stop.lock().unwrap().clone();
        Ok(StopSessionInfo {
            graceful: true,
            network_clean: residual.is_empty(),
            residual_items: residual,
        })
    }

    async fn check_recovery(&self) -> Result<(bool, i64, Vec<RecoveryItem>), AppError> {
        let residual = self.residual_on_stop.lock().unwrap().clone();
        Ok((
            !residual.is_empty(),
            Utc::now().timestamp_millis(),
            residual,
        ))
    }

    async fn list_local_apps(&self) -> Result<Vec<chengliu_contract::WindowsAppEntry>, AppError> {
        Ok(vec![chengliu_contract::WindowsAppEntry {
            display_name: "curl".into(),
            process_name: "curl".into(),
            process_path: Some("/usr/bin/curl".into()),
            running: true,
            is_system: false,
        }])
    }
}
