use super::*;

// Free-form node names, URLs, profile names and kernel output must not enter
// diagnostics. Only literals or the following typed fields can be logged.
pub(super) enum Diagnostic {
    Message(&'static str),
    StartFailure(ErrorStage, ErrorCode),
    SwitchFailure(ErrorCode),
    RoutingModeChanged(LocalProxyRoutingMode),
    RoutingModeFailure(ErrorCode),
    SystemProxyFailure(ErrorCode),
    Saved(u64),
    RolledBack(u64),
    Rules(u32, u32, bool),
    KernelEvents(usize),
    KernelWarnings(usize),
    KernelErrors(usize),
    UpdateAvailable,
    UpdateCheckFailed(ErrorCode),
}
impl From<&'static str> for Diagnostic {
    fn from(message: &'static str) -> Self {
        Self::Message(message)
    }
}
impl Diagnostic {
    fn render(self) -> String {
        match self {
            Self::Message(s) => s.into(),
            Self::StartFailure(stage, code) => format!("启动失败（{stage:?} / {code:?}）"),
            Self::SwitchFailure(code) => format!("切换节点失败（{code:?}）"),
            Self::RoutingModeChanged(mode) => match mode {
                LocalProxyRoutingMode::Rule => "本地代理已切换为规则模式并回读核实".into(),
                LocalProxyRoutingMode::Global => "本地代理已切换为全局模式并回读核实".into(),
            },
            Self::RoutingModeFailure(code) => format!("切换分流模式失败（{code:?}）"),
            Self::SystemProxyFailure(code) => format!("更新 Windows 系统代理失败（{code:?}）"),
            Self::Saved(rev) => format!("已保存配置（版本 {rev}）"),
            Self::RolledBack(rev) => format!("已恢复至上一成功版本（版本 {rev}）"),
            Self::Rules(n, total, passed) => format!(
                "规则快照准备完成（{n}/{total}），{}",
                if passed {
                    "内核检查通过"
                } else {
                    "等待内核检查"
                }
            ),
            Self::KernelEvents(count) => format!("收到 {count} 条内核运行事件"),
            Self::KernelWarnings(count) => format!("检测到 {count} 条内核警告事件"),
            Self::KernelErrors(count) => format!("检测到 {count} 条内核错误事件"),
            Self::UpdateAvailable => "检测到新的客户端发行版本".into(),
            Self::UpdateCheckFailed(code) => format!("检查客户端更新失败（{code:?}）"),
        }
    }
}

impl AppService {
    pub fn clear_logs(&self) -> AppSnapshot {
        {
            let mut inner = self.inner.lock().unwrap();
            inner.logs.clear();
        }
        self.emit_snapshot();
        self.get_snapshot()
    }

    pub fn export_sanitized_logs(&self) -> String {
        let entries = self.inner.lock().unwrap().logs.clone();
        let mut out = String::new();
        out.push_str(&format!(
            "# 澄流脱敏运行摘要 | sing-box v{} ({})\n",
            current_manifest().version,
            format_args!("windows/{}", current_manifest().arch)
        ));
        for entry in &entries {
            let lvl = match entry.level {
                LogLevel::Info => "INFO",
                LogLevel::Warn => "WARN",
                LogLevel::Error => "ERROR",
            };
            let ts = chrono::DateTime::from_timestamp_millis(entry.timestamp_ms)
                .map(|dt| dt.format("%H:%M:%S").to_string())
                .unwrap_or_else(|| "00:00:00".to_string());
            out.push_str(&format!("{ts} [{lvl}] {}\n", redact_text(&entry.message)));
        }
        out
    }

    pub(super) fn push_log(&self, level: LogLevel, message: impl Into<Diagnostic>) {
        let clean = message.into().render();
        let now = Utc::now().timestamp_millis();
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
            entry
        };
        let _ = self.events.send(AppEvent::LogAppended {
            seq: entry.seq,
            observed_at_ms: now,
            entry,
        });
    }
}
