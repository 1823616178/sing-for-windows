use serde::{Deserialize, Serialize};
use thiserror::Error;

/// Versioned IPC protocol between unprivileged runtime and elevated helper.
pub const IPC_PROTOCOL_VERSION: u32 = 5;
/// Windows on-demand restricted TUN service name registered by the per-machine MSI.
pub const TUN_SERVICE_NAME: &str = "ChengliuTunService";
/// Single-instance restricted Named Pipe hosted by the on-demand TUN service.
pub const TUN_SERVICE_PIPE_NAME: &str = r"\\.\pipe\chengliu-tun-service-v5";
pub const PROBE_BATCH_LIMIT: usize = 6;
pub const DEFAULT_LOCAL_PROXY_PORT: u16 = 3067;
pub const MIN_LOCAL_PROXY_PORT: u16 = 1024;

fn default_network_healthy() -> bool {
    true
}
pub const MAX_LOCAL_PROXY_PORT: u16 = 65535;

/// Strict upper bound on any single IPC frame (4 MiB).
pub const MAX_IPC_FRAME_BYTES: usize = 4 * 1024 * 1024;

/// Maximum ring-buffer log entries held in memory.
pub const MAX_LOG_ENTRIES: usize = 500;

/// Maximum traffic history points (60 seconds @ 1 Hz).
pub const MAX_TRAFFIC_POINTS: usize = 60;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorStage {
    Core,
    Import,
    Parse,
    Validate,
    Whitelist,
    RuleStage,
    Check,
    Privilege,
    Launch,
    Readiness,
    ControlApi,
    Disconnect,
    Recovery,
    Update,
    Storage,
    Internal,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    CoreMissing,
    CoreIntegrityFailed,
    CoreArchMismatch,
    CoreVersionMismatch,
    InputTooLarge,
    InputNotUtf8,
    InputHtmlResponse,
    JsonDuplicateKey,
    JsonTooDeep,
    JsonInvalid,
    PortalSignedOut,
    PortalSessionExpired,
    UrlInvalid,
    UrlPlaintextRequiresConsent,
    UrlUserinfoForbidden,
    UrlSsrfBlocked,
    UrlRedirectLimitExceeded,
    UrlHttpsDowngrade,
    ValidationFailed,
    WhitelistBlocked,
    RuleSetPartialFailure,
    RuleSetConsentStale,
    KernelCheckFailed,
    RevisionConflict,
    ElevationDenied,
    ElevationFailed,
    IpcAuthFailed,
    IpcDisconnected,
    PortConflict,
    ReadinessTimeout,
    KernelExited,
    ControlApiLost,
    SelectorMemberMissing,
    ProfileNotFound,
    ProfileActiveCannotDelete,
    RecoveryPending,
    UpdateCheckFailed,
    UpdateIntegrityFailed,
    UpdateLaunchFailed,
    OperationCancelled,
    Busy,
    Storage,
    Internal,
}

// Only closed enums and numbers cross the diagnostic boundary. Never attach
// raw HTTP bodies, node tags, URLs, process output or configuration strings.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProbeIssue {
    Timeout,
    Connect,
    Transport,
    Http(u16),
    InvalidResponse,
    SelectorMissing,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ReadinessStep {
    ControlPort,
    PortLookup,
    PortConflict,
    Version(ProbeIssue),
    Selector(ProbeIssue),
    NetworkQuery,
    AdapterMissing,
    AdapterDown,
    RouteMissing,
    DnsMissing,
    MixedPort,
    MixedPortConflict,
    MixedPortLookup,
    ReadMode,
    SetMode,
}

/// A slow startup task explicitly reported by the kernel. Never persist its
/// raw description, which may contain user-configured inbound tags.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SlowStartupTask {
    TunOpen,
    TunStack,
    TunInterface,
    Inbound,
    ClashServer,
}

/// Classified kernel error categories. Never attach raw kernel lines,
/// domains, node tags, or configuration text across the diagnostic boundary.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum KernelErrorKind {
    PermissionDenied,
    TunDriverOrAdapter,
    RouteOrDnsConfig,
    PortInUse,
    RuleSetLoad,
    ConfigInvalid,
    UpstreamOrTls,
    DnsResolve,
    ProcessCrash,
    MissingDependency,
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReadinessReport {
    pub step: ReadinessStep,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub slow_task: Option<SlowStartupTask>,
    pub elapsed_ms: u64,
    pub attempts: u32,
    pub port_ready_ms: Option<u64>,
    pub api_ready_ms: Option<u64>,
    pub exited: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<u32>,
    pub warnings: u32,
    pub errors: u32,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub error_kinds: Vec<KernelErrorKind>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub recent_log_lines: Vec<String>,
    #[serde(default)]
    pub dropped_log_lines: u64,
}

pub const MAX_STARTUP_FAILURES: usize = 20;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StartupFailure {
    pub timestamp_ms: i64,
    pub mode: ProxyMode,
    pub stage: ErrorStage,
    pub code: ErrorCode,
    pub report: Option<ReadinessReport>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Error)]
#[error("[{code:?}@{stage:?}] {user_message}")]
pub struct AppError {
    pub code: ErrorCode,
    pub stage: ErrorStage,
    pub field_path: Option<String>,
    pub retryable: bool,
    pub user_message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub readiness: Option<Box<ReadinessReport>>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub residual_items: Vec<RecoveryItem>,
}

impl AppError {
    pub fn new(code: ErrorCode, stage: ErrorStage, user_message: impl Into<String>) -> Self {
        Self {
            code,
            stage,
            field_path: None,
            retryable: false,
            user_message: user_message.into(),
            readiness: None,
            residual_items: Vec::new(),
        }
    }

    pub fn with_readiness(mut self, report: ReadinessReport) -> Self {
        self.readiness = Some(Box::new(report));
        self
    }

    pub fn with_residuals(mut self, residual_items: Vec<RecoveryItem>) -> Self {
        self.residual_items = residual_items;
        self
    }

    pub fn with_field(mut self, field_path: impl Into<String>) -> Self {
        self.field_path = Some(field_path.into());
        self
    }

    pub fn retryable(mut self, retryable: bool) -> Self {
        self.retryable = retryable;
        self
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ConnectionPhase {
    MissingCore,
    MissingProfile,
    ProfileNeedsReview,
    Disconnected,
    Preparing,
    AwaitingElevation,
    Starting,
    Connected,
    ControlApiLost,
    Disconnecting,
    Failed,
    RecoveryPending,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ReachabilityState {
    Unchecked,
    Available,
    Unreachable,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LogLevel {
    Info,
    Warn,
    Error,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LogEntry {
    pub seq: u64,
    pub timestamp_ms: i64,
    pub level: LogLevel,
    pub message: String,
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct TrafficTotals {
    pub down: u64,
    pub up: u64,
}

impl TrafficTotals {
    pub fn add_sample(&mut self, point: &TrafficPoint) {
        self.down = self.down.saturating_add(point.download_bps);
        self.up = self.up.saturating_add(point.upload_bps);
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TrafficPoint {
    pub timestamp_ms: i64,
    pub download_bps: u64,
    pub upload_bps: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UpdateCheckStatus {
    #[default]
    Idle,
    UpToDate,
    UpdateAvailable,
    Downloaded,
    Error,
}

pub const DEFAULT_RELEASE_PAGE_URL: &str = "https://github.com/1823616178/sing-for-windows/releases";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppUpdateInfo {
    pub current_version: String,
    #[serde(default)]
    pub status: UpdateCheckStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub checked_at_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latest_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub release_tag: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub release_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub release_notes: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub published_at: Option<String>,
    #[serde(default = "default_release_page_url")]
    pub release_page_url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub asset_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub asset_download_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub asset_size_bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub asset_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub downloaded_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

fn default_app_version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}

fn default_release_page_url() -> String {
    DEFAULT_RELEASE_PAGE_URL.to_string()
}

impl Default for AppUpdateInfo {
    fn default() -> Self {
        Self::idle(default_app_version(), default_release_page_url())
    }
}

impl AppUpdateInfo {
    pub fn idle(current_version: impl Into<String>, release_page_url: impl Into<String>) -> Self {
        Self {
            current_version: current_version.into(),
            status: UpdateCheckStatus::Idle,
            checked_at_ms: None,
            latest_version: None,
            release_tag: None,
            release_name: None,
            release_notes: None,
            published_at: None,
            release_page_url: release_page_url.into(),
            asset_name: None,
            asset_download_url: None,
            asset_size_bytes: None,
            asset_sha256: None,
            downloaded_path: None,
            message: None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CoreInfo {
    pub target_version: String,
    pub target_arch: String,
    pub installed: bool,
    pub verified: bool,
    #[serde(default)]
    pub bundled: bool,
    pub installed_version: Option<String>,
    pub installed_arch: Option<String>,
    pub exe_sha256: String,
    pub zip_sha256: String,
    pub source_url: String,
    pub download_size_bytes: u64,
    pub build_tags: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProfileSourceKind {
    LocalFile,
    RemoteUrl,
    SbmPortal,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PortalNodeInfo {
    pub profile_id: String,
    pub display_name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NodeSummary {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub portal: Option<PortalNodeInfo>,
    pub tag: String,
    pub protocol: String,
    pub transport_summary: String,
    pub is_default: bool,
    pub is_selected: bool,
    pub is_active: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RuleStageStatus {
    Pending,
    Staged,
    Failed,
    Unsupported,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RuleSourceSummary {
    pub tag: String,
    pub format: String,
    pub is_remote: bool,
    pub is_http: bool,
    pub host: Option<String>,
    pub url_redacted: Option<String>,
    pub http_client: Option<String>,
    pub can_stage_equivalently: bool,
    pub sha256: Option<String>,
    pub size_bytes: Option<u64>,
    pub status: RuleStageStatus,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ValidationIssue {
    pub field_path: String,
    pub blocking: bool,
    pub message: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProfileSummary {
    pub id: String,
    pub name: String,
    pub source_kind: ProfileSourceKind,
    pub source_host: Option<String>,
    pub source_is_http: bool,
    pub revision: u64,
    pub last_good_revision: Option<u64>,
    pub has_rollback: bool,
    pub is_active: bool,
    pub raw_sha256: String,
    pub rules_ready: bool,
    pub check_passed: bool,
    pub can_activate: bool,
    pub has_http_rules: bool,
    pub node_count: u32,
    pub rule_set_count: u32,
    pub route_rule_count: u32,
    pub dns_server_count: u32,
    pub http_client_count: u32,
    pub tun_interface_name: Option<String>,
    pub auto_route: bool,
    pub strict_route: bool,
    pub selector_tag: Option<String>,
    pub interrupt_exist_connections: bool,
    pub default_node: Option<String>,
    pub preferred_node: Option<String>,
    #[serde(default)]
    pub requires_node_selection: bool,
    pub nodes: Vec<NodeSummary>,
    pub rule_sources: Vec<RuleSourceSummary>,
    pub stripped_fields: Vec<String>,
    pub warnings: Vec<String>,
    pub blocking_issues: Vec<ValidationIssue>,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ImportPreview {
    pub preview_id: String,
    pub suggested_name: String,
    pub source_kind: ProfileSourceKind,
    pub source_is_http: bool,
    pub raw_sha256: String,
    pub summary: ProfileSummary,
    pub risks: Vec<String>,
    pub can_stage_rules: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RuleHashEntry {
    pub tag: String,
    pub sha256: String,
    pub size_bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StageResult {
    pub staged_id: String,
    pub preview_id: String,
    pub raw_sha256: String,
    pub staged_count: u32,
    pub total_count: u32,
    pub rule_hashes: Vec<RuleHashEntry>,
    pub changed_rules: Vec<String>,
    pub kernel_check_passed: bool,
    pub kernel_check_message: String,
    pub diff_summary: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RecoveryItem {
    pub category: String,
    pub identifier: String,
    pub description: String,
    pub owned_by_session: bool,
    pub modified_externally: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProxyMode {
    #[default]
    LocalProxy,
    Tun,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LocalProxyRoutingMode {
    #[default]
    Rule,
    Global,
    Direct,
}

impl LocalProxyRoutingMode {
    pub fn as_clash_mode(self) -> &'static str {
        match self {
            Self::Rule => "rule",
            Self::Global => "global",
            Self::Direct => "direct",
        }
    }

    pub fn from_clash_mode(raw: &str) -> Option<Self> {
        if raw.eq_ignore_ascii_case("global") {
            Some(Self::Global)
        } else if raw.eq_ignore_ascii_case("direct") {
            Some(Self::Direct)
        } else if raw.eq_ignore_ascii_case("rule") {
            Some(Self::Rule)
        } else {
            None
        }
    }
}

fn default_local_proxy_port() -> u16 {
    DEFAULT_LOCAL_PROXY_PORT
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum IpTarget {
    Direct,
    Proxy,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct IpRule {
    pub cidr: String,
    pub target: IpTarget,
}

#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct IpRouting {
    pub rules: Vec<IpRule>,
    /// None continues through the profile's original route rules and final.
    pub fallback: Option<IpTarget>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AppRuleTarget {
    Direct,
    Proxy,
    Block,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AppMatchKind {
    #[default]
    ProcessName,
    ProcessPath,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppRule {
    /// Executable filename (e.g. `chrome.exe`) or full path (e.g. `C:\...\chrome.exe`).
    pub value: String,
    #[serde(default)]
    pub match_kind: AppMatchKind,
    pub target: AppRuleTarget,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
}

#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppRouting {
    #[serde(default)]
    pub rules: Vec<AppRule>,
    /// None continues through IP routing / original profile rules.
    /// Some(Direct) acts as whitelist mode (only Proxy-matched apps use proxy; unmatched apps go Direct).
    /// Some(Proxy) routes all unmatched apps through the active proxy selector.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fallback: Option<IpTarget>,
}

/// Discovered Windows application or running process for the Per-App picker.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowsAppEntry {
    pub process_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub process_path: Option<String>,
    pub display_name: String,
    #[serde(default)]
    pub running: bool,
    #[serde(default)]
    pub is_system: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct UserPreferences {
    pub high_contrast: bool,
    pub sidebar_width: f64,
    pub sidebar_collapsed: bool,
    pub close_to_tray: bool,
    pub close_notice_shown: bool,
    #[serde(default)]
    pub portal_auto_save: bool,
    #[serde(default)]
    pub portal_base_url: Option<String>,
    #[serde(default)]
    pub auto_reconnect: bool,
    #[serde(default = "default_true")]
    pub auto_apply_config: bool,
    #[serde(default)]
    pub proxy_mode: ProxyMode,
    #[serde(default)]
    pub local_proxy_routing_mode: LocalProxyRoutingMode,
    #[serde(default)]
    pub ip_routing: IpRouting,
    #[serde(default)]
    pub app_routing: AppRouting,
    #[serde(default = "default_local_proxy_port")]
    pub local_proxy_port: u16,
    #[serde(default = "default_true")]
    pub auto_set_system_proxy: bool,
    #[serde(default = "default_true")]
    pub bypass_local_addresses: bool,
    #[serde(default = "default_true")]
    pub auto_check_updates: bool,
    #[serde(default)]
    pub dismissed_public_announcements: Vec<String>,
}

impl Default for UserPreferences {
    fn default() -> Self {
        Self {
            high_contrast: false,
            sidebar_width: 244.0,
            sidebar_collapsed: false,
            close_to_tray: true,
            close_notice_shown: false,
            portal_auto_save: false,
            portal_base_url: None,
            auto_reconnect: false,
            auto_apply_config: true,
            proxy_mode: ProxyMode::LocalProxy,
            local_proxy_routing_mode: LocalProxyRoutingMode::Rule,
            ip_routing: IpRouting::default(),
            app_routing: AppRouting::default(),
            local_proxy_port: DEFAULT_LOCAL_PROXY_PORT,
            auto_set_system_proxy: true,
            bypass_local_addresses: true,
            auto_check_updates: true,
            dismissed_public_announcements: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PlatformCapabilities {
    pub supports_tun: bool,
    #[serde(default = "default_true")]
    pub supports_local_proxy: bool,
    pub supports_live_select: bool,
    pub supports_traffic: bool,
    pub can_install_core: bool,
    pub supports_tray: bool,
    #[serde(default)]
    pub tun_service_installed: bool,
}

impl PlatformCapabilities {
    pub fn windows_desktop() -> Self {
        Self {
            supports_tun: true,
            supports_local_proxy: true,
            supports_live_select: true,
            supports_traffic: true,
            can_install_core: true,
            supports_tray: true,
            tun_service_installed: false,
        }
    }

    pub fn linux_tui(supports_tun: bool) -> Self {
        Self {
            supports_tun,
            supports_local_proxy: true,
            supports_live_select: true,
            supports_traffic: true,
            can_install_core: true,
            supports_tray: false,
            tun_service_installed: false,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AppSnapshot {
    pub seq: u64,
    pub operation_id: Option<String>,
    pub session_id: Option<String>,
    pub phase: ConnectionPhase,
    pub reachability: ReachabilityState,
    pub core: CoreInfo,
    pub active_profile_id: Option<String>,
    #[serde(default)]
    pub portal_profile_id: Option<String>,
    pub profiles: Vec<ProfileSummary>,
    /// Set only if the running session uses an older revision than the saved one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub running_profile: Option<ProfileSummary>,
    pub active_group: Option<String>,
    pub active_node: Option<String>,
    pub preferred_node: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_proxy_mode: Option<ProxyMode>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_routing_mode: Option<LocalProxyRoutingMode>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_local_proxy_port: Option<u16>,
    #[serde(default)]
    pub active_bypass_local_addresses: Option<bool>,
    #[serde(default)]
    pub active_ip_routing: Option<IpRouting>,
    #[serde(default)]
    pub active_app_routing: Option<AppRouting>,
    #[serde(default)]
    pub cleanup_required: bool,
    #[serde(default)]
    pub system_proxy_active: bool,
    pub control_api_healthy: bool,
    pub connected_since_ms: Option<i64>,
    pub elapsed_secs: u64,
    pub download_bps: Option<u64>,
    pub upload_bps: Option<u64>,
    /// Estimated session totals from per-second kernel samples, including delayed samples.
    #[serde(default)]
    pub traffic_totals: TrafficTotals,
    pub traffic_history: Vec<TrafficPoint>,
    pub logs: Vec<LogEntry>,
    /// Most recent startup failures, independent of runtime log rotation.
    #[serde(default)]
    pub startup_diagnostics: Vec<LogEntry>,
    pub last_error: Option<AppError>,
    pub recovery_items: Vec<RecoveryItem>,
    pub recovery_checked_at_ms: Option<i64>,
    #[serde(default = "default_app_version")]
    pub app_version: String,
    #[serde(default)]
    pub app_update: AppUpdateInfo,
    pub preferences: UserPreferences,
    pub capabilities: PlatformCapabilities,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ClearAllDataResult {
    pub snapshot: AppSnapshot,
    pub had_portal_session: bool,
    pub portal_revoked: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum AppEvent {
    Snapshot {
        seq: u64,
        observed_at_ms: i64,
        snapshot: Box<AppSnapshot>,
    },
    TrafficTick {
        seq: u64,
        session_id: String,
        observed_at_ms: i64,
        download_bps: u64,
        upload_bps: u64,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        earlier_traffic: Vec<TrafficPoint>,
        elapsed_secs: u64,
    },
    LogAppended {
        seq: u64,
        observed_at_ms: i64,
        entry: LogEntry,
    },
    CoreProgress {
        seq: u64,
        observed_at_ms: i64,
        stage: String,
        bytes_done: u64,
        bytes_total: Option<u64>,
    },
    RuleStageProgress {
        seq: u64,
        observed_at_ms: i64,
        preview_id: String,
        completed: u32,
        total: u32,
        current_tag: Option<String>,
    },
    UpdateProgress {
        seq: u64,
        observed_at_ms: i64,
        stage: String,
        bytes_done: u64,
        bytes_total: Option<u64>,
    },
}

// ============================================================================
// IPC Contract: WindowsRuntime (unprivileged) <-> WindowsHelper (elevated)
// ============================================================================

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StagedRuleFile {
    pub tag: String,
    pub format: String,
    pub staged_path: String,
    pub expected_sha256: String,
    pub expected_size: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "cmd", rename_all = "snake_case")]
pub enum HelperRequest {
    Handshake {
        protocol_version: u32,
        session_id: String,
        nonce_hex: String,
    },
    /// Handshake used exclusively over the per-machine Windows TUN service pipe
    /// after kernel-level peer image, integrity level, and interactive session checks.
    ServiceHandshake {
        protocol_version: u32,
        session_id: String,
    },
    InstallCore {
        zip_path: String,
        expected_zip_sha256: String,
        expected_version: String,
        expected_arch: String,
    },
    StartSession {
        session_id: String,
        profile_id: String,
        revision: u64,
        core_version: String,
        raw_config_path: String,
        raw_config_sha256: String,
        staged_rules: Vec<StagedRuleFile>,
        preferred_node: Option<String>,
        #[serde(default)]
        proxy_mode: ProxyMode,
        #[serde(default)]
        routing_mode: LocalProxyRoutingMode,
        #[serde(default)]
        ip_routing: IpRouting,
        #[serde(default)]
        app_routing: AppRouting,
        #[serde(default = "default_local_proxy_port")]
        local_proxy_port: u16,
        #[serde(default)]
        auto_set_system_proxy: bool,
        #[serde(default = "default_true")]
        bypass_local_addresses: bool,
        /// Optional authenticated same-origin host (e.g. SBM center) trusted for rule_set URLs.
        #[serde(default)]
        trusted_rule_origin: Option<String>,
        /// Only for non-elevated automated tests (skips Wintun / real HKCU system proxy).
        #[serde(default)]
        test_no_tun: bool,
    },
    SelectNode {
        session_id: String,
        group_tag: String,
        member_tag: String,
    },
    SetRoutingMode {
        session_id: String,
        mode: LocalProxyRoutingMode,
    },
    SetSystemProxy {
        session_id: String,
        enabled: bool,
    },
    ProbeNodes {
        session_id: String,
        members: Vec<String>,
    },
    /// Background heartbeat; slow-changing fields may come from a short-lived cache.
    PollStatus {
        session_id: String,
    },
    /// Always refresh state for manual resync and failed command reconciliation.
    QueryStatus {
        session_id: String,
    },
    StopSession {
        session_id: String,
        reason: String,
    },
    CheckRecovery,
    PurgeCaches {
        profile_ids: Vec<String>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "reply", rename_all = "snake_case")]
pub enum HelperResponse {
    HandshakeAck {
        protocol_version: u32,
        helper_pid: u32,
        session_id: String,
    },
    CoreInstalled {
        version: String,
        arch: String,
        exe_sha256: String,
        protected_dir: String,
        build_tags: Vec<String>,
    },
    SessionStarted {
        session_id: String,
        kernel_pid: u32,
        active_group: String,
        active_node: String,
        members: Vec<String>,
        adapter_name: Option<String>,
        #[serde(default)]
        proxy_mode: ProxyMode,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        routing_mode: Option<LocalProxyRoutingMode>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        local_proxy_port: Option<u16>,
        #[serde(default)]
        system_proxy_active: bool,
        stripped_fields: Vec<String>,
    },
    NodeSelected {
        session_id: String,
        group_tag: String,
        active_node: String,
        members: Vec<String>,
    },
    RoutingModeSet {
        session_id: String,
        mode: LocalProxyRoutingMode,
    },
    SystemProxyUpdated {
        session_id: String,
        enabled: bool,
    },
    NodeDelays {
        session_id: String,
        delays: Vec<Option<u32>>,
    },
    StatusReport {
        session_id: String,
        alive: bool,
        control_api_healthy: bool,
        #[serde(default = "default_network_healthy")]
        network_healthy: bool,
        active_group: Option<String>,
        active_node: Option<String>,
        members: Vec<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        routing_mode: Option<LocalProxyRoutingMode>,
        #[serde(default)]
        system_proxy_active: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        traffic_observed_at_ms: Option<i64>,
        /// Earlier complete samples since the last poll, oldest first.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        earlier_traffic: Vec<TrafficPoint>,
        download_bps: Option<u64>,
        upload_bps: Option<u64>,
        elapsed_secs: u64,
        recent_logs: Vec<String>,
        /// Complete ANSI-stripped and redacted kernel output lines since the last poll.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        recent_log_lines: Vec<String>,
        #[serde(default)]
        dropped_log_lines: u64,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        recent_error_kinds: Vec<KernelErrorKind>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        exit_code: Option<u32>,
    },
    SessionStopped {
        session_id: String,
        graceful: bool,
        network_clean: bool,
        residual_items: Vec<RecoveryItem>,
    },
    RecoveryReport {
        pending: bool,
        checked_at_ms: i64,
        items: Vec<RecoveryItem>,
    },
    CachesPurged,
    Error {
        error: AppError,
    },
}

/// Encode a contract message with a 4-byte little-endian length prefix, enforcing MAX_IPC_FRAME_BYTES.
pub fn encode_ipc_frame<T: Serialize>(msg: &T) -> Result<Vec<u8>, AppError> {
    let payload = serde_json::to_vec(msg).map_err(|_| {
        AppError::new(
            ErrorCode::Internal,
            ErrorStage::Internal,
            "无法序列化内部控制消息",
        )
    })?;
    if payload.len() > MAX_IPC_FRAME_BYTES {
        return Err(AppError::new(
            ErrorCode::InputTooLarge,
            ErrorStage::Internal,
            "内部控制消息超过大小限制",
        ));
    }
    let mut out = Vec::with_capacity(4 + payload.len());
    out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    out.extend_from_slice(&payload);
    Ok(out)
}

/// Validate a frame length header against MAX_IPC_FRAME_BYTES.
pub fn validate_ipc_frame_len(len: u32) -> Result<usize, AppError> {
    let len = len as usize;
    if len == 0 || len > MAX_IPC_FRAME_BYTES {
        return Err(AppError::new(
            ErrorCode::InputTooLarge,
            ErrorStage::Privilege,
            "收到非法长度的控制通道消息",
        ));
    }
    Ok(len)
}
