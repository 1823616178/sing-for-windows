use crate::downloader::{
    fetch_safe_bytes, stage_rule_sets, to_rule_hash_entries, DEFAULT_FETCH_TIMEOUT,
};
use crate::runtime_trait::{KernelRuntime, StartSessionArgs};
use chengliu_contract::{
    AppError, AppEvent, AppSnapshot, AppUpdateInfo, ConnectionPhase, CoreInfo, ErrorCode,
    ErrorStage, ImportPreview, LocalProxyRoutingMode, LogEntry, LogLevel, PlatformCapabilities,
    ProfileSourceKind, ProfileSummary, ProxyMode, ReachabilityState, RecoveryItem, RuleHashEntry,
    RuleStageStatus, StageResult, StagedRuleFile, StartupFailure, TrafficPoint, UserPreferences,
    DEFAULT_LOCAL_PROXY_PORT, MAX_LOG_ENTRIES, MAX_TRAFFIC_POINTS, MIN_LOCAL_PROXY_PORT,
};
use chengliu_core_dist::{
    cleanup_other_core_versions, cleanup_other_staged_zips, current_manifest,
    default_bundled_core_dir, download_official_zip, find_bundled_core_zip,
    inspect_core_with_bundled, verify_and_extract_zip, version_install_dir, TrustedCoreRelease,
};
use chengliu_domain::{
    analyze_config_bytes_with_trusted_origin, diff_profile_summaries, materialize_runtime_config,
    redact_text, redact_url_for_display, AnalyzedConfig, RuntimeMaterializePlan,
    SessionCoordinator, MAX_CONFIG_BYTES,
};
use chengliu_storage::{
    EphemeralHandoffFile, ProfileRevisionRecord, ProfileStore, StoredIndex, StoredProfileRecord,
};
use chrono::Utc;
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::fs;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use tokio::sync::broadcast;
use uuid::Uuid;

#[derive(Debug, Clone, Default)]
pub struct AppConfig {
    pub allow_loopback_urls_for_tests: bool,
    /// Terminal clients offer explicit consent for HTTP subscriptions and rules.
    pub require_http_consent: bool,
    pub test_no_tun: bool,
    pub assume_core_ready_for_tests: bool,
    pub bundled_core_dir: Option<PathBuf>,
    pub update_repo_url: Option<String>,
    pub current_app_version_override: Option<String>,
}

#[derive(Clone)]
enum SourceSecret {
    Url(String),
    Portal(portal::Session),
    PortalChange(portal::Change),
}

impl SourceSecret {
    fn save(&self, store: &ProfileStore, id: &str) -> Result<(), AppError> {
        match self {
            Self::Url(url) => store.write_source_url(id, url),
            Self::Portal(session) => store.write_portal_session(id, session),
            Self::PortalChange(change) => {
                let mut session: portal::Session = store.read_portal_session(id)?;
                session.apply_change(change);
                store.write_portal_session(id, &session)
            }
        }
    }
}

pub(super) fn portal_trusted_origin(
    kind: ProfileSourceKind,
    source_host: Option<&str>,
    source_is_http: bool,
) -> Option<String> {
    if kind != ProfileSourceKind::SbmPortal {
        return None;
    }
    source_host
        .filter(|h| !h.is_empty())
        .map(|h| format!("{}://{h}", if source_is_http { "http" } else { "https" }))
}

#[derive(Clone)]
struct PendingPreview {
    source_kind: ProfileSourceKind,
    source_secret: Option<SourceSecret>,
    source_host: Option<String>,
    source_is_http: bool,
    raw_bytes: Arc<Vec<u8>>,
    analyzed: Arc<AnalyzedConfig>,
    target_profile_id: Option<String>,
}

#[derive(Clone)]
struct PendingStaged {
    source_kind: ProfileSourceKind,
    source_secret: Option<SourceSecret>,
    source_host: Option<String>,
    source_is_http: bool,
    raw_bytes: Arc<Vec<u8>>,
    analyzed: Arc<AnalyzedConfig>,
    rule_hashes: Vec<RuleHashEntry>,
    kernel_check_passed: bool,
    target_profile_id: Option<String>,
}

struct AppInner {
    seq: u64,
    control_epoch: u64,
    coordinator: SessionCoordinator,
    index: StoredIndex,
    // The SBM session is independent of the profile used by the proxy.
    portal_profile_id: Option<String>,
    // Reuse the account overview for its immediately following conditional download.
    portal_catalog: Option<(String, u64, Result<portal::NodeCatalog, AppError>)>,
    summaries: HashMap<String, ProfileSummary>,
    running: Option<ProfileSummary>,
    // Keep endpoints private and pinned to the running revision, outside snapshots.
    running_servers: HashMap<String, String>,
    preferences: UserPreferences,
    core: CoreInfo,
    active_group: Option<String>,
    active_node: Option<String>,
    active_proxy_mode: Option<ProxyMode>,
    active_routing_mode: Option<LocalProxyRoutingMode>,
    active_local_proxy_port: Option<u16>,
    active_bypass_local_addresses: Option<bool>,
    active_ip_routing: Option<chengliu_contract::IpRouting>,
    active_app_routing: Option<chengliu_contract::AppRouting>,
    system_proxy_active: bool,
    control_api_healthy: bool,
    reachability: ReachabilityState,
    auto_reconnect_attempts: u32,
    last_auto_reconnect_at: Option<std::time::Instant>,
    connected_since_ms: Option<i64>,
    elapsed_secs: u64,
    download_bps: Option<u64>,
    upload_bps: Option<u64>,
    traffic_totals: chengliu_contract::TrafficTotals,
    traffic_history: VecDeque<TrafficPoint>,
    logs: VecDeque<LogEntry>,
    startup_diagnostics: VecDeque<LogEntry>,
    last_error: Option<AppError>,
    recovery_items: Vec<RecoveryItem>,
    recovery_checked_at_ms: Option<i64>,
    app_version: String,
    app_update: AppUpdateInfo,
    capabilities: PlatformCapabilities,
    previews: HashMap<String, Arc<PendingPreview>>,
    waiting_login: Option<portal::WaitingLogin>,
    pending_portal_revocations: Vec<portal::Session>,
    staged: HashMap<String, Arc<PendingStaged>>,
}

fn cleanup_error() -> RecoveryItem {
    RecoveryItem {
        category: "ipc".into(),
        identifier: "cleanup".into(),
        description: "未能确认后台助手的清理结果，请重新检查网络设置".into(),
        owned_by_session: true,
        modified_externally: false,
    }
}

fn fallback_cleanup_item(mode: ProxyMode) -> RecoveryItem {
    match mode {
        ProxyMode::Tun => RecoveryItem {
            category: "tun_ledger".into(),
            identifier: "cleanup".into(),
            description: "未能确认全局网卡（TUN）是否已清理干净，请检查虚拟网卡、路由和 DNS 设置"
                .into(),
            owned_by_session: true,
            modified_externally: false,
        },
        ProxyMode::LocalProxy => RecoveryItem {
            category: "system_proxy".into(),
            identifier: "cleanup".into(),
            description: "未能确认本地代理是否已关闭干净，请重新检查 Windows 系统代理设置".into(),
            owned_by_session: true,
            modified_externally: false,
        },
    }
}

fn lifecycle_busy() -> AppError {
    AppError::new(
        ErrorCode::Busy,
        ErrorStage::Recovery,
        "当前正在连接或清理网络中，请稍候再试",
    )
    .retryable(true)
}

impl AppInner {
    fn clear_live(&mut self) {
        self.running = None;
        self.running_servers.clear();
        self.active_group = None;
        self.active_node = None;
        self.active_proxy_mode = None;
        self.active_routing_mode = None;
        self.active_local_proxy_port = None;
        self.active_bypass_local_addresses = None;
        self.active_ip_routing = None;
        self.active_app_routing = None;
        self.system_proxy_active = false;
        self.control_api_healthy = false;
        self.reachability = ReachabilityState::Unchecked;
        self.connected_since_ms = None;
        self.elapsed_secs = 0;
        self.download_bps = None;
        self.upload_bps = None;
        self.traffic_history.clear();
        self.traffic_totals = Default::default();
    }
}

pub struct AppService {
    store: ProfileStore,
    runtime: Arc<dyn KernelRuntime>,
    cfg: AppConfig,
    inner: Arc<Mutex<AppInner>>,
    events: broadcast::Sender<AppEvent>,
    lifecycle: Arc<tokio::sync::Mutex<()>>,
    portal_auth: tokio::sync::Mutex<()>,
    portal_quota: tokio::sync::Mutex<()>,
    startup_failures: Mutex<Vec<StartupFailure>>,
}

impl AppService {
    pub fn new(
        store: ProfileStore,
        runtime: Arc<dyn KernelRuntime>,
        cfg: AppConfig,
    ) -> Result<Arc<Self>, AppError> {
        Self::open(store, runtime, cfg, false)
    }

    /// Does not provision a core, invalidate portal sessions or run recovery.
    pub fn offline_snapshot(
        store: ProfileStore,
        runtime: Arc<dyn KernelRuntime>,
    ) -> Result<AppSnapshot, AppError> {
        Ok(Self::open(store, runtime, AppConfig::default(), true)?.get_snapshot())
    }

    fn open(
        store: ProfileStore,
        runtime: Arc<dyn KernelRuntime>,
        cfg: AppConfig,
        inspecting: bool,
    ) -> Result<Arc<Self>, AppError> {
        let mut index = store.load_index()?;
        // Older builds could append the same revision twice after rollback.
        // The last record corresponds to the last write of the encrypted blob.
        let mut summaries = HashMap::new();
        for rec in &mut index.profiles {
            rec.revisions.reverse();
            let mut seen = std::collections::HashSet::new();
            rec.revisions.retain(|r| seen.insert(r.revision));
            rec.revisions.reverse();
            profiles::remap_preference(rec);
            if let Ok(summary) = load_summary(rec, &store, cfg.allow_loopback_urls_for_tests) {
                summaries.insert(rec.id.clone(), summary);
            }
        }
        let portal_profile_id = portal::restore_login(&store, &index, &summaries, !inspecting)?;
        let preferences = store.load_preferences();
        let manifest = current_manifest();
        let bundled_dir = cfg
            .bundled_core_dir
            .clone()
            .or_else(default_bundled_core_dir);
        let mut core =
            inspect_core_with_bundled(manifest, &store.cores_dir(), bundled_dir.as_deref());
        let mut bundled_provision_outcome: Option<Result<(), ErrorCode>> = None;
        if !inspecting && !core.verified && !cfg.assume_core_ready_for_tests {
            if let Some(zip_path) = bundled_dir
                .as_deref()
                .and_then(|dir| find_bundled_core_zip(manifest, dir))
            {
                match verify_and_extract_zip(manifest, &zip_path, &store.cores_dir()) {
                    Ok(_) => {
                        cleanup_other_core_versions(&store.cores_dir(), manifest);
                        if let Some(staging_parent) =
                            store.core_zip_staging_path(manifest.zip_name).parent()
                        {
                            cleanup_other_staged_zips(staging_parent, manifest);
                        }
                        core = inspect_core_with_bundled(
                            manifest,
                            &store.cores_dir(),
                            bundled_dir.as_deref(),
                        );
                        bundled_provision_outcome = Some(Ok(()));
                    }
                    Err(err) => {
                        bundled_provision_outcome = Some(Err(err.code));
                    }
                }
            }
        }
        if cfg.assume_core_ready_for_tests {
            core.installed = true;
            core.verified = true;
            core.installed_version = Some(manifest.version.to_string());
            core.installed_arch = Some(manifest.platform_arch());
        }

        let app_version = cfg
            .current_app_version_override
            .clone()
            .unwrap_or_else(|| env!("CARGO_PKG_VERSION").to_string());
        let release_page_url = chengliu_contract::DEFAULT_RELEASE_PAGE_URL.to_string();
        let (events, _) = broadcast::channel(256);
        let failures = store.load_startup_failures();
        let startup_diagnostics = logs::restore_failures(&failures);
        let capabilities = runtime.platform_capabilities();
        let mut inner = AppInner {
            seq: 1 + failures.len() as u64,
            control_epoch: 0,
            coordinator: SessionCoordinator::default(),
            index,
            portal_profile_id,
            portal_catalog: None,
            summaries,
            running: None,
            running_servers: HashMap::new(),
            preferences,
            core,
            active_group: None,
            active_node: None,
            active_proxy_mode: None,
            active_routing_mode: None,
            active_local_proxy_port: None,
            active_bypass_local_addresses: None,
            active_ip_routing: None,
            active_app_routing: None,
            system_proxy_active: false,
            control_api_healthy: false,
            reachability: ReachabilityState::Unchecked,
            auto_reconnect_attempts: 0,
            last_auto_reconnect_at: None,
            connected_since_ms: None,
            elapsed_secs: 0,
            download_bps: None,
            upload_bps: None,
            traffic_totals: Default::default(),
            traffic_history: VecDeque::with_capacity(MAX_TRAFFIC_POINTS),
            logs: startup_diagnostics.clone(),
            startup_diagnostics,
            last_error: None,
            recovery_items: Vec::new(),
            recovery_checked_at_ms: None,
            app_version: app_version.clone(),
            app_update: AppUpdateInfo::idle(app_version, release_page_url),
            capabilities,
            previews: HashMap::new(),
            waiting_login: None,
            pending_portal_revocations: Vec::new(),
            staged: HashMap::new(),
        };
        recompute_prerequisites(&mut inner);

        let svc = Arc::new(Self {
            store,
            runtime,
            cfg,
            inner: Arc::new(Mutex::new(inner)),
            events,
            lifecycle: Arc::default(),
            portal_auth: Default::default(),
            portal_quota: Default::default(),
            startup_failures: Mutex::new(failures),
        });
        if inspecting {
            return Ok(svc);
        }
        svc.push_log(LogLevel::Info, "澄流已启动，本地配置与状态已加载");
        match bundled_provision_outcome {
            Some(Ok(())) => svc.push_log(
                LogLevel::Info,
                "已从内置发行包自动校验并就绪代理核心（sing-box）",
            ),
            Some(Err(code)) => svc.push_log(LogLevel::Warn, Diagnostic::CoreFailure(code)),
            None => {}
        }
        Ok(svc)
    }

    pub(super) fn bundled_core_dir(&self) -> Option<PathBuf> {
        self.cfg
            .bundled_core_dir
            .clone()
            .or_else(default_bundled_core_dir)
    }

    pub(super) fn find_bundled_core_zip(&self, manifest: &TrustedCoreRelease) -> Option<PathBuf> {
        self.bundled_core_dir()
            .as_deref()
            .and_then(|dir| find_bundled_core_zip(manifest, dir))
    }

    pub fn subscribe_events(&self) -> broadcast::Receiver<AppEvent> {
        self.events.subscribe()
    }

    pub fn get_snapshot(&self) -> AppSnapshot {
        let inner = self.inner.lock().unwrap();
        build_snapshot(&inner)
    }
}
mod connect;
mod core;
mod geo;
mod monitor;
mod portal;
pub use portal::LoginStep;
mod preview;
mod profiles;
mod reset;
mod rules;
mod session;
pub use session::ProbeBatch;
mod update;
impl AppService {
    pub fn update_preferences(
        &self,
        mut prefs: UserPreferences,
    ) -> Result<UserPreferences, AppError> {
        prefs.ip_routing = chengliu_domain::config::normalize_ip_routing(&prefs.ip_routing)?;
        prefs.app_routing = chengliu_domain::config::normalize_app_routing(&prefs.app_routing)?;
        let local_proxy_port = if prefs.local_proxy_port < MIN_LOCAL_PROXY_PORT {
            DEFAULT_LOCAL_PROXY_PORT
        } else {
            prefs.local_proxy_port
        };
        let mut dismissed_public_announcements = Vec::new();
        for token in prefs.dismissed_public_announcements {
            let trimmed = token.trim();
            if !trimmed.is_empty()
                && trimmed.len() <= 96
                && !dismissed_public_announcements.iter().any(|x| x == trimmed)
            {
                dismissed_public_announcements.push(trimmed.to_owned());
            }
        }
        if dismissed_public_announcements.len() > 50 {
            let keep_from = dismissed_public_announcements.len() - 50;
            dismissed_public_announcements.drain(0..keep_from);
        }
        let clamped = UserPreferences {
            portal_base_url: prefs
                .portal_base_url
                .as_deref()
                .map(portal::portal_origin)
                .transpose()?,
            sidebar_width: prefs.sidebar_width.clamp(180.0, 480.0),
            local_proxy_port,
            dismissed_public_announcements,
            ..prefs
        };
        let changed = {
            let mut inner = self.inner.lock().unwrap();
            if inner.preferences == clamped {
                false
            } else {
                self.store.save_preferences(&clamped)?;
                inner.preferences = clamped.clone();
                true
            }
        };
        if changed {
            self.emit_snapshot();
        }
        Ok(clamped)
    }

    pub async fn list_windows_apps(
        &self,
    ) -> Result<Vec<chengliu_contract::WindowsAppEntry>, AppError> {
        #[cfg(windows)]
        {
            tokio::task::spawn_blocking(chengliu_windows_runtime::discover_windows_apps)
                .await
                .map_err(|_| {
                    AppError::new(
                        ErrorCode::Internal,
                        ErrorStage::Internal,
                        "扫描本机软件列表失败",
                    )
                })
        }
        #[cfg(not(windows))]
        {
            self.runtime.list_local_apps().await
        }
    }
}
mod logs;
use logs::Diagnostic;

use snapshot::*;
mod snapshot;
