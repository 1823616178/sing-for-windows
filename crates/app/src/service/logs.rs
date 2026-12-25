use super::*;
use chengliu_contract::{KernelErrorKind, ProbeIssue, ReadinessStep, MAX_STARTUP_FAILURES};
use chrono::Local;

// Free-form node names, URLs, profile names and unprocessed kernel output must
// not enter diagnostics. Kernel lines are redacted by the helper before display.
pub(super) enum Diagnostic {
    Message(&'static str),
    StartFailure(StartupFailure),
    SwitchFailure(ErrorCode),
    RoutingModeChanged(LocalProxyRoutingMode),
    RoutingModeFailure(ErrorCode),
    SystemProxyFailure(ErrorCode),
    Saved(u64),
    RolledBack(u64),
    Rules(u32, u32, bool),
    /// A single complete kernel output line, already redacted by the helper.
    KernelLine(String),
    KernelLinesDropped(u64),
    CoreFailure(ErrorCode),
    PortalSyncFailure(ErrorCode),
    KernelExited(Option<u32>, Vec<KernelErrorKind>),
    UpdateAvailable,
    UpdateCheckFailed(ErrorCode),
    AutoReconnect(u64, u32),
    AutoReconnectDisconnectFailure(ErrorCode),
    AutoReconnectFailure(ErrorCode),
}
impl From<&'static str> for Diagnostic {
    fn from(message: &'static str) -> Self {
        Self::Message(message)
    }
}
fn describe_error_code(code: ErrorCode) -> &'static str {
    use ErrorCode::*;
    match code {
        ValidationFailed | UrlInvalid | UrlPlaintextRequiresConsent | UrlUserinfoForbidden
        | UrlSsrfBlocked | UrlRedirectLimitExceeded | UrlHttpsDowngrade | InputTooLarge
        | InputNotUtf8 | InputHtmlResponse | JsonDuplicateKey | JsonTooDeep | JsonInvalid => {
            "参数或内容格式无效"
        }
        WhitelistBlocked => "配置未通过安全检查",
        CoreMissing => "尚未安装代理核心",
        CoreIntegrityFailed | CoreArchMismatch | CoreVersionMismatch => "代理核心校验未通过",
        RuleSetPartialFailure | RuleSetConsentStale => "分流规则准备未完成",
        KernelCheckFailed => "配置格式检查未通过",
        ElevationDenied => "已取消管理员授权",
        ElevationFailed => "无法获取管理员权限",
        IpcDisconnected | IpcAuthFailed => "后台助手通信异常",
        ReadinessTimeout => "启动等待超时",
        PortConflict => "本地端口被其他程序占用",
        KernelExited => "代理核心意外退出",
        ControlApiLost => "与代理核心失去联系",
        SelectorMemberMissing => "找不到所选节点",
        RecoveryPending => "存在未还原的网络设置",
        ProfileNotFound | RevisionConflict | ProfileActiveCannotDelete => "配置状态已变化",
        PortalSessionExpired | PortalSignedOut => "登录已失效，请重新登录",
        UpdateCheckFailed | UpdateIntegrityFailed | UpdateLaunchFailed => "检查或安装更新失败",
        Busy | OperationCancelled => "当前操作忙碌或已取消",
        Storage => "本地文件读写失败",
        Internal => "程序内部错误",
    }
}

impl Diagnostic {
    fn render(self) -> String {
        match self {
            Self::Message(s) => s.into(),
            Self::StartFailure(failure) => describe_failure(&failure),
            Self::SwitchFailure(code) => {
                format!("切换节点失败：{}", describe_error_code(code))
            }
            Self::RoutingModeChanged(mode) => match mode {
                LocalProxyRoutingMode::Rule => "已切换为规则模式（国内直连，海外走代理）".into(),
                LocalProxyRoutingMode::Global => "已切换为全局模式（全部流量走代理）".into(),
                LocalProxyRoutingMode::Direct => "已切换为直连模式（本地代理流量全部直连）".into(),
            },
            Self::RoutingModeFailure(code) => {
                format!("切换分流模式失败：{}", describe_error_code(code))
            }
            Self::SystemProxyFailure(code) => {
                format!("修改 Windows 系统代理失败：{}", describe_error_code(code))
            }
            Self::Saved(rev) => format!("配置已保存（第 {rev} 版）"),
            Self::RolledBack(rev) => format!("已恢复到上一个可用版本（第 {rev} 版）"),
            Self::Rules(n, total, passed) => format!(
                "分流规则已准备完成（{n}/{total}），{}",
                if passed {
                    "配置检查已通过"
                } else {
                    "等待安装代理核心后检查"
                }
            ),
            Self::KernelLine(line) => line,
            Self::KernelLinesDropped(count) => {
                format!("日志刷屏过快，已省略较早的 {count} 条记录")
            }
            Self::CoreFailure(code) => {
                format!("代理核心安装失败：{}", describe_error_code(code))
            }
            Self::PortalSyncFailure(code) => {
                format!("账号配置同步失败：{}", describe_error_code(code))
            }
            Self::KernelExited(exit_code, kinds) => {
                let mut msg = "代理核心意外退出，正在自动检查并还原网络设置".to_string();
                if let Some(code) = exit_code {
                    msg.push_str(&format!("（退出码 {}）", format_exit_code(code)));
                }
                if !kinds.is_empty() {
                    let mut uniq: Vec<KernelErrorKind> = Vec::new();
                    for k in kinds {
                        if !uniq.contains(&k) {
                            uniq.push(k);
                        }
                    }
                    let labels: Vec<&str> = uniq
                        .into_iter()
                        .take(3)
                        .map(describe_kernel_error_kind)
                        .collect();
                    msg.push_str(&format!("，可能原因：{}", labels.join("、")));
                }
                msg
            }
            Self::UpdateAvailable => "发现澄流新版本，可在设置页查看并更新".into(),
            Self::UpdateCheckFailed(code) => {
                format!("检查更新失败：{}", describe_error_code(code))
            }
            Self::AutoReconnect(secs, attempt) => format!(
                "TUN 策略路由持续异常，将在 {secs} 秒后自动重建连接（第 {attempt} 次尝试）"
            ),
            Self::AutoReconnectDisconnectFailure(code) => {
                format!("自动重建前断开旧会话失败：{}", describe_error_code(code))
            }
            Self::AutoReconnectFailure(code) => {
                format!("自动重建连接失败：{}", describe_error_code(code))
            }
        }
    }
}

fn describe_probe(issue: ProbeIssue) -> String {
    match issue {
        ProbeIssue::Timeout => "请求超时".into(),
        ProbeIssue::Connect => "无法建立连接".into(),
        ProbeIssue::Transport => "传输失败".into(),
        ProbeIssue::Http(status) => format!("HTTP {status}"),
        ProbeIssue::InvalidResponse => "响应格式无效".into(),
        ProbeIssue::SelectorMissing => "未找到预期节点组".into(),
    }
}

fn describe_kernel_error_kind(kind: KernelErrorKind) -> &'static str {
    use KernelErrorKind::*;
    match kind {
        PermissionDenied => "权限不足",
        TunDriverOrAdapter => "Wintun 虚拟网卡初始化失败",
        RouteOrDnsConfig => "系统路由或 DNS 配置失败",
        PortInUse => "监听端口被占用",
        RuleSetLoad => "规则集文件加载失败",
        ConfigInvalid => "运行配置无效",
        UpstreamOrTls => "上游连接或 TLS 握手失败",
        DnsResolve => "DNS 解析失败",
        ProcessCrash => "内核异常崩溃",
        MissingDependency => "缺少系统运行库或依赖 DLL",
        Unknown => "未分类内核错误",
    }
}

fn format_exit_code(code: u32) -> String {
    if code >= 0x8000_0000 {
        format!("0x{code:08X}")
    } else {
        code.to_string()
    }
}

fn describe_step(step: ReadinessStep) -> String {
    use ReadinessStep::*;
    match step {
        ControlPort => "未发现由内核监听的控制端口",
        PortLookup => "无法查询控制端口归属",
        PortConflict => "其他进程占用了控制端口",
        Version(issue) => return format!("控制接口 /version {}", describe_probe(issue)),
        Selector(issue) => return format!("节点组接口 /proxies {}", describe_probe(issue)),
        NetworkQuery => "无法读取 Windows 网卡或路由表",
        AdapterMissing => "未检测到 TUN 网卡",
        AdapterDown => "TUN 网卡尚未启用",
        RouteMissing => "TUN 网卡已启用，未检测到有效接管路由",
        DnsMissing => "TUN 网卡与路由已生效，未检测到隧道 DNS 配置",
        MixedPort => "本地代理端口未监听",
        MixedPortConflict => "其他进程占用了本地代理端口",
        MixedPortLookup => "无法查询本地代理端口归属",
        ReadMode => "无法从 /configs 读取分流模式",
        SetMode => "切换或回读分流模式失败",
    }
    .into()
}

fn describe_failure(failure: &StartupFailure) -> String {
    use std::fmt::Write;
    let heading = match failure.mode {
        ProxyMode::Tun => "TUN 启动失败",
        ProxyMode::LocalProxy => "本地代理启动失败",
    };
    let mut msg = format!("{heading}（{:?} / {:?}）", failure.stage, failure.code);
    if let Some(r) = &failure.report {
        let status = if r.exited {
            "内核提前退出，最后检查"
        } else {
            "未通过"
        };
        let _ = write!(
            msg,
            "\n{status} · {}。等待 {} ms，共检查 {} 次。",
            describe_step(r.step),
            r.elapsed_ms,
            r.attempts
        );
        if let Some(task) = r.slow_task {
            use chengliu_contract::SlowStartupTask::*;
            let stage = match task {
                TunOpen => "打开或配置 TUN 虚拟网卡",
                TunStack => "启动 TUN 协议栈",
                TunInterface => "启用 TUN 接口并配置路由",
                Inbound => "初始化入站服务",
                ClashServer => "启动本机控制服务",
            };
            let _ = write!(msg, "\n内核曾报告耗时过长的步骤：{stage}。");
        }
        if let Some(ms) = r.port_ready_ms {
            let _ = write!(msg, "\n控制端口归属已确认（{ms} ms）");
            if let Some(api) = r.api_ready_ms {
                let _ = write!(msg, "，控制接口和节点组已就绪（{api} ms）");
            }
            msg.push('。');
        }
        if let Some(code) = r.exit_code {
            let label = if r.exited {
                "内核退出码"
            } else {
                "启动回滚后的退出码"
            };
            let _ = write!(msg, "\n{label}：{}。", format_exit_code(code));
        }
        if !r.error_kinds.is_empty() {
            let labels: Vec<&str> = r
                .error_kinds
                .iter()
                .copied()
                .map(describe_kernel_error_kind)
                .collect();
            let _ = write!(msg, "\n内核错误分类：{}。", labels.join("、"));
        }
        if r.warnings > 0 || r.errors > 0 {
            let _ = write!(
                msg,
                "\n启动期间采集到 {} 条内核警告、{} 条错误。",
                r.warnings, r.errors
            );
        }
        if r.dropped_log_lines > 0 {
            let _ = write!(
                msg,
                "\n内核日志产生过快，另有 {} 条较早日志未保留。",
                r.dropped_log_lines
            );
        }
    } else {
        let hint = match failure.code {
            ErrorCode::CoreMissing => "尚未安装代理核心（sing-box），请先前往设置页安装。",
            ErrorCode::CoreIntegrityFailed => "程序文件校验未通过，建议重新安装澄流或代理核心。",
            ErrorCode::PortConflict => "本地代理端口被其他软件占用了，请在设置中更换端口号后重试。",
            ErrorCode::IpcDisconnected => "与后台助手断开连接，请检查网络设置是否需要恢复。",
            ErrorCode::IpcAuthFailed => "后台助手身份核验未通过，建议重新安装澄流。",
            ErrorCode::ElevationFailed => "无法启动管理员权限助手，请检查安装文件完整性与系统权限设置。",
            ErrorCode::KernelCheckFailed => "代理核心检查配置未通过，请刷新或更换配置后重试。",
            ErrorCode::ProfileNotFound => "找不到要使用的配置版本，请重新导入或同步配置。",
            ErrorCode::RevisionConflict => "配置刚刚发生了变更，请重新确认后再连接。",
            ErrorCode::RuleSetPartialFailure => "分流规则文件缺失或未下载完成，请刷新配置重新准备规则。",
            ErrorCode::WhitelistBlocked => "当前配置未通过安全检查，请查看配置详情或更换配置。",
            ErrorCode::Storage => "无法读写本地文件，请检查磁盘剩余空间与文件夹权限。",
            ErrorCode::RecoveryPending => "上次异常退出后仍有未还原的网络设置，请先点击「重新检查」。",
            _ => "",
        };
        if !hint.is_empty() {
            msg.push('\n');
            msg.push_str(hint);
        }
    }
    msg
}

pub(super) fn restore_failures(failures: &[StartupFailure]) -> VecDeque<LogEntry> {
    failures
        .iter()
        .enumerate()
        .map(|(i, failure)| LogEntry {
            seq: (failures.len() - i) as u64,
            timestamp_ms: failure.timestamp_ms,
            level: LogLevel::Error,
            message: describe_failure(failure),
        })
        .collect()
}

impl AppService {
    pub(super) fn push_kernel_lines(&self, lines: &[String]) {
        self.push_kernel_lines_with_levels(lines, &[]);
    }

    pub(super) fn push_kernel_lines_with_levels(&self, lines: &[String], levels: &[String]) {
        for (index, line) in lines.iter().enumerate() {
            let lower = line.to_ascii_lowercase();
            let level = match levels.get(index).map(String::as_str) {
                Some("ERROR") => LogLevel::Error,
                Some("WARN") => LogLevel::Warn,
                Some("INFO") => LogLevel::Info,
                _ if line.contains("ERROR")
                    || line.contains("FATAL")
                    || lower.starts_with("panic:")
                    || lower.contains("fatal error:")
                    || lower.contains("runtime error:") =>
                {
                    LogLevel::Error
                }
                _ if line.contains("WARN") => LogLevel::Warn,
                _ => LogLevel::Info,
            };
            self.push_log(level, Diagnostic::KernelLine(line.clone()));
        }
    }

    pub(super) fn record_start_failure(&self, mode: ProxyMode, err: &AppError) {
        if let Some(report) = err.readiness.as_deref() {
            self.push_kernel_lines(&report.recent_log_lines);
        }
        let mut failure = StartupFailure {
            timestamp_ms: Utc::now().timestamp_millis(),
            mode,
            stage: err.stage,
            code: err.code,
            report: err.readiness.as_deref().cloned(),
        };
        if let Some(report) = &mut failure.report {
            report.recent_log_lines.clear();
        }
        let mut history = self.startup_failures.lock().unwrap();
        history.insert(0, failure.clone());
        history.truncate(MAX_STARTUP_FAILURES);
        self.push_log(LogLevel::Error, Diagnostic::StartFailure(failure));
        if self.store.save_startup_failures(&history).is_err() {
            self.push_log(LogLevel::Warn, "故障记录保存失败，本次记录仅在当前窗口可见");
        }
    }

    pub fn clear_logs(&self) -> Result<AppSnapshot, AppError> {
        let mut history = self.startup_failures.lock().unwrap();
        // Keep both views intact if Windows denies deletion. The caller can retry.
        self.store.save_startup_failures(&[])?;
        history.clear();
        {
            let mut inner = self.inner.lock().unwrap();
            inner.logs.clear();
            inner.startup_diagnostics.clear();
        }
        drop(history);
        self.emit_snapshot();
        Ok(self.get_snapshot())
    }

    pub fn export_sanitized_logs(&self) -> String {
        let manifest = current_manifest();
        let (mut out, entries, recent_count) = {
            let inner = self.inner.lock().unwrap();
            let mode = inner
                .active_proxy_mode
                .unwrap_or(inner.preferences.proxy_mode);
            let platform_name = if cfg!(windows) {
                "Windows"
            } else if cfg!(target_os = "linux") {
                "Linux"
            } else {
                std::env::consts::OS
            };
            let header = format!(
                "# 澄流脱敏运行摘要 | 客户端 v{} | {platform_name} {}\n\
                 生成时间 {}\n目标内核 sing-box v{} | 校验通过 {}\n\
                 代理模式 {mode:?} | 连接状态 {:?}\n\n\
                 ## 最近运行事件（{} 条，最新在前）\n",
                env!("CARGO_PKG_VERSION"),
                manifest.arch,
                Local::now().format("%Y-%m-%d %H:%M:%S %:z"),
                manifest.version,
                if inner.core.verified { "是" } else { "否" },
                inner.coordinator.state().phase,
                inner.logs.len(),
            );
            let mut entries = inner.logs.clone();
            // Both queues share sequence numbers. Append only diagnostics that
            // have already rotated out of the runtime queue.
            let oldest = entries.back().map_or(u64::MAX, |entry| entry.seq);
            entries.extend(
                inner
                    .startup_diagnostics
                    .iter()
                    .filter(|e| e.seq < oldest)
                    .cloned(),
            );
            (header, entries, inner.logs.len())
        };
        for (index, entry) in entries.iter().enumerate() {
            if index == recent_count {
                out.push_str("\n## 更早的启动诊断\n");
            }
            let lvl = match entry.level {
                LogLevel::Info => "INFO",
                LogLevel::Warn => "WARN",
                LogLevel::Error => "ERROR",
            };
            let ts = chrono::DateTime::from_timestamp_millis(entry.timestamp_ms)
                .map(|dt| {
                    dt.with_timezone(&Local)
                        .format("%Y-%m-%d %H:%M:%S %:z")
                        .to_string()
                })
                .unwrap_or_else(|| "00:00:00".to_string());
            out.push_str(&format!("{ts} [{lvl}] {}\n", redact_text(&entry.message)));
        }
        out
    }

    pub(super) fn push_log(&self, level: LogLevel, message: impl Into<Diagnostic>) {
        let diagnostic = message.into();
        let failure_time = match &diagnostic {
            Diagnostic::StartFailure(failure) => Some(failure.timestamp_ms),
            _ => None,
        };
        let clean = diagnostic.render();
        let now = failure_time.unwrap_or_else(|| Utc::now().timestamp_millis());
        let mut inner = self.inner.lock().unwrap();
        let entry = {
            inner.seq += 1;
            let entry = LogEntry {
                seq: inner.seq,
                timestamp_ms: now,
                level,
                message: clean,
            };
            if inner.logs.len() >= MAX_LOG_ENTRIES {
                inner.logs.pop_back();
            }
            inner.logs.push_front(entry.clone());
            if failure_time.is_some() {
                inner.startup_diagnostics.push_front(entry.clone());
                inner.startup_diagnostics.truncate(MAX_STARTUP_FAILURES);
            }
            entry
        };
        let _ = self.events.send(AppEvent::LogAppended {
            seq: entry.seq,
            observed_at_ms: now,
            entry,
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chengliu_contract::ReadinessReport;

    #[test]
    fn old_control_port_timeout_does_not_imply_an_api_or_tun_error() {
        let failure: StartupFailure = serde_json::from_value(serde_json::json!({
            "timestamp_ms": 0, "mode": "tun", "stage": "readiness",
            "code": "readiness_timeout", "report": {
                "step": "control_port", "elapsed_ms": 20075, "attempts": 146,
                "port_ready_ms": null, "api_ready_ms": null, "exited": false,
                "warnings": 3, "errors": 0
            }
        }))
        .unwrap();
        let msg = describe_failure(&failure);
        assert!(msg.contains("未发现由内核监听的控制端口"));
        assert!(msg.contains("146 次"));
        assert!(!msg.contains("耗时过长"));
        assert!(!msg.contains("/version"));
    }

    #[test]
    fn failed_start_keeps_kernel_lines_in_memory_but_out_of_persistent_history() {
        let dir = tempfile::tempdir().unwrap();
        let svc = AppService::new(
            ProfileStore::new(dir.path().into()).unwrap(),
            Arc::new(crate::FakeKernelRuntime::new()),
            AppConfig::default(),
        )
        .unwrap();
        let mut err = AppError::new(
            ErrorCode::ReadinessTimeout,
            ErrorStage::Readiness,
            "启动超时",
        );
        err.readiness = Some(Box::new(
            serde_json::from_value(serde_json::json!({
                "step": "control_port", "elapsed_ms": 20000, "attempts": 100,
                "port_ready_ms": null, "api_ready_ms": null, "exited": false,
                "warnings": 0, "errors": 1,
                "recent_log_lines": [
                    "INFO[0001] 正在启动 TUN 协议栈",
                    "FATAL[0002] 启动失败：权限不足"
                ]
            }))
            .unwrap(),
        ));
        svc.record_start_failure(ProxyMode::Tun, &err);
        let snapshot = svc.get_snapshot();
        assert!(
            snapshot
                .logs
                .iter()
                .any(|entry| entry.message == "INFO[0001] 正在启动 TUN 协议栈")
        );
        assert!(
            snapshot
                .logs
                .iter()
                .any(|entry| entry.message == "FATAL[0002] 启动失败：权限不足"
                    && entry.level == LogLevel::Error)
        );
        let stored = std::fs::read_to_string(dir.path().join("startup-failures.json")).unwrap();
        assert!(!stored.contains("recent_log_lines"));
        assert!(!stored.contains("正在启动"));
        assert!(!stored.contains("权限不足"));
    }

    #[test]
    fn panic_lines_and_helper_levels_keep_their_severity() {
        let dir = tempfile::tempdir().unwrap();
        let svc = AppService::new(
            ProfileStore::new(dir.path().into()).unwrap(),
            Arc::new(crate::FakeKernelRuntime::new()),
            AppConfig::default(),
        )
        .unwrap();
        svc.push_kernel_lines(&["panic: runtime error: test".to_owned()]);
        assert_eq!(svc.get_snapshot().logs[0].level, LogLevel::Error);
        svc.push_kernel_lines_with_levels(
            &["INFO request contains ERROR as text".to_owned()],
            &["INFO".to_owned()],
        );
        assert_eq!(svc.get_snapshot().logs[0].level, LogLevel::Info);
    }

    #[test]
    fn startup_history_survives_runtime_log_rotation() {
        let dir = tempfile::tempdir().unwrap();
        let svc = AppService::new(
            ProfileStore::new(dir.path().into()).unwrap(),
            Arc::new(crate::FakeKernelRuntime::new()),
            AppConfig::default(),
        )
        .unwrap();
        let err = AppError::new(ErrorCode::PortConflict, ErrorStage::Launch, "secret-node");
        svc.record_start_failure(ProxyMode::LocalProxy, &err);
        let before = svc.get_snapshot();
        assert_eq!(before.startup_diagnostics, &before.logs[..1]);
        let summary = svc.export_sanitized_logs();
        assert!(summary.contains(concat!("客户端 v", env!("CARGO_PKG_VERSION"))));
        assert_eq!(summary.matches("PortConflict").count(), 1);
        assert!(!summary.contains("更早的启动诊断"));
        for _ in 0..MAX_LOG_ENTRIES {
            svc.push_log(LogLevel::Info, "运行事件");
        }
        let after = svc.get_snapshot();
        assert_eq!(after.logs.len(), MAX_LOG_ENTRIES);
        assert!(after.logs.iter().all(|e| e.level == LogLevel::Info));
        assert_eq!(after.startup_diagnostics, before.startup_diagnostics);
        assert!(!after.startup_diagnostics[0].message.contains("secret-node"));
        let summary = svc.export_sanitized_logs();
        assert!(summary.contains("更早的启动诊断"));
        assert_eq!(summary.matches("PortConflict").count(), 1);
        assert!(!summary.contains("secret-node"));
        assert!(svc.clear_logs().unwrap().startup_diagnostics.is_empty());
        assert!(!svc.export_sanitized_logs().contains("PortConflict"));
    }

    #[test]
    fn separates_tun_route_and_control_failures() {
        let mut failure = StartupFailure {
            timestamp_ms: 0,
            mode: ProxyMode::Tun,
            stage: ErrorStage::Readiness,
            code: ErrorCode::ReadinessTimeout,
            report: Some(ReadinessReport {
                step: ReadinessStep::RouteMissing,
                slow_task: None,
                elapsed_ms: 20010,
                attempts: 45,
                port_ready_ms: Some(124),
                api_ready_ms: Some(830),
                exited: false,
                exit_code: None,
                warnings: 0,
                errors: 0,
                error_kinds: Vec::new(),
                recent_log_lines: Vec::new(),
                dropped_log_lines: 0,
            }),
        };
        let msg = describe_failure(&failure);
        assert!(msg.contains("有效接管路由"));
        assert!(msg.contains("830 ms"));
        assert!(!msg.contains("内核提前退出"));
        failure.report.as_mut().unwrap().step = ReadinessStep::DnsMissing;
        let msg = describe_failure(&failure);
        assert!(msg.contains("隧道 DNS"));
        failure.report.as_mut().unwrap().exit_code = Some(1);
        let msg = describe_failure(&failure);
        assert!(msg.contains("启动回滚后的退出码"));
        assert!(!msg.contains("内核提前退出"));
        let r = failure.report.as_mut().unwrap();
        r.step = ReadinessStep::Version(ProbeIssue::Timeout);
        r.api_ready_ms = None;
        r.exited = true;
        r.exit_code = Some(0xC000_0135);
        r.error_kinds = vec![KernelErrorKind::MissingDependency];
        let msg = describe_failure(&failure);
        assert!(msg.contains("/version 请求超时"));
        assert!(msg.contains("内核提前退出"));
        assert!(msg.contains("0xC0000135"));
        assert!(msg.contains("缺少系统运行库或依赖 DLL"));
        assert!(!msg.contains("节点组已就绪"));
    }
}
