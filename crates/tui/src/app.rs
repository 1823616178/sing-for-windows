use crate::client::ServiceClient;
use chengliu_contract::{
    AppError, AppEvent, AppMatchKind, AppRule, AppRuleTarget, AppSnapshot, ConnectionPhase,
    ImportPreview, IpRule, IpTarget, LocalProxyRoutingMode, LogLevel, NodeSummary, ProfileSummary,
    ProxyMode, StageResult, PROBE_BATCH_LIMIT,
};
use chengliu_linux_runtime::LinuxEnvironmentReport;
use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use std::collections::HashMap;
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tab {
    Overview,
    Nodes,
    Profiles,
    Logs,
    Settings,
}

impl Tab {
    pub const ALL: [Tab; 5] = [
        Tab::Overview,
        Tab::Nodes,
        Tab::Profiles,
        Tab::Logs,
        Tab::Settings,
    ];

    pub fn index(self) -> usize {
        match self {
            Tab::Overview => 0,
            Tab::Nodes => 1,
            Tab::Profiles => 2,
            Tab::Logs => 3,
            Tab::Settings => 4,
        }
    }

    pub fn title(self) -> &'static str {
        match self {
            Tab::Overview => "1概览",
            Tab::Nodes => "2节点",
            Tab::Profiles => "3配置",
            Tab::Logs => "4日志",
            Tab::Settings => "5设置",
        }
    }

    pub fn next(self) -> Self {
        Self::ALL[(self.index() + 1) % Self::ALL.len()]
    }

    pub fn prev(self) -> Self {
        Self::ALL[(self.index() + Self::ALL.len() - 1) % Self::ALL.len()]
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProtocolFilter {
    All,
    Tuic,
    Vless,
    Hysteria2,
}

impl ProtocolFilter {
    pub fn next(self) -> Self {
        match self {
            Self::All => Self::Tuic,
            Self::Tuic => Self::Vless,
            Self::Vless => Self::Hysteria2,
            Self::Hysteria2 => Self::All,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::All => "全部",
            Self::Tuic => "TUIC",
            Self::Vless => "VLESS",
            Self::Hysteria2 => "Hysteria2",
        }
    }

    pub fn matches(self, protocol: &str) -> bool {
        match self {
            Self::All => true,
            Self::Tuic => protocol.eq_ignore_ascii_case("TUIC"),
            Self::Vless => protocol.eq_ignore_ascii_case("VLESS"),
            Self::Hysteria2 => protocol.eq_ignore_ascii_case("HYSTERIA2"),
        }
    }
}

#[derive(Debug, Clone)]
pub enum ModalState {
    Help,
    ImportFile {
        path: String,
        name: String,
        focus: usize,
    },
    ImportUrl {
        url: String,
        name: String,
        allow_http: bool,
        focus: usize,
    },
    PortalLogin {
        base_url: String,
        username: String,
        password: String,
        focus: usize,
    },
    PortalWaiting {
        waiting_id: String,
        applied: usize,
        enabled: usize,
        reason: String,
        servers: Vec<(String, String)>,
        selected: usize,
    },
    PreviewConfirm {
        preview: Box<ImportPreview>,
        profile_name: String,
        stage_result: Option<StageResult>,
        staging: bool,
    },
    SetPort {
        port_text: String,
    },
    AddIpRule {
        cidr: String,
        target_proxy: bool,
        focus: usize,
    },
    AddAppRule {
        value: String,
        is_path: bool,
        target: AppRuleTarget,
        focus: usize,
    },
    ConfirmExit {
        reason: String,
    },
    Message {
        title: String,
        body: String,
    },
}

pub enum BgMessage {
    Toast(String),
    Error(String, AppError),
    ClearBusy,
    PreviewReady {
        preview: Box<ImportPreview>,
    },
    PortalWaiting {
        waiting_id: String,
        applied: usize,
        enabled: usize,
        reason: String,
        servers: Vec<(String, String)>,
    },
    RulesStaged {
        result: StageResult,
    },
    ProfileCommitted(String),
    ProbeBatchResult {
        generation: u64,
        entries: Vec<(String, Option<u32>, Option<String>)>,
        finished: bool,
        auto_best: bool,
    },
    PortalOverview(serde_json::Value),
    PortalAnnouncements(serde_json::Value),
    PortalError(String),
    ExitPrepared(Option<String>),
    MessageModal {
        title: String,
        body: String,
    },
}

pub struct TuiApp {
    pub service: ServiceClient,
    pub data_root: std::path::PathBuf,
    pub snapshot: AppSnapshot,
    pub env_report: LinuxEnvironmentReport,
    pub tab: Tab,
    pub node_selected: usize,
    pub node_search: String,
    pub node_searching: bool,
    pub protocol_filter: ProtocolFilter,
    pub probe_delays: HashMap<String, Option<u32>>,
    pub probe_countries: HashMap<String, String>,
    pub probing: bool,
    pub probe_generation: u64,
    pub probe_summary: Option<String>,
    pub profile_selected: usize,
    pub portal_overview: Option<serde_json::Value>,
    pub portal_announcements: Option<serde_json::Value>,
    pub portal_error: Option<String>,
    pub log_level_filter: Option<LogLevel>,
    pub log_paused: bool,
    pub log_scroll: usize,
    pub show_startup_diag: bool,
    pub settings_selected: usize,
    pub modal: Option<ModalState>,
    pub toast: Option<(String, Instant)>,
    pub busy_message: Option<String>,
    pub exiting: bool,
    pub detached: bool,
    pub should_quit: bool,
    pub bg_tx: mpsc::UnboundedSender<BgMessage>,
    last_session_id: Option<String>,
}

impl TuiApp {
    pub fn new(
        service: ServiceClient,
        data_root: std::path::PathBuf,
        env_report: LinuxEnvironmentReport,
        bg_tx: mpsc::UnboundedSender<BgMessage>,
    ) -> Self {
        let snapshot = service.get_snapshot();
        let last_session_id = snapshot.session_id.clone();
        Self {
            service,
            data_root,
            snapshot,
            env_report,
            tab: Tab::Overview,
            node_selected: 0,
            node_search: String::new(),
            node_searching: false,
            protocol_filter: ProtocolFilter::All,
            probe_delays: HashMap::new(),
            probe_countries: HashMap::new(),
            probing: false,
            probe_generation: 0,
            probe_summary: None,
            profile_selected: 0,
            portal_overview: None,
            portal_announcements: None,
            portal_error: None,
            log_level_filter: None,
            log_paused: false,
            log_scroll: 0,
            show_startup_diag: false,
            settings_selected: 0,
            modal: None,
            toast: None,
            busy_message: None,
            exiting: false,
            detached: false,
            should_quit: false,
            bg_tx,
            last_session_id,
        }
    }

    pub fn set_toast(&mut self, msg: impl Into<String>) {
        self.toast = Some((msg.into(), Instant::now() + Duration::from_secs(5)));
    }

    pub fn tick(&mut self) {
        if let Some((_, expire)) = &self.toast {
            if Instant::now() >= *expire {
                self.toast = None;
            }
        }
    }

    pub fn active_profile(&self) -> Option<&ProfileSummary> {
        let active_id = self.snapshot.active_profile_id.as_deref()?;
        self.snapshot.profiles.iter().find(|p| p.id == active_id)
    }

    pub fn filtered_nodes(&self) -> Vec<&NodeSummary> {
        let Some(profile) = self
            .snapshot
            .running_profile
            .as_ref()
            .or_else(|| self.active_profile())
        else {
            return Vec::new();
        };
        let q = self.node_search.trim().to_ascii_lowercase();
        profile
            .nodes
            .iter()
            .filter(|n| self.protocol_filter.matches(&n.protocol))
            .filter(|n| {
                if q.is_empty() {
                    return true;
                }
                let display = n
                    .portal
                    .as_ref()
                    .map(|p| p.display_name.as_str())
                    .unwrap_or(&n.tag);
                let country = self
                    .probe_countries
                    .get(&n.tag)
                    .map(String::as_str)
                    .unwrap_or("");
                display.to_ascii_lowercase().contains(&q)
                    || n.tag.to_ascii_lowercase().contains(&q)
                    || n.protocol.to_ascii_lowercase().contains(&q)
                    || country.to_ascii_lowercase().contains(&q)
            })
            .collect()
    }

    pub fn effective_proxy_mode(&self) -> ProxyMode {
        self.snapshot
            .active_proxy_mode
            .unwrap_or(self.snapshot.preferences.proxy_mode)
    }

    pub fn effective_routing_mode(&self) -> LocalProxyRoutingMode {
        self.snapshot
            .active_routing_mode
            .unwrap_or(self.snapshot.preferences.local_proxy_routing_mode)
    }

    pub fn effective_local_port(&self) -> u16 {
        self.snapshot
            .active_local_proxy_port
            .unwrap_or(self.snapshot.preferences.local_proxy_port)
    }

    pub fn is_connected_or_degraded(&self) -> bool {
        matches!(
            self.snapshot.phase,
            ConnectionPhase::Connected | ConnectionPhase::ControlApiLost
        )
    }

    pub fn is_busy_connecting(&self) -> bool {
        matches!(
            self.snapshot.phase,
            ConnectionPhase::Preparing
                | ConnectionPhase::AwaitingElevation
                | ConnectionPhase::Starting
        )
    }

    pub fn apply_event(&mut self, event: AppEvent) {
        match event {
            AppEvent::Snapshot { snapshot, .. } => {
                let new_sid = snapshot.session_id.clone();
                if new_sid != self.last_session_id {
                    self.probe_delays.clear();
                    self.probe_countries.clear();
                    self.probing = false;
                    self.probe_generation = self.probe_generation.wrapping_add(1);
                    self.probe_summary = None;
                    self.last_session_id = new_sid;
                }
                self.snapshot = *snapshot;
                self.clamp_selections();
            }
            AppEvent::TrafficTick {
                observed_at_ms,
                download_bps,
                upload_bps,
                earlier_traffic,
                elapsed_secs,
                ..
            } => {
                self.snapshot.download_bps = Some(download_bps);
                self.snapshot.upload_bps = Some(upload_bps);
                self.snapshot.elapsed_secs = elapsed_secs;
                for pt in earlier_traffic {
                    if self
                        .snapshot
                        .traffic_history
                        .last()
                        .is_none_or(|last| last.timestamp_ms < pt.timestamp_ms)
                    {
                        self.snapshot.traffic_history.push(pt);
                    }
                }
                self.snapshot
                    .traffic_history
                    .push(chengliu_contract::TrafficPoint {
                        timestamp_ms: observed_at_ms,
                        download_bps,
                        upload_bps,
                    });
                if self.snapshot.traffic_history.len() > chengliu_contract::MAX_TRAFFIC_POINTS {
                    let drop_n =
                        self.snapshot.traffic_history.len() - chengliu_contract::MAX_TRAFFIC_POINTS;
                    self.snapshot.traffic_history.drain(0..drop_n);
                }
            }
            AppEvent::LogAppended { entry, .. } => {
                if !self.log_paused {
                    self.snapshot.logs.insert(0, entry);
                    self.snapshot
                        .logs
                        .truncate(chengliu_contract::MAX_LOG_ENTRIES);
                }
            }
            AppEvent::CoreProgress {
                stage,
                bytes_done,
                bytes_total,
                ..
            } => {
                let pct = bytes_total
                    .filter(|&t| t > 0)
                    .map(|t| format!(" {:.0}%", (bytes_done as f64 / t as f64) * 100.0))
                    .unwrap_or_default();
                self.busy_message = Some(format!("代理核心 ({stage}){pct}"));
            }
            AppEvent::RuleStageProgress {
                completed,
                total,
                current_tag,
                ..
            } => {
                let tag = current_tag.unwrap_or_default();
                self.busy_message = Some(format!("准备规则 {completed}/{total} {tag}"));
            }
            AppEvent::UpdateProgress {
                stage,
                bytes_done,
                bytes_total,
                ..
            } => {
                let pct = bytes_total
                    .filter(|&t| t > 0)
                    .map(|t| format!(" {:.0}%", (bytes_done as f64 / t as f64) * 100.0))
                    .unwrap_or_default();
                self.busy_message = Some(format!("更新 ({stage}){pct}"));
            }
        }
    }

    pub fn apply_bg_message(&mut self, msg: BgMessage) {
        match msg {
            BgMessage::Toast(text) => {
                self.busy_message = None;
                self.set_toast(text);
            }
            BgMessage::Error(ctx, err) => {
                self.busy_message = None;
                self.set_toast(format!("{ctx}：{}", err.user_message));
            }
            BgMessage::ClearBusy => {
                self.busy_message = None;
            }
            BgMessage::PreviewReady { preview } => {
                self.busy_message = None;
                let profile_name = preview.suggested_name.clone();
                self.modal = Some(ModalState::PreviewConfirm {
                    preview,
                    profile_name,
                    stage_result: None,
                    staging: false,
                });
            }
            BgMessage::PortalWaiting {
                waiting_id,
                applied,
                enabled,
                reason,
                servers,
            } => {
                self.busy_message = None;
                self.modal = Some(ModalState::PortalWaiting {
                    waiting_id,
                    applied,
                    enabled,
                    reason,
                    servers,
                    selected: 0,
                });
            }
            BgMessage::RulesStaged { result } => {
                self.busy_message = None;
                if let Some(ModalState::PreviewConfirm {
                    stage_result,
                    staging,
                    ..
                }) = self.modal.as_mut()
                {
                    *staging = false;
                    *stage_result = Some(result);
                }
            }
            BgMessage::ProfileCommitted(name) => {
                self.busy_message = None;
                self.modal = None;
                self.snapshot = self.service.get_snapshot();
                self.clamp_selections();
                self.set_toast(format!("已保存并应用配置「{name}」"));
                self.refresh_portal_background();
            }
            BgMessage::ProbeBatchResult {
                generation,
                entries,
                finished,
                auto_best,
            } => {
                if generation != self.probe_generation {
                    return;
                }
                for (tag, delay, country) in entries {
                    self.probe_delays.insert(tag.clone(), delay);
                    if let Some(c) = country {
                        self.probe_countries.insert(tag, c);
                    }
                }
                if finished {
                    self.probing = false;
                    let best = self
                        .probe_delays
                        .iter()
                        .filter_map(|(tag, ms)| ms.map(|v| (tag, v)))
                        .min_by_key(|(_, ms)| *ms)
                        .map(|(tag, ms)| (tag.clone(), ms));
                    if let Some((best_tag, best_ms)) = best {
                        self.probe_summary = Some(format!("最低延迟：{best_tag} ({best_ms} ms)"));
                        if auto_best {
                            self.spawn_select_node(best_tag);
                        } else {
                            self.set_toast(format!("测速完成，最低延迟 {best_ms} ms"));
                        }
                    } else {
                        self.probe_summary = Some("测速完成：无可用延迟结果".into());
                        self.set_toast("测速完成，但未获得有效延迟");
                    }
                }
            }
            BgMessage::PortalOverview(val) => {
                self.portal_overview = Some(val);
                self.portal_error = None;
            }
            BgMessage::PortalAnnouncements(val) => {
                self.portal_announcements = Some(val);
            }
            BgMessage::PortalError(e) => {
                self.portal_error = Some(e);
            }
            BgMessage::ExitPrepared(reason) => {
                self.busy_message = None;
                if let Some(reason) = reason {
                    self.exiting = false;
                    self.modal = Some(ModalState::ConfirmExit { reason });
                } else {
                    self.should_quit = true;
                }
            }
            BgMessage::MessageModal { title, body } => {
                self.busy_message = None;
                self.modal = Some(ModalState::Message { title, body });
            }
        }
    }

    pub fn clamp_selections(&mut self) {
        let node_len = self.filtered_nodes().len();
        if node_len == 0 {
            self.node_selected = 0;
        } else if self.node_selected >= node_len {
            self.node_selected = node_len - 1;
        }
        let prof_len = self.snapshot.profiles.len();
        if prof_len == 0 {
            self.profile_selected = 0;
        } else if self.profile_selected >= prof_len {
            self.profile_selected = prof_len - 1;
        }
    }

    pub fn detach_or_exit(&mut self) {
        if self.service.is_daemon() {
            // Leave background daemon and any active proxy/TUN session running.
            self.detached = true;
            self.should_quit = true;
            return;
        }
        self.begin_stop_and_exit();
    }

    pub fn begin_stop_and_exit(&mut self) {
        if self.exiting {
            // Second Ctrl+C force exits cleanly after restoring terminal.
            self.should_quit = true;
            return;
        }
        if !self.is_connected_or_degraded() && !self.is_busy_connecting() && !self.service.is_daemon() {
            self.should_quit = true;
            return;
        }
        self.exiting = true;
        self.busy_message = Some(if self.service.is_daemon() {
            "正在断开连接并停止后台服务，请稍候（再按 Ctrl+C 强制退出）…".into()
        } else {
            "正在安全断开连接并还原网络，请稍候（再按 Ctrl+C 强制退出）…".into()
        });
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            let snap = svc.fetch_snapshot().await.unwrap_or_else(|_| svc.get_snapshot());
            if let Some(op) = snap.operation_id {
                let _ = svc.cancel_operation(op).await;
            }
            let res = svc.disconnect(None).await;
            let _ = svc.cleanup_unused_portal_logins().await;
            match res {
                Ok(after) if after.recovery_items.is_empty() && !after.cleanup_required => {
                    let _ = svc.daemon_shutdown().await;
                    let _ = tx.send(BgMessage::ExitPrepared(None));
                }
                Ok(after) => {
                    let details = after
                        .recovery_items
                        .iter()
                        .map(|r| format!("- [{}] {}", r.category, r.description))
                        .collect::<Vec<_>>()
                        .join("\n");
                    let _ = tx.send(BgMessage::ExitPrepared(Some(format!(
                        "断开后检测到尚未确认清理的项目：\n{details}"
                    ))));
                }
                Err(err) => {
                    let _ = tx.send(BgMessage::ExitPrepared(Some(format!(
                        "安全断开失败：{}",
                        err.user_message
                    ))));
                }
            }
        });
    }

    pub fn handle_key(&mut self, key: KeyEvent) {
        if key.modifiers.contains(KeyModifiers::CONTROL) && key.code == KeyCode::Char('c') {
            if self.exiting {
                self.should_quit = true;
            } else {
                self.detach_or_exit();
            }
            return;
        }

        if self.exiting {
            return;
        }

        if self.modal.is_some() {
            self.handle_modal_key(key);
            return;
        }

        if self.tab == Tab::Nodes && self.node_searching {
            match key.code {
                KeyCode::Esc | KeyCode::Enter => {
                    self.node_searching = false;
                }
                KeyCode::Backspace => {
                    self.node_search.pop();
                    self.clamp_selections();
                }
                KeyCode::Char(c) => {
                    self.node_search.push(c);
                    self.clamp_selections();
                }
                _ => {}
            }
            return;
        }

        match key.code {
            KeyCode::Char('q') => {
                self.detach_or_exit();
            }
            KeyCode::Char('Q') => {
                self.begin_stop_and_exit();
            }
            KeyCode::Char('?') => {
                self.modal = Some(ModalState::Help);
            }
            KeyCode::Char('1') => self.tab = Tab::Overview,
            KeyCode::Char('2') => self.tab = Tab::Nodes,
            KeyCode::Char('3') => {
                self.tab = Tab::Profiles;
                self.refresh_portal_background();
            }
            KeyCode::Char('4') => self.tab = Tab::Logs,
            KeyCode::Char('5') => self.tab = Tab::Settings,
            KeyCode::Tab => {
                self.tab = self.tab.next();
                if self.tab == Tab::Profiles {
                    self.refresh_portal_background();
                }
            }
            KeyCode::BackTab => {
                self.tab = self.tab.prev();
                if self.tab == Tab::Profiles {
                    self.refresh_portal_background();
                }
            }
            _ => match self.tab {
                Tab::Overview => self.handle_overview_key(key),
                Tab::Nodes => self.handle_nodes_key(key),
                Tab::Profiles => self.handle_profiles_key(key),
                Tab::Logs => self.handle_logs_key(key),
                Tab::Settings => self.handle_settings_key(key),
            },
        }
    }

    fn handle_overview_key(&mut self, key: KeyEvent) {
        match key.code {
            KeyCode::Char('c') | KeyCode::Enter => {
                if self.is_connected_or_degraded() {
                    self.spawn_disconnect();
                } else if self.is_busy_connecting() {
                    self.spawn_cancel_operation();
                } else {
                    self.spawn_connect();
                }
            }
            KeyCode::Char('x') => {
                if self.is_busy_connecting() {
                    self.spawn_cancel_operation();
                } else if self.is_connected_or_degraded() {
                    self.spawn_disconnect();
                }
            }
            KeyCode::Char('m') => self.toggle_proxy_mode(),
            KeyCode::Char('r') => self.cycle_routing_mode(),
            KeyCode::Char('s') => self.spawn_resync(),
            KeyCode::Char('R') => self.spawn_recheck_recovery(),
            KeyCode::Char('K') => self.spawn_install_core_online(),
            _ => {}
        }
    }

    fn handle_nodes_key(&mut self, key: KeyEvent) {
        let len = self.filtered_nodes().len();
        match key.code {
            KeyCode::Down | KeyCode::Char('j') if len > 0 => {
                self.node_selected = (self.node_selected + 1) % len;
            }
            KeyCode::Up | KeyCode::Char('k') if len > 0 => {
                self.node_selected = (self.node_selected + len - 1) % len;
            }
            KeyCode::Char('/') => {
                self.node_searching = true;
            }
            KeyCode::Esc => {
                if !self.node_search.is_empty() {
                    self.node_search.clear();
                    self.clamp_selections();
                } else if self.probing {
                    self.probing = false;
                    self.probe_generation = self.probe_generation.wrapping_add(1);
                    self.set_toast("已取消测速");
                }
            }
            KeyCode::Char('f') => {
                self.protocol_filter = self.protocol_filter.next();
                self.clamp_selections();
            }
            KeyCode::Enter => {
                if let Some(node) = self.filtered_nodes().get(self.node_selected) {
                    let tag = node.tag.clone();
                    self.spawn_select_node(tag);
                }
            }
            KeyCode::Char('p') => {
                if let Some(node) = self.filtered_nodes().get(self.node_selected) {
                    let tag = node.tag.clone();
                    self.spawn_probe_nodes(vec![tag], false);
                }
            }
            KeyCode::Char('P') => {
                let tags = self.probable_node_tags();
                self.spawn_probe_nodes(tags, false);
            }
            KeyCode::Char('b') => {
                let tags = self.probable_node_tags();
                self.spawn_probe_nodes(tags, true);
            }
            _ => {}
        }
    }

    fn handle_profiles_key(&mut self, key: KeyEvent) {
        let len = self.snapshot.profiles.len();
        match key.code {
            KeyCode::Down | KeyCode::Char('j') if len > 0 => {
                self.profile_selected = (self.profile_selected + 1) % len;
            }
            KeyCode::Up | KeyCode::Char('k') if len > 0 => {
                self.profile_selected = (self.profile_selected + len - 1) % len;
            }
            KeyCode::Char('i') => {
                self.modal = Some(ModalState::ImportFile {
                    path: String::new(),
                    name: String::new(),
                    focus: 0,
                });
            }
            KeyCode::Char('u') => {
                self.modal = Some(ModalState::ImportUrl {
                    url: String::new(),
                    name: String::new(),
                    allow_http: false,
                    focus: 0,
                });
            }
            KeyCode::Char('l') => {
                let default_base = self
                    .snapshot
                    .preferences
                    .portal_base_url
                    .clone()
                    .unwrap_or_default();
                self.modal = Some(ModalState::PortalLogin {
                    base_url: default_base,
                    username: String::new(),
                    password: String::new(),
                    focus: if self.snapshot.preferences.portal_base_url.is_some() {
                        1
                    } else {
                        0
                    },
                });
            }
            KeyCode::Enter | KeyCode::Char('a') => {
                if let Some(p) = self.snapshot.profiles.get(self.profile_selected) {
                    let pid = p.id.clone();
                    self.spawn_activate_profile(pid);
                }
            }
            KeyCode::Char('y') => self.spawn_sync_portal_or_refresh(),
            KeyCode::Char('b') => {
                if let Some(p) = self.snapshot.profiles.get(self.profile_selected) {
                    let pid = p.id.clone();
                    self.spawn_rollback_profile(pid);
                }
            }
            KeyCode::Char('d') => {
                if let Some(p) = self.snapshot.profiles.get(self.profile_selected) {
                    let pid = p.id.clone();
                    self.spawn_delete_profile(pid);
                }
            }
            KeyCode::Char('L') => self.spawn_portal_logout(),
            KeyCode::Char('A') => self.show_portal_announcements_modal(),
            _ => {}
        }
    }

    fn handle_logs_key(&mut self, key: KeyEvent) {
        match key.code {
            KeyCode::Down | KeyCode::Char('j') => {
                self.log_scroll = self.log_scroll.saturating_add(1);
            }
            KeyCode::Up | KeyCode::Char('k') => {
                self.log_scroll = self.log_scroll.saturating_sub(1);
            }
            KeyCode::Char('g') => self.log_scroll = 0,
            KeyCode::Char('f') => {
                self.log_level_filter = match self.log_level_filter {
                    None => Some(LogLevel::Info),
                    Some(LogLevel::Info) => Some(LogLevel::Warn),
                    Some(LogLevel::Warn) => Some(LogLevel::Error),
                    Some(LogLevel::Error) => None,
                };
                self.log_scroll = 0;
            }
            KeyCode::Char(' ') => {
                self.log_paused = !self.log_paused;
                self.set_toast(if self.log_paused {
                    "已暂停日志滚动"
                } else {
                    "已恢复日志实时刷新"
                });
            }
            KeyCode::Char('d') => {
                self.show_startup_diag = !self.show_startup_diag;
                self.log_scroll = 0;
            }
            KeyCode::Char('C') => {
                let svc = self.service.clone();
                let tx = self.bg_tx.clone();
                tokio::spawn(async move {
                    match svc.clear_logs().await {
                        Ok(_) => {
                            let _ = tx.send(BgMessage::Toast("已清空日志与启动诊断".into()));
                        }
                        Err(e) => {
                            let _ = tx.send(BgMessage::Error("清空日志失败".into(), e));
                        }
                    }
                });
            }
            KeyCode::Char('e') => {
                let svc = self.service.clone();
                let data_root = self.data_root.clone();
                let tx = self.bg_tx.clone();
                tokio::spawn(async move {
                    let text = match svc.export_sanitized_logs().await {
                        Ok(t) => t,
                        Err(e) => {
                            let _ = tx.send(BgMessage::Error("导出日志失败".into(), e));
                            return;
                        }
                    };
                    let ts = chrono::Local::now().format("%Y%m%d-%H%M%S");
                    let path = data_root.join(format!("logs-export-{ts}.txt"));
                    let write_res = (|| -> std::io::Result<()> {
                        std::fs::create_dir_all(&data_root)?;
                        if chengliu_storage::reject_symlinks_or_reparse_points(&path).is_err() {
                            return Err(std::io::Error::new(
                                std::io::ErrorKind::PermissionDenied,
                                "symlink path rejected",
                            ));
                        }
                        #[cfg(unix)]
                        {
                            use std::io::Write;
                            use std::os::unix::fs::OpenOptionsExt;
                            let mut f = std::fs::OpenOptions::new()
                                .create(true)
                                .truncate(true)
                                .write(true)
                                .mode(0o600)
                                .open(&path)?;
                            f.write_all(text.as_bytes())?;
                        }
                        #[cfg(not(unix))]
                        {
                            std::fs::write(&path, text)?;
                        }
                        Ok(())
                    })();
                    match write_res {
                        Ok(()) => {
                            let _ = tx.send(BgMessage::Toast(format!(
                                "已导出脱敏日志至 {}",
                                path.display()
                            )));
                        }
                        Err(_) => {
                            let _ = tx.send(BgMessage::Toast(
                                "导出日志失败，请检查数据目录权限".into(),
                            ));
                        }
                    }
                });
            }
            KeyCode::Char('R') => self.spawn_recheck_recovery(),
            _ => {}
        }
    }

    fn handle_settings_key(&mut self, key: KeyEvent) {
        const SETTINGS_ITEMS: usize = 8;
        match key.code {
            KeyCode::Down | KeyCode::Char('j') => {
                self.settings_selected = (self.settings_selected + 1) % SETTINGS_ITEMS;
            }
            KeyCode::Up | KeyCode::Char('k') => {
                self.settings_selected =
                    (self.settings_selected + SETTINGS_ITEMS - 1) % SETTINGS_ITEMS;
            }
            KeyCode::Enter | KeyCode::Char(' ') => match self.settings_selected {
                0 => self.toggle_proxy_mode(),
                1 => self.cycle_routing_mode(),
                2 => {
                    self.modal = Some(ModalState::SetPort {
                        port_text: self.snapshot.preferences.local_proxy_port.to_string(),
                    });
                }
                3 => {
                    let mut prefs = self.snapshot.preferences.clone();
                    prefs.bypass_local_addresses = !prefs.bypass_local_addresses;
                    self.save_preferences(prefs, "已更新局域网绕过设置");
                }
                4 => {
                    self.modal = Some(ModalState::AddIpRule {
                        cidr: String::new(),
                        target_proxy: false,
                        focus: 0,
                    });
                }
                5 => {
                    self.modal = Some(ModalState::AddAppRule {
                        value: String::new(),
                        is_path: false,
                        target: AppRuleTarget::Direct,
                        focus: 0,
                    });
                }
                6 => self.spawn_install_core_online(),
                7 => self.spawn_check_update(),
                _ => {}
            },
            KeyCode::Char('K') => self.spawn_install_core_online(),
            KeyCode::Char('U') => self.spawn_check_update(),
            KeyCode::Char('X') => {
                // Clear IP or App rules depending on focused setting item.
                if self.settings_selected == 4 {
                    let mut prefs = self.snapshot.preferences.clone();
                    prefs.ip_routing = Default::default();
                    self.save_preferences(prefs, "已清空自定义 IP 分流规则");
                } else if self.settings_selected == 5 {
                    let mut prefs = self.snapshot.preferences.clone();
                    prefs.app_routing = Default::default();
                    self.save_preferences(prefs, "已清空自定义进程分流规则");
                }
            }
            _ => {}
        }
    }

    fn handle_modal_key(&mut self, key: KeyEvent) {
        let Some(modal) = self.modal.take() else {
            return;
        };
        match modal {
            ModalState::Help | ModalState::Message { .. } => {
                if !matches!(
                    key.code,
                    KeyCode::Esc | KeyCode::Enter | KeyCode::Char('q') | KeyCode::Char('?')
                ) {
                    self.modal = Some(modal);
                }
            }
            ModalState::ConfirmExit { reason } => match key.code {
                KeyCode::Char('y') | KeyCode::Char('Y') => {
                    self.should_quit = true;
                }
                KeyCode::Esc | KeyCode::Char('n') | KeyCode::Char('N') => {}
                _ => self.modal = Some(ModalState::ConfirmExit { reason }),
            },
            ModalState::ImportFile {
                mut path,
                mut name,
                mut focus,
            } => match key.code {
                KeyCode::Esc => {}
                KeyCode::Tab => {
                    focus = (focus + 1) % 2;
                    self.modal = Some(ModalState::ImportFile { path, name, focus });
                }
                KeyCode::Enter => {
                    if path.trim().is_empty() {
                        self.set_toast("请输入本地 JSON 配置文件路径");
                        self.modal = Some(ModalState::ImportFile { path, name, focus });
                    } else {
                        let suggested = (!name.trim().is_empty()).then_some(name.trim().to_owned());
                        self.spawn_preview_file(path.trim().to_owned(), suggested);
                    }
                }
                KeyCode::Backspace => {
                    if focus == 0 {
                        path.pop();
                    } else {
                        name.pop();
                    }
                    self.modal = Some(ModalState::ImportFile { path, name, focus });
                }
                KeyCode::Char(c) => {
                    if focus == 0 {
                        path.push(c);
                    } else {
                        name.push(c);
                    }
                    self.modal = Some(ModalState::ImportFile { path, name, focus });
                }
                _ => self.modal = Some(ModalState::ImportFile { path, name, focus }),
            },
            ModalState::ImportUrl {
                mut url,
                mut name,
                mut allow_http,
                mut focus,
            } => match key.code {
                KeyCode::Esc => {}
                KeyCode::Tab => {
                    focus = (focus + 1) % 3;
                    self.modal = Some(ModalState::ImportUrl {
                        url,
                        name,
                        allow_http,
                        focus,
                    });
                }
                KeyCode::Char(' ') if focus == 2 => {
                    allow_http = !allow_http;
                    self.modal = Some(ModalState::ImportUrl {
                        url,
                        name,
                        allow_http,
                        focus,
                    });
                }
                KeyCode::Enter => {
                    if url.trim().is_empty() {
                        self.set_toast("请输入远程订阅地址");
                        self.modal = Some(ModalState::ImportUrl {
                            url,
                            name,
                            allow_http,
                            focus,
                        });
                    } else {
                        let suggested = (!name.trim().is_empty()).then_some(name.trim().to_owned());
                        self.spawn_preview_url(url.trim().to_owned(), allow_http, suggested);
                    }
                }
                KeyCode::Backspace => {
                    if focus == 0 {
                        url.pop();
                    } else if focus == 1 {
                        name.pop();
                    }
                    self.modal = Some(ModalState::ImportUrl {
                        url,
                        name,
                        allow_http,
                        focus,
                    });
                }
                KeyCode::Char(c) => {
                    if focus == 0 {
                        url.push(c);
                    } else if focus == 1 {
                        name.push(c);
                    }
                    self.modal = Some(ModalState::ImportUrl {
                        url,
                        name,
                        allow_http,
                        focus,
                    });
                }
                _ => {
                    self.modal = Some(ModalState::ImportUrl {
                        url,
                        name,
                        allow_http,
                        focus,
                    })
                }
            },
            ModalState::PortalLogin {
                mut base_url,
                mut username,
                mut password,
                mut focus,
            } => match key.code {
                KeyCode::Esc => {}
                KeyCode::Tab => {
                    focus = (focus + 1) % 3;
                    self.modal = Some(ModalState::PortalLogin {
                        base_url,
                        username,
                        password,
                        focus,
                    });
                }
                KeyCode::Enter => {
                    if base_url.trim().is_empty() || username.trim().is_empty() || password.is_empty()
                    {
                        self.set_toast("请完整填写门户地址、用户名和密码");
                        self.modal = Some(ModalState::PortalLogin {
                            base_url,
                            username,
                            password,
                            focus,
                        });
                    } else {
                        let mut prefs = self.snapshot.preferences.clone();
                        prefs.portal_base_url = Some(base_url.trim().to_owned());
                        let svc_p = self.service.clone();
                        tokio::spawn(async move {
                            let _ = svc_p.update_preferences(prefs).await;
                        });
                        self.spawn_portal_login(
                            base_url.trim().to_owned(),
                            username.trim().to_owned(),
                            password,
                        );
                    }
                }
                KeyCode::Backspace => {
                    match focus {
                        0 => {
                            base_url.pop();
                        }
                        1 => {
                            username.pop();
                        }
                        _ => {
                            password.pop();
                        }
                    }
                    self.modal = Some(ModalState::PortalLogin {
                        base_url,
                        username,
                        password,
                        focus,
                    });
                }
                KeyCode::Char(c) => {
                    match focus {
                        0 => base_url.push(c),
                        1 => username.push(c),
                        _ => password.push(c),
                    }
                    self.modal = Some(ModalState::PortalLogin {
                        base_url,
                        username,
                        password,
                        focus,
                    });
                }
                _ => {
                    self.modal = Some(ModalState::PortalLogin {
                        base_url,
                        username,
                        password,
                        focus,
                    })
                }
            },
            ModalState::PortalWaiting {
                waiting_id,
                applied,
                enabled,
                reason,
                servers,
                mut selected,
            } => match key.code {
                KeyCode::Esc => {
                    let svc = self.service.clone();
                    tokio::spawn(async move {
                        let _ = svc.discard_portal_login(waiting_id).await;
                    });
                    self.set_toast("已取消本次登录并撤销临时会话");
                }
                KeyCode::Down | KeyCode::Char('j') if !servers.is_empty() => {
                    selected = (selected + 1) % servers.len();
                    self.modal = Some(ModalState::PortalWaiting {
                        waiting_id,
                        applied,
                        enabled,
                        reason,
                        servers,
                        selected,
                    });
                }
                KeyCode::Up | KeyCode::Char('k') if !servers.is_empty() => {
                    selected = (selected + servers.len() - 1) % servers.len();
                    self.modal = Some(ModalState::PortalWaiting {
                        waiting_id,
                        applied,
                        enabled,
                        reason,
                        servers,
                        selected,
                    });
                }
                KeyCode::Char('r') => {
                    self.spawn_resume_portal_login(waiting_id, None);
                }
                KeyCode::Enter => {
                    let server_id = servers.get(selected).map(|(id, _)| id.clone());
                    self.spawn_resume_portal_login(waiting_id, server_id);
                }
                _ => {
                    self.modal = Some(ModalState::PortalWaiting {
                        waiting_id,
                        applied,
                        enabled,
                        reason,
                        servers,
                        selected,
                    });
                }
            },
            ModalState::PreviewConfirm {
                preview,
                mut profile_name,
                stage_result,
                staging,
            } => match key.code {
                KeyCode::Esc => {
                    let pid = preview.preview_id.clone();
                    let svc = self.service.clone();
                    tokio::spawn(async move {
                        let _ = svc.discard_portal_login(pid).await;
                    });
                }
                KeyCode::Enter if !staging => {
                    if let Some(staged) = stage_result {
                        let final_name = if profile_name.trim().is_empty() {
                            preview.suggested_name.clone()
                        } else {
                            profile_name.trim().to_owned()
                        };
                        self.spawn_commit_profile(staged.staged_id, final_name);
                    } else if preview.can_stage_rules {
                        let pid = preview.preview_id.clone();
                        let sha = preview.raw_sha256.clone();
                        let has_http = preview.summary.has_http_rules;
                        self.modal = Some(ModalState::PreviewConfirm {
                            preview,
                            profile_name,
                            stage_result: None,
                            staging: true,
                        });
                        self.spawn_stage_rules(pid, sha, has_http);
                    } else {
                        self.set_toast("配置存在阻断项，按 s 可仅保存查看");
                        self.modal = Some(ModalState::PreviewConfirm {
                            preview,
                            profile_name,
                            stage_result: None,
                            staging: false,
                        });
                    }
                }
                KeyCode::Char('s') if !staging && stage_result.is_none() => {
                    let final_name = if profile_name.trim().is_empty() {
                        preview.suggested_name.clone()
                    } else {
                        profile_name.trim().to_owned()
                    };
                    let pid = preview.preview_id.clone();
                    let svc = self.service.clone();
                    let tx = self.bg_tx.clone();
                    tokio::spawn(async move {
                        match svc.save_preview_only(pid, final_name.clone()).await {
                            Ok(_) => {
                                let _ = tx.send(BgMessage::Toast(format!(
                                    "已仅保存配置「{final_name}」"
                                )));
                            }
                            Err(e) => {
                                let _ = tx.send(BgMessage::Error("保存失败".into(), e));
                            }
                        }
                    });
                }
                KeyCode::Backspace if !staging => {
                    profile_name.pop();
                    self.modal = Some(ModalState::PreviewConfirm {
                        preview,
                        profile_name,
                        stage_result,
                        staging,
                    });
                }
                KeyCode::Char(c) if !staging => {
                    profile_name.push(c);
                    self.modal = Some(ModalState::PreviewConfirm {
                        preview,
                        profile_name,
                        stage_result,
                        staging,
                    });
                }
                _ => {
                    self.modal = Some(ModalState::PreviewConfirm {
                        preview,
                        profile_name,
                        stage_result,
                        staging,
                    });
                }
            },
            ModalState::SetPort { mut port_text } => match key.code {
                KeyCode::Esc => {}
                KeyCode::Enter => match port_text.trim().parse::<u16>() {
                    Ok(port) if port >= chengliu_contract::MIN_LOCAL_PROXY_PORT => {
                        let mut prefs = self.snapshot.preferences.clone();
                        prefs.local_proxy_port = port;
                        self.save_preferences(prefs, format!("已将本地代理端口设为 {port}"));
                    }
                    _ => {
                        self.set_toast("端口必须是 1024–65535 之间的整数");
                        self.modal = Some(ModalState::SetPort { port_text });
                    }
                },
                KeyCode::Backspace => {
                    port_text.pop();
                    self.modal = Some(ModalState::SetPort { port_text });
                }
                KeyCode::Char(c) if c.is_ascii_digit() => {
                    if port_text.len() < 5 {
                        port_text.push(c);
                    }
                    self.modal = Some(ModalState::SetPort { port_text });
                }
                _ => self.modal = Some(ModalState::SetPort { port_text }),
            },
            ModalState::AddIpRule {
                mut cidr,
                mut target_proxy,
                mut focus,
            } => match key.code {
                KeyCode::Esc => {}
                KeyCode::Tab => {
                    focus = (focus + 1) % 2;
                    self.modal = Some(ModalState::AddIpRule {
                        cidr,
                        target_proxy,
                        focus,
                    });
                }
                KeyCode::Char(' ') if focus == 1 => {
                    target_proxy = !target_proxy;
                    self.modal = Some(ModalState::AddIpRule {
                        cidr,
                        target_proxy,
                        focus,
                    });
                }
                KeyCode::Enter => {
                    let mut prefs = self.snapshot.preferences.clone();
                    prefs.ip_routing.rules.push(IpRule {
                        cidr: cidr.trim().to_owned(),
                        target: if target_proxy {
                            IpTarget::Proxy
                        } else {
                            IpTarget::Direct
                        },
                    });
                    self.save_preferences(prefs, "已添加自定义 IP 分流规则（重连后生效）");
                }
                KeyCode::Backspace if focus == 0 => {
                    cidr.pop();
                    self.modal = Some(ModalState::AddIpRule {
                        cidr,
                        target_proxy,
                        focus,
                    });
                }
                KeyCode::Char(c) if focus == 0 => {
                    cidr.push(c);
                    self.modal = Some(ModalState::AddIpRule {
                        cidr,
                        target_proxy,
                        focus,
                    });
                }
                _ => {
                    self.modal = Some(ModalState::AddIpRule {
                        cidr,
                        target_proxy,
                        focus,
                    })
                }
            },
            ModalState::AddAppRule {
                mut value,
                mut is_path,
                mut target,
                mut focus,
            } => match key.code {
                KeyCode::Esc => {}
                KeyCode::Tab => {
                    focus = (focus + 1) % 3;
                    self.modal = Some(ModalState::AddAppRule {
                        value,
                        is_path,
                        target,
                        focus,
                    });
                }
                KeyCode::Char(' ') if focus == 1 => {
                    is_path = !is_path;
                    self.modal = Some(ModalState::AddAppRule {
                        value,
                        is_path,
                        target,
                        focus,
                    });
                }
                KeyCode::Char(' ') if focus == 2 => {
                    target = match target {
                        AppRuleTarget::Direct => AppRuleTarget::Proxy,
                        AppRuleTarget::Proxy => AppRuleTarget::Block,
                        AppRuleTarget::Block => AppRuleTarget::Direct,
                    };
                    self.modal = Some(ModalState::AddAppRule {
                        value,
                        is_path,
                        target,
                        focus,
                    });
                }
                KeyCode::Enter => {
                    let mut prefs = self.snapshot.preferences.clone();
                    prefs.app_routing.rules.push(AppRule {
                        value: value.trim().to_owned(),
                        match_kind: if is_path {
                            AppMatchKind::ProcessPath
                        } else {
                            AppMatchKind::ProcessName
                        },
                        target,
                        label: None,
                    });
                    self.save_preferences(prefs, "已添加进程分流规则（重连后生效）");
                }
                KeyCode::Backspace if focus == 0 => {
                    value.pop();
                    self.modal = Some(ModalState::AddAppRule {
                        value,
                        is_path,
                        target,
                        focus,
                    });
                }
                KeyCode::Char(c) if focus == 0 => {
                    value.push(c);
                    self.modal = Some(ModalState::AddAppRule {
                        value,
                        is_path,
                        target,
                        focus,
                    });
                }
                _ => {
                    self.modal = Some(ModalState::AddAppRule {
                        value,
                        is_path,
                        target,
                        focus,
                    })
                }
            },
        }
    }

    fn save_preferences(&mut self, prefs: chengliu_contract::UserPreferences, ok_msg: impl Into<String>) {
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        let msg = ok_msg.into();
        tokio::spawn(async move {
            match svc.update_preferences(prefs).await {
                Ok(_) => {
                    let _ = tx.send(BgMessage::Toast(msg));
                }
                Err(e) => {
                    let _ = tx.send(BgMessage::Error("保存设置失败".into(), e));
                }
            }
        });
    }

    fn toggle_proxy_mode(&mut self) {
        let next = match self.snapshot.preferences.proxy_mode {
            ProxyMode::LocalProxy => ProxyMode::Tun,
            ProxyMode::Tun => ProxyMode::LocalProxy,
        };
        let mut prefs = self.snapshot.preferences.clone();
        prefs.proxy_mode = next;
        let label = match next {
            ProxyMode::LocalProxy => "已设为本地代理模式（若已连接请重新连接生效）",
            ProxyMode::Tun => "已设为全局网卡 TUN 模式（若已连接请重新连接生效）",
        };
        self.save_preferences(prefs, label);
    }

    fn cycle_routing_mode(&mut self) {
        let next = match self.effective_routing_mode() {
            LocalProxyRoutingMode::Rule => LocalProxyRoutingMode::Global,
            LocalProxyRoutingMode::Global => LocalProxyRoutingMode::Direct,
            LocalProxyRoutingMode::Direct => LocalProxyRoutingMode::Rule,
        };
        let mut prefs = self.snapshot.preferences.clone();
        prefs.local_proxy_routing_mode = next;
        let hot_switch = self.is_connected_or_degraded()
            && self.effective_proxy_mode() == ProxyMode::LocalProxy;
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            let _ = svc.update_preferences(prefs).await;
            if hot_switch {
                match svc.set_routing_mode(next).await {
                    Ok(_) => {
                        let _ = tx.send(BgMessage::Toast(format!(
                            "已热切换分流模式：{}",
                            next.as_clash_mode()
                        )));
                    }
                    Err(e) => {
                        let _ = tx.send(BgMessage::Error("切换分流模式失败".into(), e));
                    }
                }
            } else {
                let _ = tx.send(BgMessage::Toast(format!(
                    "默认分流模式已设为 {}",
                    next.as_clash_mode()
                )));
            }
        });
    }

    fn probable_node_tags(&self) -> Vec<String> {
        self.snapshot
            .running_profile
            .as_ref()
            .or_else(|| self.active_profile())
            .map(|p| {
                p.nodes
                    .iter()
                    .filter(|n| {
                        matches!(
                            n.protocol.to_ascii_uppercase().as_str(),
                            "TUIC" | "VLESS" | "HYSTERIA2"
                        )
                    })
                    .map(|n| n.tag.clone())
                    .collect()
            })
            .unwrap_or_default()
    }

    fn spawn_connect(&mut self) {
        let Some(profile) = self.active_profile().cloned() else {
            self.set_toast("尚未启用任何配置，请先按 3 前往配置页导入或登录");
            return;
        };
        if !self.snapshot.core.verified {
            self.set_toast("代理核心尚未就绪，请按 K 在线安装或使用 `chengliu-tui core install`");
            return;
        }
        self.busy_message = Some("正在启动连接…".into());
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            match svc.connect(profile.id, profile.revision).await {
                Ok(_) => {
                    let _ = tx.send(BgMessage::ClearBusy);
                }
                Err(e) => {
                    let _ = tx.send(BgMessage::Error("连接失败".into(), e));
                }
            }
        });
    }

    fn spawn_disconnect(&mut self) {
        self.busy_message = Some("正在断开连接…".into());
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            match svc.disconnect(None).await {
                Ok(_) => {
                    let _ = tx.send(BgMessage::Toast("已断开连接".into()));
                }
                Err(e) => {
                    let _ = tx.send(BgMessage::Error("断开失败".into(), e));
                }
            }
        });
    }

    fn spawn_cancel_operation(&mut self) {
        let Some(op) = self.snapshot.operation_id.clone() else {
            return;
        };
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            match svc.cancel_operation(op).await {
                Ok(_) => {
                    let _ = tx.send(BgMessage::Toast("已取消当前启动操作".into()));
                }
                Err(e) => {
                    let _ = tx.send(BgMessage::Error("取消操作失败".into(), e));
                }
            }
        });
    }

    fn spawn_resync(&mut self) {
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            match svc.resync_session().await {
                Ok(_) => {
                    let _ = tx.send(BgMessage::Toast("会话状态已重新同步".into()));
                }
                Err(e) => {
                    let _ = tx.send(BgMessage::Error("重新同步失败".into(), e));
                }
            }
        });
    }

    fn spawn_recheck_recovery(&mut self) {
        self.busy_message = Some("正在核查网络恢复状态…".into());
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            match svc.recheck_recovery().await {
                Ok(snap) => {
                    if snap.recovery_items.is_empty() {
                        let _ = tx.send(BgMessage::Toast("恢复检查完成，未发现残留项".into()));
                    } else {
                        let _ = tx.send(BgMessage::Toast(format!(
                            "仍有 {} 项残留待确认，请在日志页查看详情",
                            snap.recovery_items.len()
                        )));
                    }
                }
                Err(e) => {
                    let _ = tx.send(BgMessage::Error("恢复检查失败".into(), e));
                }
            }
        });
    }

    fn spawn_select_node(&mut self, member_tag: String) {
        let group_tag = self
            .snapshot
            .active_group
            .clone()
            .or_else(|| self.active_profile().and_then(|p| p.selector_tag.clone()))
            .unwrap_or_else(|| "proxy".to_string());
        let sid = self.snapshot.session_id.clone();
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        let tag_label = member_tag.clone();
        tokio::spawn(async move {
            match svc.select_node(sid, group_tag, member_tag).await {
                Ok(_) => {
                    let _ = tx.send(BgMessage::Toast(format!("已切换节点：{tag_label}")));
                }
                Err(e) => {
                    let _ = tx.send(BgMessage::Error("切换节点失败".into(), e));
                }
            }
        });
    }

    fn spawn_probe_nodes(&mut self, tags: Vec<String>, auto_best: bool) {
        let Some(sid) = self.snapshot.session_id.clone() else {
            self.set_toast("请先连接成功后再测速");
            return;
        };
        if self.snapshot.phase != ConnectionPhase::Connected || !self.snapshot.control_api_healthy {
            self.set_toast("当前连接状态不可测速");
            return;
        }
        if tags.is_empty() {
            self.set_toast("当前配置没有可测速节点");
            return;
        }
        self.probing = true;
        self.probe_generation = self.probe_generation.wrapping_add(1);
        let generation = self.probe_generation;
        self.probe_summary = Some(format!("正在测速（共 {} 个节点）…", tags.len()));

        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            let chunks: Vec<Vec<String>> = tags
                .chunks(PROBE_BATCH_LIMIT)
                .map(|c| c.to_vec())
                .collect();
            let total_chunks = chunks.len();
            for (idx, chunk) in chunks.into_iter().enumerate() {
                let finished = idx + 1 == total_chunks;
                match svc.probe_nodes(sid.clone(), chunk.clone()).await {
                    Ok(batch) => {
                        let entries = chunk
                            .into_iter()
                            .enumerate()
                            .map(|(k, tag)| {
                                let delay = batch.delays.get(k).copied().flatten();
                                let country = batch.countries.get(k).and_then(|c| c.clone());
                                (tag, delay, country)
                            })
                            .collect();
                        let _ = tx.send(BgMessage::ProbeBatchResult {
                            generation,
                            entries,
                            finished,
                            auto_best,
                        });
                    }
                    Err(e) => {
                        let _ = tx.send(BgMessage::Error("节点测速中止".into(), e));
                        let _ = tx.send(BgMessage::ProbeBatchResult {
                            generation,
                            entries: Vec::new(),
                            finished: true,
                            auto_best: false,
                        });
                        break;
                    }
                }
            }
        });
    }

    fn spawn_preview_file(&mut self, file_path: String, suggested_name: Option<String>) {
        self.busy_message = Some("正在解析并安全检查本地配置…".into());
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            match svc.preview_import_file(file_path, suggested_name).await {
                Ok(preview) => {
                    let _ = tx.send(BgMessage::PreviewReady {
                        preview: Box::new(preview),
                    });
                }
                Err(e) => {
                    let _ = tx.send(BgMessage::Error("导入文件失败".into(), e));
                }
            }
        });
    }

    fn spawn_preview_url(
        &mut self,
        raw_url: String,
        allow_http: bool,
        suggested_name: Option<String>,
    ) {
        self.busy_message = Some("正在拉取远程配置…".into());
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            match svc.preview_import_url(raw_url, allow_http, suggested_name).await {
                Ok(preview) => {
                    let _ = tx.send(BgMessage::PreviewReady {
                        preview: Box::new(preview),
                    });
                }
                Err(e) => {
                    let _ = tx.send(BgMessage::Error("拉取远程配置失败".into(), e));
                }
            }
        });
    }

    fn spawn_portal_login(&mut self, base_url: String, user_name: String, password: String) {
        self.busy_message = Some("正在登录 SBM 账号并获取配置…".into());
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            match svc.begin_portal_login(base_url, user_name, password).await {
                Ok(val) => dispatch_login_step(val, &tx, "登录失败"),
                Err(e) => {
                    let _ = tx.send(BgMessage::Error("登录失败".into(), e));
                }
            }
        });
    }

    fn spawn_resume_portal_login(&mut self, waiting_id: String, server: Option<String>) {
        self.busy_message = Some("正在重试获取 SBM 节点配置…".into());
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            match svc.resume_portal_login(waiting_id, server).await {
                Ok(val) => dispatch_login_step(val, &tx, "重试获取失败"),
                Err(e) => {
                    let _ = tx.send(BgMessage::Error("重试获取失败".into(), e));
                }
            }
        });
    }

    fn spawn_stage_rules(&mut self, preview_id: String, raw_sha256: String, consent_http: bool) {
        self.busy_message = Some("正在暂存分流规则并执行 sing-box check…".into());
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            match svc.stage_rules(preview_id, raw_sha256, consent_http).await {
                Ok(result) => {
                    let _ = tx.send(BgMessage::RulesStaged { result });
                }
                Err(e) => {
                    let _ = tx.send(BgMessage::Error("规则检查失败".into(), e));
                }
            }
        });
    }

    fn spawn_commit_profile(&mut self, staged_id: String, profile_name: String) {
        self.busy_message = Some("正在保存并启用配置…".into());
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        let name_out = profile_name.clone();
        tokio::spawn(async move {
            match svc.commit_profile(staged_id, profile_name, None, true).await {
                Ok(_) => {
                    let _ = tx.send(BgMessage::ProfileCommitted(name_out));
                }
                Err(e) => {
                    let _ = tx.send(BgMessage::Error("保存配置失败".into(), e));
                }
            }
        });
    }

    fn spawn_activate_profile(&mut self, profile_id: String) {
        self.busy_message = Some("正在切换活动配置…".into());
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            match svc.activate_profile(profile_id, true).await {
                Ok(_) => {
                    let _ = tx.send(BgMessage::Toast("已切换当前活动配置".into()));
                }
                Err(e) => {
                    let _ = tx.send(BgMessage::Error("启用配置失败".into(), e));
                }
            }
        });
    }

    fn spawn_rollback_profile(&mut self, profile_id: String) {
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            match svc.rollback_profile(profile_id).await {
                Ok(sum) => {
                    let _ = tx.send(BgMessage::Toast(format!("已回退至第 {} 版", sum.revision)));
                }
                Err(e) => {
                    let _ = tx.send(BgMessage::Error("回退失败".into(), e));
                }
            }
        });
    }

    fn spawn_delete_profile(&mut self, profile_id: String) {
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            match svc.delete_profile(profile_id).await {
                Ok(_) => {
                    let _ = tx.send(BgMessage::Toast("已删除配置".into()));
                }
                Err(e) => {
                    let _ = tx.send(BgMessage::Error("删除失败".into(), e));
                }
            }
        });
    }

    fn spawn_sync_portal_or_refresh(&mut self) {
        if let Some(pid) = self.snapshot.portal_profile_id.clone() {
            let rev = self
                .snapshot
                .profiles
                .iter()
                .find(|p| p.id == pid)
                .map(|p| p.revision)
                .unwrap_or(1);
            self.busy_message = Some("正在同步 SBM 账号配置…".into());
            let svc = self.service.clone();
            let tx = self.bg_tx.clone();
            tokio::spawn(async move {
                match svc.sync_portal_config(pid, rev).await {
                    Ok(res) => {
                        let text = serde_json::to_value(&res)
                            .ok()
                            .map(|v| {
                                if v.get("changed").and_then(|b| b.as_bool()) == Some(true) {
                                    "发现新配置更新，请刷新或预览保存".to_string()
                                } else {
                                    "账号配置已是最新".to_string()
                                }
                            })
                            .unwrap_or_else(|| "同步完成".into());
                        let _ = tx.send(BgMessage::Toast(text));
                    }
                    Err(e) => {
                        let _ = tx.send(BgMessage::Error("同步失败".into(), e));
                    }
                }
            });
            self.refresh_portal_background();
        } else if let Some(p) = self.snapshot.profiles.get(self.profile_selected).cloned() {
            if p.source_kind == chengliu_contract::ProfileSourceKind::RemoteUrl {
                self.busy_message = Some("正在刷新远程订阅…".into());
                let svc = self.service.clone();
                let tx = self.bg_tx.clone();
                tokio::spawn(async move {
                    match svc.refresh_profile_preview(p.id, p.source_is_http).await {
                        Ok(preview) => {
                            let _ = tx.send(BgMessage::PreviewReady {
                                preview: Box::new(preview),
                            });
                        }
                        Err(e) => {
                            let _ = tx.send(BgMessage::Error("刷新订阅失败".into(), e));
                        }
                    }
                });
            } else {
                self.set_toast("本地文件配置不支持远程同步，请按 i 重新导入");
            }
        }
    }

    fn spawn_portal_logout(&mut self) {
        let Some(pid) = self.snapshot.portal_profile_id.clone() else {
            self.set_toast("当前未登录 SBM 账号");
            return;
        };
        self.busy_message = Some("正在退出 SBM 账号…".into());
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            match svc.portal_logout(pid).await {
                Ok(_) => {
                    let _ = tx.send(BgMessage::Toast("已退出 SBM 账号并清理本地令牌".into()));
                }
                Err(e) => {
                    let _ = tx.send(BgMessage::Error("退出账号失败".into(), e));
                }
            }
        });
        self.portal_overview = None;
        self.portal_announcements = None;
    }

    pub fn refresh_portal_background(&self) {
        let Some(pid) = self.snapshot.portal_profile_id.clone() else {
            return;
        };
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            match svc.portal_overview(pid.clone()).await {
                Ok(val) => {
                    let _ = tx.send(BgMessage::PortalOverview(val));
                }
                Err(e) => {
                    let _ = tx.send(BgMessage::PortalError(e.user_message));
                }
            }
            if let Ok(val) = svc.portal_announcements(pid).await {
                let _ = tx.send(BgMessage::PortalAnnouncements(val));
            }
        });
    }

    fn show_portal_announcements_modal(&mut self) {
        let Some(ann) = &self.portal_announcements else {
            self.set_toast("暂无公告信息");
            return;
        };
        let items = ann
            .get("items")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        if items.is_empty() {
            self.set_toast("当前没有有效公告");
            return;
        }
        let mut lines = Vec::new();
        for item in items.iter().take(6) {
            let title = item
                .get("title")
                .and_then(|v| v.as_str())
                .unwrap_or("公告");
            let content = item
                .get("content")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            lines.push(format!("■ {title}\n{content}\n"));
        }
        self.modal = Some(ModalState::Message {
            title: "SBM 平台公告".into(),
            body: lines.join("\n"),
        });
    }

    fn spawn_install_core_online(&mut self) {
        self.busy_message = Some("正在下载并校验官方 sing-box 内核…".into());
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            match svc.prepare_core_online().await {
                Ok(info) => {
                    let _ = tx.send(BgMessage::Toast(format!(
                        "代理核心 v{} ({}) 已就绪",
                        info.target_version, info.target_arch
                    )));
                }
                Err(e) => {
                    let _ = tx.send(BgMessage::Error("核心安装失败".into(), e));
                }
            }
        });
    }

    fn spawn_check_update(&mut self) {
        self.busy_message = Some("正在检查 GitHub Releases 更新…".into());
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            match svc.check_app_update().await {
                Ok(info) => {
                    let msg = info
                        .message
                        .unwrap_or_else(|| format!("当前版本 v{}", info.current_version));
                    let _ = tx.send(BgMessage::MessageModal {
                        title: "应用更新检查".into(),
                        body: format!("{msg}\n\n发布页：{}", info.release_page_url),
                    });
                }
                Err(e) => {
                    let _ = tx.send(BgMessage::Error("检查更新失败".into(), e));
                }
            }
        });
    }
}

fn dispatch_login_step(
    val: serde_json::Value,
    tx: &mpsc::UnboundedSender<BgMessage>,
    err_ctx: &str,
) {
    if let Some(waiting_id) = val.get("waiting_id").and_then(|v| v.as_str()) {
        let applied = val.get("applied").and_then(|v| v.as_u64()).unwrap_or(0) as usize;
        let enabled = val.get("enabled").and_then(|v| v.as_u64()).unwrap_or(0) as usize;
        let reason = val
            .get("reason")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let servers = val
            .get("servers")
            .and_then(|v| v.as_object())
            .map(|m| {
                m.iter()
                    .map(|(k, v)| (k.clone(), v.as_str().unwrap_or(k).to_string()))
                    .collect()
            })
            .unwrap_or_default();
        let _ = tx.send(BgMessage::PortalWaiting {
            waiting_id: waiting_id.to_string(),
            applied,
            enabled,
            reason,
            servers,
        });
        return;
    }
    match serde_json::from_value::<ImportPreview>(val) {
        Ok(preview) => {
            let _ = tx.send(BgMessage::PreviewReady {
                preview: Box::new(preview),
            });
        }
        Err(_) => {
            let _ = tx.send(BgMessage::Error(
                err_ctx.into(),
                AppError::new(
                    chengliu_contract::ErrorCode::Internal,
                    chengliu_contract::ErrorStage::Internal,
                    "无法解析 SBM 登录返回内容",
                ),
            ));
        }
    }
}
