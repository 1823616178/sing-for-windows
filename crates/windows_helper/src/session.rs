use crate::clash_api::{ClashApiClient, LiveTrafficState};
use crate::win_job::ManagedKernelProcess;
use crate::win_net::{
    capture_network_baseline, check_tun_ready, verify_loopback_tcp_port_owner,
    verify_network_restored, NetworkBaseline,
};
use crate::win_sec::reject_reparse_points;
use chengliu_contract::{
    AppError, ErrorCode, ErrorStage, HelperRequest, HelperResponse, RecoveryItem, StagedRuleFile,
};
use chengliu_core_dist::{
    manifest_for, run_kernel_check, sha256_file, verify_and_extract_zip, verify_installed_binary,
    version_install_dir,
};
use chengliu_domain::{analyze_config_bytes, materialize_runtime_config, RuntimeMaterializePlan};
use chrono::Utc;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs;
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::{Duration, Instant};

const STARTUP_READINESS_TIMEOUT: Duration = Duration::from_secs(20);
const GRACEFUL_STOP_TIMEOUT: Duration = Duration::from_secs(5);

#[derive(Debug, Clone, Serialize, Deserialize)]
struct RecoveryLedger {
    session_id: String,
    profile_id: String,
    revision: u64,
    kernel_pid: u32,
    adapter_name: Option<String>,
    adapter_luid: Option<u64>,
    session_dir: String,
    started_at_ms: i64,
}

struct ActiveSession {
    _lease: fs::File,
    session_id: String,
    selector_tag: String,
    api_port: u16,
    probe_members: Vec<String>,
    adapter_name: Option<String>,
    adapter_luid: Option<u64>,
    test_no_tun: bool,
    session_dir: PathBuf,
    runtime_config_path: PathBuf,
    baseline: NetworkBaseline,
    process: ManagedKernelProcess,
    clash: ClashApiClient,
    traffic: Arc<LiveTrafficState>,
    traffic_shutdown: tokio::sync::watch::Sender<bool>,
    started_at: Instant,
}

/// Stateful controller inside the elevated helper process.
pub struct HelperController {
    protected_root: PathBuf,
    active: Option<ActiveSession>,
}

impl HelperController {
    pub fn new(protected_root: PathBuf) -> Result<Self, AppError> {
        reject_reparse_points(&protected_root)?;
        fs::create_dir_all(&protected_root).map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Privilege,
                "无法创建受保护运行目录",
            )
        })?;
        Ok(Self {
            protected_root,
            active: None,
        })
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
        match req {
            HelperRequest::Handshake { .. } => Err(AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "重复握手请求已拒绝",
            )),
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
                    test_no_tun,
                )
                .await
            }
            HelperRequest::SelectNode {
                session_id,
                group_tag,
                member_tag,
            } => {
                let sess = self.active.as_ref().ok_or_else(|| {
                    AppError::new(
                        ErrorCode::ControlApiLost,
                        ErrorStage::ControlApi,
                        "当前没有活动连接会话",
                    )
                })?;
                if sess.session_id != session_id {
                    return Err(AppError::new(
                        ErrorCode::OperationCancelled,
                        ErrorStage::ControlApi,
                        "会话标识已过期，已拒绝切换请求",
                    ));
                }
                if group_tag != sess.selector_tag {
                    return Err(AppError::new(
                        ErrorCode::SelectorMemberMissing,
                        ErrorStage::ControlApi,
                        "目标选择组与当前会话不匹配",
                    ));
                }
                let snap = sess.clash.select_member(&group_tag, &member_tag).await?;
                Ok(HelperResponse::NodeSelected {
                    session_id,
                    group_tag: snap.group_tag,
                    active_node: snap.active_node,
                    members: snap.members,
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
            HelperRequest::QueryStatus { session_id } => {
                let sess = self.active.as_ref().ok_or_else(|| {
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
                let alive = sess.process.is_alive();
                let logs = sess.process.drain_logs();
                let selector = if alive {
                    sess.clash.get_selector(&sess.selector_tag).await.ok()
                } else {
                    None
                };
                let api_ok = selector.is_some();
                let traffic_ok = api_ok && sess.traffic.healthy.load(Ordering::SeqCst);
                Ok(HelperResponse::StatusReport {
                    session_id,
                    alive,
                    control_api_healthy: api_ok,
                    active_group: selector.as_ref().map(|s| s.group_tag.clone()),
                    active_node: selector.as_ref().map(|s| s.active_node.clone()),
                    members: selector.map(|s| s.members).unwrap_or_default(),
                    download_bps: traffic_ok
                        .then(|| sess.traffic.download_bps.load(Ordering::SeqCst)),
                    upload_bps: traffic_ok.then(|| sess.traffic.upload_bps.load(Ordering::SeqCst)),
                    elapsed_secs: sess.started_at.elapsed().as_secs(),
                    recent_logs: logs,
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
        }
    }
}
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
