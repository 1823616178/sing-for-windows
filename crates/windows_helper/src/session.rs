use crate::clash_api::{ClashApiClient, LiveTrafficState, SelectorSnapshot};
use crate::win_job::ManagedKernelProcess;
use crate::win_net::{
    capture_network_baseline, check_tun_ready, repair_owned_network_residuals,
    verify_loopback_tcp_port_owner, wait_network_restored, NetworkBaseline,
    TunReadinessExpectation,
};
use crate::win_proxy::{AppliedSystemProxy, SystemProxyManager};
use crate::win_sec::{harden_protected_directory, reject_reparse_points};
use chengliu_contract::{
    AppError, ErrorCode, ErrorStage, HelperRequest, HelperResponse, LocalProxyRoutingMode,
    ProxyMode, RecoveryItem, StagedRuleFile, MIN_LOCAL_PROXY_PORT,
};
use chengliu_core_dist::{
    cleanup_other_core_versions, manifest_for, run_kernel_check, sha256_file,
    verify_and_extract_zip, verify_installed_binary, version_install_dir,
};
use chengliu_domain::{
    analyze_config_bytes_with_trusted_origin, materialize_runtime_config, RuntimeMaterializePlan,
};
use chrono::Utc;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs;
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

const STARTUP_READINESS_TIMEOUT: Duration = Duration::from_secs(20);
const GRACEFUL_STOP_TIMEOUT: Duration = Duration::from_secs(5);
const NETWORK_TEARDOWN_WAIT: Duration = Duration::from_secs(8);
const TUN_POST_TEARDOWN_SETTLE: Duration = Duration::from_millis(600);
const TUN_BASELINE_CLEAR_WAIT: Duration = Duration::from_secs(2);
const LOG_DRAIN_WAIT: Duration = Duration::from_millis(300);

#[derive(Debug, Clone, Serialize, Deserialize)]
struct RecoveryLedger {
    session_id: String,
    profile_id: String,
    revision: u64,
    kernel_pid: u32,
    // Ledgers predating dual-mode support always came from TUN sessions.
    #[serde(default = "legacy_tun_mode")]
    proxy_mode: ProxyMode,
    adapter_name: Option<String>,
    adapter_luid: Option<u64>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    tun_dns_servers: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    network_baseline: Option<NetworkBaseline>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    system_proxy: Option<AppliedSystemProxy>,
    session_dir: String,
    started_at_ms: i64,
}

fn legacy_tun_mode() -> ProxyMode {
    ProxyMode::Tun
}

impl RecoveryLedger {
    fn set_proxy(
        &mut self,
        root: &Path,
        guard: &mut Option<std::process::ChildStdin>,
        target: Option<(u16, bool)>,
    ) -> Result<(), AppError> {
        let mut next = self.clone();
        SystemProxyManager::windows().set(&mut self.system_proxy, target, |record| {
            next.system_proxy = record.cloned();
            let pending = record.map(|_| proxy_guard::arm(root, &next)).transpose()?;
            recovery::persist_ledger(root, &next)?;
            *guard = pending;
            Ok(())
        })
    }
}

struct ActiveSession {
    _lease: fs::File,
    proxy_guard: Option<std::process::ChildStdin>,
    session_id: String,
    selector_tag: String,
    selector_members: Vec<String>,
    selector: Option<SelectorSnapshot>,
    selector_checked: Instant,
    proxy_checked: Instant,
    api_port: u16,
    probe_members: Vec<String>,
    proxy_mode: ProxyMode,
    routing_mode: Option<LocalProxyRoutingMode>,
    local_proxy_port: Option<u16>,
    bypass_local_addresses: bool,
    system_proxy_active: bool,
    adapter_name: Option<String>,
    adapter_luid: Option<u64>,
    tun_dns_servers: Vec<String>,
    test_no_tun: bool,
    tun_readiness: TunReadinessExpectation,
    tun_checked: Instant,
    tun_network_healthy: bool,
    session_dir: PathBuf,
    runtime_config_path: PathBuf,
    ledger: RecoveryLedger,
    baseline: Arc<NetworkBaseline>,
    process: ManagedKernelProcess,
    clash: ClashApiClient,
    traffic: Arc<LiveTrafficState>,
    traffic_shutdown: tokio::sync::watch::Sender<bool>,
    started_at: Instant,
}

/// Stateful controller inside the elevated helper or restricted TUN service process.
pub struct HelperController {
    protected_root: PathBuf,
    tun_only: bool,
    active: Option<ActiveSession>,
}

impl HelperController {
    pub fn new(protected_root: PathBuf) -> Result<Self, AppError> {
        Self::with_mode(protected_root, false)
    }

    /// Construct a controller bound to TUN-only mode (used by the LocalSystem Windows
    /// service so it can never be asked to mutate per-user HKCU system proxy state).
    pub fn new_tun_service(protected_root: PathBuf) -> Result<Self, AppError> {
        Self::with_mode(protected_root, true)
    }

    fn with_mode(protected_root: PathBuf, tun_only: bool) -> Result<Self, AppError> {
        reject_reparse_points(&protected_root)?;
        fs::create_dir_all(&protected_root).map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Privilege,
                "无法创建受保护运行目录",
            )
        })?;
        // The default root lives under %ProgramData%, where any local user can create
        // directories. Repair and verify the ACL so a pre-created, writable directory
        // can never receive plaintext session state written by the elevated helper.
        if protected_root == Self::default_protected_root() {
            harden_protected_directory(&protected_root)?;
        }
        Ok(Self {
            protected_root,
            tun_only,
            active: None,
        })
    }

    pub fn has_active_session(&self) -> bool {
        self.active.is_some()
    }

    pub fn default_protected_root() -> PathBuf {
        if let Ok(pd) = std::env::var("ProgramData") {
            PathBuf::from(pd).join("Chengliu")
        } else {
            PathBuf::from(r"C:\ProgramData\Chengliu")
        }
    }

    fn cores_dir(&self) -> PathBuf {
        self.protected_root.join("cores")
    }

    fn sessions_dir(&self) -> PathBuf {
        self.protected_root.join("sessions")
    }

    fn caches_dir(&self) -> PathBuf {
        self.protected_root.join("caches")
    }

    fn ledger_path(&self) -> PathBuf {
        self.protected_root.join("recovery.json")
    }

    pub async fn handle_request(&mut self, req: HelperRequest) -> HelperResponse {
        match self.dispatch(req).await {
            Ok(resp) => resp,
            Err(error) => HelperResponse::Error { error },
        }
    }

    async fn dispatch(&mut self, req: HelperRequest) -> Result<HelperResponse, AppError> {
        let polling = matches!(req, HelperRequest::PollStatus { .. });
        match req {
            HelperRequest::Handshake { .. } | HelperRequest::ServiceHandshake { .. } => {
                Err(AppError::new(
                    ErrorCode::IpcAuthFailed,
                    ErrorStage::Privilege,
                    "重复握手请求已拒绝",
                ))
            }
            HelperRequest::InstallCore {
                zip_path,
                expected_zip_sha256,
                expected_version,
                expected_arch,
            } => {
                let manifest = manifest_for(&expected_version, &expected_arch)?;
                if expected_zip_sha256 != manifest.zip_sha256 {
                    return Err(AppError::new(
                        ErrorCode::CoreIntegrityFailed,
                        ErrorStage::Core,
                        "请求的内核摘要与助手内置受信清单不一致",
                    ));
                }
                let src = PathBuf::from(&zip_path);
                reject_reparse_points(&src)?;
                // Copy ZIP into protected staging before verifying (prevents TOCTOU replacement).
                let tmp_zip = self
                    .protected_root
                    .join(format!("core-import-{}.zip", std::process::id()));
                fs::copy(&src, &tmp_zip).map_err(|_| {
                    AppError::new(
                        ErrorCode::CoreIntegrityFailed,
                        ErrorStage::Core,
                        "无法复制内核包至受保护目录进行复核",
                    )
                })?;
                let res = verify_and_extract_zip(manifest, &tmp_zip, &self.cores_dir());
                let _ = fs::remove_file(&tmp_zip);
                let installed = res?;
                if self.active.is_none() {
                    cleanup_other_core_versions(&self.cores_dir(), manifest);
                }
                Ok(HelperResponse::CoreInstalled {
                    version: installed.version,
                    arch: installed.arch,
                    exe_sha256: installed.exe_sha256,
                    protected_dir: installed.install_dir.to_string_lossy().into_owned(),
                    build_tags: installed.build_tags,
                })
            }
            HelperRequest::StartSession {
                session_id,
                profile_id,
                revision,
                core_version,
                raw_config_path,
                raw_config_sha256,
                staged_rules,
                preferred_node,
                proxy_mode,
                routing_mode,
                ip_routing,
                app_routing,
                local_proxy_port,
                auto_set_system_proxy,
                bypass_local_addresses,
                trusted_rule_origin,
                test_no_tun,
            } => {
                self.start_session(
                    session_id,
                    profile_id,
                    revision,
                    core_version,
                    raw_config_path,
                    raw_config_sha256,
                    staged_rules,
                    preferred_node,
                    proxy_mode,
                    routing_mode,
                    ip_routing,
                    app_routing,
                    local_proxy_port,
                    auto_set_system_proxy,
                    bypass_local_addresses,
                    trusted_rule_origin,
                    test_no_tun,
                )
                .await
            }
            HelperRequest::SelectNode {
                session_id,
                group_tag,
                member_tag,
            } => {
                let sess = self.active.as_mut().ok_or_else(|| {
                    AppError::new(
                        ErrorCode::ControlApiLost,
                        ErrorStage::ControlApi,
                        "当前没有活动连接会话",
                    )
                })?;
                if sess.session_id != session_id || !sess.process.is_alive() {
                    return Err(AppError::new(
                        ErrorCode::OperationCancelled,
                        ErrorStage::ControlApi,
                        "会话已过期，已拒绝切换请求",
                    ));
                }
                if group_tag != sess.selector_tag {
                    return Err(AppError::new(
                        ErrorCode::SelectorMemberMissing,
                        ErrorStage::ControlApi,
                        "目标选择组与当前会话不匹配",
                    ));
                }
                let snap = sess
                    .clash
                    .select_member(&group_tag, &member_tag, Some(&sess.selector_members))
                    .await?;
                sess.selector = Some(snap.clone());
                sess.selector_checked = Instant::now();
                Ok(HelperResponse::NodeSelected {
                    session_id,
                    group_tag: snap.group_tag,
                    active_node: snap.active_node,
                    members: snap.members,
                })
            }
            HelperRequest::SetRoutingMode { session_id, mode } => {
                let sess = self.active.as_mut().ok_or_else(|| {
                    AppError::new(
                        ErrorCode::ControlApiLost,
                        ErrorStage::ControlApi,
                        "当前没有活动连接会话",
                    )
                })?;
                if sess.session_id != session_id || !sess.process.is_alive() {
                    return Err(AppError::new(
                        ErrorCode::OperationCancelled,
                        ErrorStage::ControlApi,
                        "会话已过期，无法切换分流模式",
                    ));
                }
                if sess.proxy_mode != ProxyMode::LocalProxy {
                    return Err(AppError::new(
                        ErrorCode::ValidationFailed,
                        ErrorStage::ControlApi,
                        "仅本地代理模式支持切换规则、全局与直连模式",
                    ));
                }
                if !verify_loopback_tcp_port_owner(sess.api_port, sess.process.pid())? {
                    return Err(AppError::new(
                        ErrorCode::ControlApiLost,
                        ErrorStage::ControlApi,
                        "无法核实内核控制端口归属",
                    ));
                }
                let confirmed = sess.clash.set_mode(mode).await?;
                sess.routing_mode = Some(confirmed);
                Ok(HelperResponse::RoutingModeSet {
                    session_id,
                    mode: confirmed,
                })
            }
            HelperRequest::SetSystemProxy {
                session_id,
                enabled,
            } => {
                let sess = self.active.as_mut().ok_or_else(|| {
                    AppError::new(
                        ErrorCode::ControlApiLost,
                        ErrorStage::ControlApi,
                        "当前没有活动连接会话",
                    )
                })?;
                if sess.session_id != session_id || !sess.process.is_alive() {
                    return Err(AppError::new(
                        ErrorCode::OperationCancelled,
                        ErrorStage::ControlApi,
                        "会话已过期，无法修改系统代理",
                    ));
                }
                if sess.proxy_mode != ProxyMode::LocalProxy {
                    return Err(AppError::new(
                        ErrorCode::ValidationFailed,
                        ErrorStage::ControlApi,
                        "仅本地代理模式支持开关 Windows 系统代理",
                    ));
                }
                let port = sess.local_proxy_port.ok_or_else(|| {
                    AppError::new(
                        ErrorCode::Internal,
                        ErrorStage::ControlApi,
                        "当前本地代理端口不可用",
                    )
                })?;

                if !sess.test_no_tun {
                    if enabled && !verify_loopback_tcp_port_owner(port, sess.process.pid())? {
                        return Err(AppError::new(
                            ErrorCode::PortConflict,
                            ErrorStage::ControlApi,
                            "无法核实本地代理端口归属",
                        ));
                    }
                    sess.ledger.set_proxy(
                        &self.protected_root,
                        &mut sess.proxy_guard,
                        enabled.then_some((port, sess.bypass_local_addresses)),
                    )?;
                }
                sess.system_proxy_active = enabled;
                Ok(HelperResponse::SystemProxyUpdated {
                    session_id,
                    enabled,
                })
            }
            HelperRequest::ProbeNodes {
                session_id,
                members,
            } => {
                let sess = self
                    .active
                    .as_ref()
                    .filter(|s| s.session_id == session_id && s.process.is_alive())
                    .ok_or_else(|| {
                        AppError::new(
                            ErrorCode::OperationCancelled,
                            ErrorStage::ControlApi,
                            "测速会话已结束",
                        )
                    })?;
                if members.is_empty()
                    || members.len() > chengliu_contract::PROBE_BATCH_LIMIT
                    || members.iter().any(|tag| !sess.probe_members.contains(tag))
                {
                    return Err(AppError::new(
                        ErrorCode::ValidationFailed,
                        ErrorStage::ControlApi,
                        "测速仅允许当前配置的代理节点",
                    ));
                }
                if !verify_loopback_tcp_port_owner(sess.api_port, sess.process.pid())? {
                    return Err(AppError::new(
                        ErrorCode::ControlApiLost,
                        ErrorStage::ControlApi,
                        "无法核实内核控制端口",
                    ));
                }
                let delays = futures_util::future::join_all(
                    members.iter().map(|tag| sess.clash.probe_delay(tag)),
                )
                .await;
                Ok(HelperResponse::NodeDelays { session_id, delays })
            }
            HelperRequest::PollStatus { session_id }
            | HelperRequest::QueryStatus { session_id } => {
                let sess = self.active.as_mut().ok_or_else(|| {
                    AppError::new(
                        ErrorCode::ControlApiLost,
                        ErrorStage::ControlApi,
                        "当前没有活动会话",
                    )
                })?;
                if sess.session_id != session_id {
                    return Err(AppError::new(
                        ErrorCode::OperationCancelled,
                        ErrorStage::ControlApi,
                        "会话标识不匹配",
                    ));
                }
                let exit_code = sess.process.exit_code();
                let alive = exit_code.is_none();
                if !alive {
                    sess.process.wait_logs_drained(LOG_DRAIN_WAIT);
                }
                let logs = sess.process.drain_logs();
                let log_lines = sess.process.drain_log_lines();
                let dropped_log_lines = sess.process.drain_dropped_log_lines();
                let mut error_kinds = sess.process.drain_error_kinds();
                if let Some(code) = exit_code {
                    if let Some(kind) = crate::win_job::classify_exit_code(code) {
                        if !error_kinds.contains(&kind) {
                            error_kinds.push(kind);
                        }
                    }
                }
                // Keep process and traffic checks at 1 Hz. Explicit queries always
                // refresh, and a lost control API or unhealthy TUN is retried promptly
                // without letting a transient API blip force 1 Hz Win32 route table scans.
                let explicit_query = !polling;
                if alive
                    && (explicit_query
                        || sess.selector.is_none()
                        || sess.selector_checked.elapsed() >= Duration::from_secs(3))
                {
                    sess.selector = sess.clash.get_selector(&sess.selector_tag).await.ok();
                    sess.selector_checked = Instant::now();
                }
                let selector = sess.selector.as_ref().filter(|_| alive);
                let api_ok = selector.is_some();
                if alive
                    && sess.proxy_mode == ProxyMode::LocalProxy
                    && (explicit_query || sess.proxy_checked.elapsed() >= Duration::from_secs(5))
                {
                    if api_ok {
                        if let Ok(Some(mode)) = sess.clash.get_mode().await {
                            sess.routing_mode = Some(mode);
                        }
                    }
                    if !sess.test_no_tun {
                        sess.system_proxy_active = match &sess.ledger.system_proxy {
                            Some(applied) => SystemProxyManager::windows()
                                .active(applied)
                                .unwrap_or(sess.system_proxy_active),
                            None => false,
                        };
                    }
                    sess.proxy_checked = Instant::now();
                }
                if alive
                    && sess.proxy_mode == ProxyMode::Tun
                    && !sess.test_no_tun
                    && (explicit_query
                        || !sess.tun_network_healthy
                        || sess.tun_checked.elapsed() >= Duration::from_secs(5))
                {
                    let expect = sess.tun_readiness.clone();
                    let baseline = Arc::clone(&sess.baseline);
                    sess.tun_network_healthy = tokio::task::spawn_blocking(move || {
                        check_tun_ready(&expect, &baseline)
                            .map(|tun| {
                                tun.adapter_present
                                    && tun.adapter_up
                                    && tun.route_present
                                    && tun.dns_ready
                            })
                            .unwrap_or(false)
                    })
                    .await
                    .unwrap_or(false);
                    sess.tun_checked = Instant::now();
                }
                let routing_mode = sess.routing_mode;
                let system_proxy_active = sess.system_proxy_active;
                let (sample, earlier_traffic) = if api_ok {
                    sess.traffic.report(polling)
                } else {
                    (None, Vec::new())
                };
                Ok(HelperResponse::StatusReport {
                    session_id,
                    alive,
                    control_api_healthy: api_ok,
                    network_healthy: alive && sess.tun_network_healthy,
                    active_group: selector.map(|s| s.group_tag.clone()),
                    active_node: selector.map(|s| s.active_node.clone()),
                    members: selector.map(|s| s.members.clone()).unwrap_or_default(),
                    routing_mode,
                    system_proxy_active,
                    traffic_observed_at_ms: sample.as_ref().map(|p| p.timestamp_ms),
                    earlier_traffic,
                    download_bps: sample.as_ref().map(|p| p.download_bps),
                    upload_bps: sample.map(|p| p.upload_bps),
                    elapsed_secs: sess.started_at.elapsed().as_secs(),
                    recent_logs: logs,
                    recent_log_lines: log_lines,
                    dropped_log_lines,
                    recent_error_kinds: error_kinds,
                    exit_code,
                })
            }
            HelperRequest::StopSession {
                session_id,
                reason: _,
            } => Ok(self.stop_active_session(Some(&session_id))),
            HelperRequest::CheckRecovery => {
                let _lease = self.acquire_lease()?;
                Ok(self.check_recovery_ledger())
            }
            HelperRequest::PurgeCaches { profile_ids } => {
                if self.active.is_some() {
                    return Err(AppError::new(
                        ErrorCode::Busy,
                        ErrorStage::Storage,
                        "当前存在活动会话，无法清理缓存",
                    ));
                }
                let _lease = self.acquire_lease()?;
                purge_profile_caches_in_dir(&self.caches_dir(), &profile_ids)?;
                Ok(HelperResponse::CachesPurged)
            }
        }
    }
}
mod proxy_guard;
pub use proxy_guard::watch_local_proxy;
mod recovery;
mod startup;

fn sanitize_path_component(raw: &str) -> Result<String, AppError> {
    let cleaned: String = raw
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .take(64)
        .collect();
    if cleaned.is_empty() {
        return Err(AppError::new(
            ErrorCode::ValidationFailed,
            ErrorStage::Privilege,
            "标识符为空，无法生成受控路径",
        ));
    }
    Ok(cleaned)
}

fn is_generated_profile_id(id: &str) -> bool {
    id.strip_prefix("prf-")
        .is_some_and(|suffix| suffix.len() == 32 && suffix.bytes().all(|b| b.is_ascii_hexdigit()))
}

pub fn purge_profile_caches_in_dir(caches_root: &Path, profile_ids: &[String]) -> Result<(), AppError> {
    if profile_ids.is_empty() {
        return Ok(());
    }
    if profile_ids.len() > 256 || !profile_ids.iter().all(|id| is_generated_profile_id(id)) {
        return Err(AppError::new(
            ErrorCode::ValidationFailed,
            ErrorStage::Storage,
            "无效的配置缓存标识",
        ));
    }
    reject_reparse_points(caches_root)?;
    let entries = match fs::read_dir(caches_root) {
        Ok(entries) => entries,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(_) => {
            return Err(AppError::new(
                ErrorCode::Storage,
                ErrorStage::Storage,
                "无法读取缓存目录",
            ));
        }
    };
    let mut failed = false;
    for entry in entries {
        let Ok(entry) = entry else {
            failed = true;
            continue;
        };
        let name = entry.file_name();
        let Some((id, revision)) = name.to_str().and_then(|s| s.rsplit_once("-r")) else {
            continue;
        };
        if !profile_ids.iter().any(|s| s == id) || revision.parse::<u64>().is_err() {
            continue;
        }
        let path = entry.path();
        if reject_reparse_points(&path).is_err() {
            failed = true;
            continue;
        }
        remove_dir_forcing_writable(&path);
        if path.try_exists().unwrap_or(true) {
            failed = true;
        }
    }
    if failed {
        return Err(AppError::new(
            ErrorCode::Storage,
            ErrorStage::Storage,
            "部分受保护缓存未能清理",
        ));
    }
    Ok(())
}

fn remove_dir_forcing_writable(dir: &Path) {
    if let Ok(entries) = fs::read_dir(dir) {
        for entry in entries.flatten() {
            let p = entry.path();
            if reject_reparse_points(&p).is_err() {
                continue;
            }
            if p.is_dir() {
                remove_dir_forcing_writable(&p);
            } else if let Ok(meta) = fs::metadata(&p) {
                let mut perms = meta.permissions();
                if perms.readonly() {
                    // Windows read-only bit on helper-owned rule snapshots.
                    #[allow(clippy::permissions_set_readonly_false)]
                    perms.set_readonly(false);
                    let _ = fs::set_permissions(&p, perms);
                }
            }
        }
    }
    let _ = fs::remove_dir_all(dir);
}

#[cfg(test)]
mod purge_tests {
    use super::*;

    #[tokio::test]
    async fn purge_caches_removes_only_matching_valid_profile_dirs() {
        let dir = tempfile::tempdir().unwrap();
        let mut controller = HelperController::new(dir.path().to_path_buf()).unwrap();
        let target = "prf-0123456789abcdef0123456789abcdef";
        let other = "prf-fedcba9876543210fedcba9876543210";

        let target_r1 = dir.path().join("caches").join(format!("{target}-r1"));
        let target_r2 = dir.path().join("caches").join(format!("{target}-r2"));
        let other_r1 = dir.path().join("caches").join(format!("{other}-r1"));
        for p in [&target_r1, &target_r2, &other_r1] {
            fs::create_dir_all(p).unwrap();
            let db = p.join("cache.db");
            fs::write(&db, b"data").unwrap();
            let mut perms = fs::metadata(&db).unwrap().permissions();
            perms.set_readonly(true);
            fs::set_permissions(&db, perms).unwrap();
        }

        let bad = controller
            .handle_request(HelperRequest::PurgeCaches {
                profile_ids: vec!["../escape".into()],
            })
            .await;
        assert!(matches!(
            bad,
            HelperResponse::Error {
                error: AppError {
                    code: ErrorCode::ValidationFailed,
                    ..
                }
            }
        ));

        let ok = controller
            .handle_request(HelperRequest::PurgeCaches {
                profile_ids: vec![target.into()],
            })
            .await;
        assert!(matches!(ok, HelperResponse::CachesPurged));
        assert!(!target_r1.exists());
        assert!(!target_r2.exists());
        assert!(other_r1.join("cache.db").exists());
    }
}
