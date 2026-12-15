use async_trait::async_trait;
use chengliu_contract::{
    AppError, ErrorCode, ErrorStage, HelperRequest, HelperResponse, RecoveryItem, StagedRuleFile,
};
use chengliu_core_dist::run_kernel_check;
use chengliu_windows_runtime::{launch_helper, HelperLaunchMode, LaunchedHelper, ProfileStore};
use chrono::Utc;
use std::path::{Path, PathBuf};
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
    pub test_no_tun: bool,
}

#[derive(Debug, Clone)]
pub struct StartedSessionInfo {
    pub session_id: String,
    pub kernel_pid: u32,
    pub active_group: String,
    pub active_node: String,
    pub members: Vec<String>,
    pub adapter_name: Option<String>,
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
    pub active_group: Option<String>,
    pub active_node: Option<String>,
    pub members: Vec<String>,
    pub download_bps: Option<u64>,
    pub upload_bps: Option<u64>,
    pub elapsed_secs: u64,
    pub recent_logs: Vec<String>,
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

    async fn install_core_in_helper(
        &self,
        zip_path: &Path,
        expected_zip_sha256: &str,
        version: &str,
        arch: &str,
    ) -> Result<(), AppError>;

    async fn start_session(&self, args: StartSessionArgs) -> Result<StartedSessionInfo, AppError>;

    async fn select_node(
        &self,
        session_id: &str,
        group_tag: &str,
        member_tag: &str,
    ) -> Result<SelectNodeInfo, AppError>;

    async fn probe_nodes(
        &self,
        _sid: &str,
        _members: Vec<String>,
    ) -> Result<Vec<Option<u32>>, AppError> {
        Err(stale_session())
    }
    async fn query_status(&self, session_id: &str) -> Result<SessionStatusInfo, AppError>;

    async fn stop_session(
        &self,
        session_id: &str,
        reason: &str,
    ) -> Result<StopSessionInfo, AppError>;

    async fn check_recovery(&self) -> Result<(bool, i64, Vec<RecoveryItem>), AppError>;
    async fn verify_recovery(&self) -> Result<(bool, i64, Vec<RecoveryItem>), AppError> {
        self.check_recovery().await
    }
}

/// Production Windows runtime managing the short-lived elevated helper over a restricted Named Pipe.
pub struct WindowsKernelRuntime {
    mode: HelperLaunchMode,
    store: ProfileStore,
    active_helper: std::sync::Arc<Mutex<Option<LaunchedHelper>>>,
}

impl WindowsKernelRuntime {
    pub fn new(mode: HelperLaunchMode, store: ProfileStore) -> Self {
        Self {
            mode,
            store,
            active_helper: Default::default(),
        }
    }

    async fn send_on_active(
        &self,
        sid: &str,
        req: HelperRequest,
    ) -> Result<HelperResponse, AppError> {
        let active = self.active_helper.clone();
        let sid = sid.to_owned();
        tokio::task::spawn_blocking(move || {
            let mut guard = active.lock().unwrap();
            let helper = guard
                .as_mut()
                .filter(|h| h.session_id == sid)
                .ok_or_else(stale_session)?;
            helper.client.send_request(&req)
        })
        .await
        .map_err(|_| stale_session())?
    }
}

fn stale_session() -> AppError {
    AppError::new(
        ErrorCode::OperationCancelled,
        ErrorStage::ControlApi,
        "助手会话已结束或已变更",
    )
}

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

    async fn install_core_in_helper(
        &self,
        zip_path: &Path,
        expected_zip_sha256: &str,
        version: &str,
        arch: &str,
    ) -> Result<(), AppError> {
        let mode = self.mode.clone();
        let store = self.store.clone();
        let zip_str = zip_path.to_string_lossy().into_owned();
        let sha = expected_zip_sha256.to_string();
        let ver = version.to_string();
        let arch = arch.to_string();

        tokio::task::spawn_blocking(move || {
            let sid = format!("install-{}", uuid::Uuid::new_v4().simple());
            let mut launched = launch_helper(&mode, &store, &sid)?;
            let resp = launched.client.send_request(&HelperRequest::InstallCore {
                zip_path: zip_str,
                expected_zip_sha256: sha,
                expected_version: ver,
                expected_arch: arch,
            })?;
            match resp {
                HelperResponse::CoreInstalled { .. } => Ok(()),
                HelperResponse::Error { error } => Err(error),
                _ => Err(AppError::new(
                    ErrorCode::CoreIntegrityFailed,
                    ErrorStage::Core,
                    "助手返回了非预期的内核安装响应",
                )),
            }
        })
        .await
        .map_err(|_| {
            AppError::new(
                ErrorCode::Internal,
                ErrorStage::Core,
                "内核安装助手任务异常中断",
            )
        })?
    }

    async fn start_session(&self, args: StartSessionArgs) -> Result<StartedSessionInfo, AppError> {
        let mode = self.mode.clone();
        let store = self.store.clone();
        let sid = args.session_id.clone();

        let (launched, resp) = tokio::task::spawn_blocking(move || {
            let mut launched = launch_helper(&mode, &store, &sid)?;
            let req = HelperRequest::StartSession {
                session_id: args.session_id,
                profile_id: args.profile_id,
                revision: args.revision,
                core_version: args.core_version,
                raw_config_path: args.raw_config_path.to_string_lossy().into_owned(),
                raw_config_sha256: args.raw_config_sha256,
                staged_rules: args.staged_rules,
                preferred_node: args.preferred_node,
                test_no_tun: args.test_no_tun,
            };
            let resp = launched.client.send_request(&req)?;
            Ok::<_, AppError>((launched, resp))
        })
        .await
        .map_err(|_| {
            AppError::new(
                ErrorCode::Internal,
                ErrorStage::Launch,
                "提权启动任务意外中断",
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
                stripped_fields,
            } => {
                let mut slot = self.active_helper.lock().unwrap();
                if slot.is_some() || launched.session_id != session_id {
                    return Err(stale_session());
                }
                *slot = Some(launched);
                Ok(StartedSessionInfo {
                    session_id,
                    kernel_pid,
                    active_group,
                    active_node,
                    members,
                    adapter_name,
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
        let resp = self.send_on_active(session_id, req).await?;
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
        let req = HelperRequest::QueryStatus {
            session_id: session_id.to_string(),
        };
        let resp = self.send_on_active(session_id, req).await?;
        match resp {
            HelperResponse::StatusReport {
                alive,
                control_api_healthy,
                active_group,
                active_node,
                members,
                download_bps,
                upload_bps,
                elapsed_secs,
                recent_logs,
                ..
            } => Ok(SessionStatusInfo {
                alive,
                control_api_healthy,
                active_group,
                active_node,
                members,
                download_bps,
                upload_bps,
                elapsed_secs,
                recent_logs,
            }),
            HelperResponse::Error { error } => Err(error),
            _ => Err(AppError::new(
                ErrorCode::ControlApiLost,
                ErrorStage::ControlApi,
                "状态查询收到非预期响应",
            )),
        }
    }

    async fn stop_session(
        &self,
        session_id: &str,
        reason: &str,
    ) -> Result<StopSessionInfo, AppError> {
        let helper_opt = {
            let mut slot = self.active_helper.lock().unwrap();
            if slot.as_ref().is_some_and(|h| h.session_id != session_id) {
                return Err(stale_session());
            }
            slot.take()
        };
        let Some(mut helper) = helper_opt else {
            return Ok(StopSessionInfo {
                graceful: true,
                network_clean: true,
                residual_items: Vec::new(),
            });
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
        // Non-elevated quick check: inspect if protected ProgramData\Chengliu\recovery.json exists.
        let ledger_path = match &self.mode {
            HelperLaunchMode::DirectForTests { protected_root, .. } => {
                protected_root.join("recovery.json")
            }
            HelperLaunchMode::ElevatedUac { .. } => {
                let pd = std::env::var("ProgramData").unwrap_or_else(|_| r"C:\ProgramData".into());
                PathBuf::from(pd).join("Chengliu").join("recovery.json")
            }
        };
        let now = Utc::now().timestamp_millis();
        if matches!(ledger_path.try_exists(), Ok(false)) {
            return Ok((false, now, Vec::new()));
        }
        Ok((
            true,
            now,
            vec![RecoveryItem {
                category: "ledger".to_string(),
                identifier: "recovery.json".to_string(),
                description: "检测到上次异常退出残留的恢复记录，请核对网卡与路由状态".to_string(),
                owned_by_session: true,
                modified_externally: false,
            }],
        ))
    }
    async fn verify_recovery(&self) -> Result<(bool, i64, Vec<RecoveryItem>), AppError> {
        let status = self.check_recovery().await?;
        if !status.0 {
            return Ok(status);
        }
        if self.active_helper.lock().unwrap().is_some() {
            return Err(stale_session());
        }
        let mode = self.mode.clone();
        let store = self.store.clone();
        tokio::task::spawn_blocking(move || {
            let sid = format!("recovery-{}", uuid::Uuid::new_v4().simple());
            let mut helper = launch_helper(&mode, &store, &sid)?;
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
}

/// Deterministic offline fake kernel runtime for unit/integration testing M1/M2 workflows.
#[derive(Default)]
pub struct FakeKernelRuntime {
    pub fail_check: Mutex<Option<AppError>>,
    pub fail_start: Mutex<Option<AppError>>,
    pub fail_select: Mutex<Option<AppError>>,
    pub force_api_lost: Mutex<bool>,
    pub residual_on_stop: Mutex<Vec<RecoveryItem>>,
    pub current_group: Mutex<String>,
    pub current_node: Mutex<String>,
    pub members: Mutex<Vec<String>>,
    pub running_session: Mutex<Option<String>>,
    pub start_delay_ms: Mutex<u64>,
    pub probe_results: Mutex<std::collections::HashMap<String, u32>>,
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

    async fn install_core_in_helper(
        &self,
        _zip_path: &Path,
        _expected_zip_sha256: &str,
        _version: &str,
        _arch: &str,
    ) -> Result<(), AppError> {
        Ok(())
    }

    async fn start_session(&self, args: StartSessionArgs) -> Result<StartedSessionInfo, AppError> {
        let delay = *self.start_delay_ms.lock().unwrap();
        if delay > 0 {
            tokio::time::sleep(std::time::Duration::from_millis(delay)).await;
        }
        if let Some(err) = self.fail_start.lock().unwrap().clone() {
            return Err(err);
        }
        let raw = std::fs::read(&args.raw_config_path).map_err(|_| {
            AppError::new(ErrorCode::ValidationFailed, ErrorStage::Launch, "缺少配置")
        })?;
        let analyzed = chengliu_domain::analyze_config_bytes(&raw, true)?;
        let group = analyzed.selector_tag.unwrap_or_else(|| "pick".to_string());
        let members: Vec<String> = analyzed.nodes.iter().map(|n| n.tag.clone()).collect();
        let active = args
            .preferred_node
            .filter(|p| members.contains(p))
            .or(analyzed.default_node)
            .or_else(|| members.first().cloned())
            .unwrap_or_default();

        *self.current_group.lock().unwrap() = group.clone();
        *self.current_node.lock().unwrap() = active.clone();
        *self.members.lock().unwrap() = members.clone();
        *self.running_session.lock().unwrap() = Some(args.session_id.clone());

        Ok(StartedSessionInfo {
            session_id: args.session_id,
            kernel_pid: 42424,
            active_group: group,
            active_node: active,
            members,
            adapter_name: analyzed.tun_interface_name,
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
        let api_lost = *self.force_api_lost.lock().unwrap();
        Ok(SessionStatusInfo {
            alive: running,
            control_api_healthy: running && !api_lost,
            active_group: Some(self.current_group.lock().unwrap().clone()),
            active_node: Some(self.current_node.lock().unwrap().clone()),
            members: self.members.lock().unwrap().clone(),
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
        })
    }

    async fn stop_session(
        &self,
        session_id: &str,
        _reason: &str,
    ) -> Result<StopSessionInfo, AppError> {
        let mut run = self.running_session.lock().unwrap();
        if run.as_deref() == Some(session_id) {
            *run = None;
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
}
