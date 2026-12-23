use chengliu_contract::{KernelErrorKind, SlowStartupTask};
use std::collections::{BTreeSet, VecDeque};
use std::io::BufRead;

/// Upper bound of retained kernel log lines kept in memory for the UI.
pub const MAX_RETAINED_LOG_LINES: usize = 200;
/// Per-line cap so a single pathological line cannot blow up IPC or memory budgets.
pub const MAX_RETAINED_LINE_CHARS: usize = 2_000;
/// Per-line raw byte cap when scanning kernel stdout/stderr.
pub const MAX_KERNEL_LINE_BYTES: usize = 64 * 1024;

#[derive(Default)]
pub struct KernelLogs {
    levels: VecDeque<&'static str>,
    lines: VecDeque<String>,
    dropped_log_lines: u64,
    sensitive_terms: Vec<String>,
    error_kinds: VecDeque<KernelErrorKind>,
    startup_error_kinds: BTreeSet<KernelErrorKind>,
    slow_task: Option<SlowStartupTask>,
}

pub fn strip_ansi(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    let mut chars = line.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '\x1b' && chars.peek() == Some(&'[') {
            chars.next();
            for next in chars.by_ref() {
                if ('@'..='~').contains(&next) {
                    break;
                }
            }
        } else {
            out.push(ch);
        }
    }
    out
}

fn decode_kernel_line(bytes: &[u8], truncated: bool) -> String {
    if truncated {
        for index in bytes.len().saturating_sub(3)..bytes.len() {
            let width = match bytes[index] {
                0xC2..=0xDF => 2,
                0xE0..=0xEF => 3,
                0xF0..=0xF4 => 4,
                _ => 1,
            };
            if width > 1 && bytes.len() - index < width {
                return String::from_utf8_lossy(&bytes[..index]).into_owned();
            }
        }
    }
    String::from_utf8_lossy(bytes).into_owned()
}

pub fn read_kernel_lines<R: BufRead>(
    mut reader: R,
    mut on_line: impl FnMut(&str),
) -> std::io::Result<()> {
    let mut line = Vec::with_capacity(1024);
    let mut truncated = false;
    'lines: loop {
        loop {
            let (chunk_len, has_newline) = {
                let available = reader.fill_buf()?;
                if available.is_empty() {
                    if !line.is_empty() {
                        on_line(&decode_kernel_line(&line, truncated));
                    }
                    return Ok(());
                }
                let newline = available.iter().position(|byte| *byte == b'\n');
                let chunk_len = newline.map_or(available.len(), |index| index + 1);
                let remaining = MAX_KERNEL_LINE_BYTES.saturating_sub(line.len());
                let copy_len = remaining.min(chunk_len);
                line.extend_from_slice(&available[..copy_len]);
                truncated |= copy_len < chunk_len;
                (chunk_len, newline.is_some())
            };
            reader.consume(chunk_len);
            if has_newline {
                if line.last() == Some(&b'\n') {
                    line.pop();
                    if line.last() == Some(&b'\r') {
                        line.pop();
                    }
                }
                on_line(&decode_kernel_line(&line, truncated));
                line.clear();
                truncated = false;
                continue 'lines;
            }
        }
    }
}

pub fn classify_kernel_error_line(clean_line: &str) -> KernelErrorKind {
    let lower = clean_line.to_ascii_lowercase();
    if lower.contains("panic:")
        || lower.contains("fatal error:")
        || lower.contains("runtime error:")
    {
        return KernelErrorKind::ProcessCrash;
    }
    if lower.contains("libcronet")
        || lower.contains("module could not be found")
        || lower.contains("procedure could not be found")
        || lower.contains("error while loading shared libraries")
        || (lower.contains(".dll")
            && !lower.contains("wintun")
            && (lower.contains("load") || lower.contains("missing")))
    {
        return KernelErrorKind::MissingDependency;
    }
    if lower.contains("access is denied")
        || lower.contains("permission denied")
        || lower.contains("requires elevation")
        || lower.contains("operation not permitted")
        || lower.contains("administrator")
        || lower.contains("privilege")
        || lower.contains("cap_net_admin")
    {
        return KernelErrorKind::PermissionDenied;
    }
    if lower.contains("address already in use")
        || lower.contains("only one usage of each socket address")
        || lower.contains("bind:")
        || lower.contains("listen tcp")
        || lower.contains("listen udp")
    {
        return KernelErrorKind::PortInUse;
    }
    if lower.contains("wintun")
        || lower.contains("/dev/net/tun")
        || lower.contains("open interface")
        || lower.contains("create tun")
        || lower.contains("tun interface")
        || lower.contains("setupapi")
        || lower.contains("winipcfg")
    {
        return KernelErrorKind::TunDriverOrAdapter;
    }
    if lower.contains("auto_route")
        || lower.contains("auto-route")
        || lower.contains("ipforward")
        || lower.contains("route table")
        || lower.contains("add route")
        || lower.contains("default interface")
        || lower.contains("set interface dns")
        || lower.contains("nrpt")
        || lower.contains("configure dns")
        || lower.contains("netlink")
    {
        return KernelErrorKind::RouteOrDnsConfig;
    }
    if lower.contains("rule-set") || lower.contains("rule_set") || lower.contains(".srs") {
        return KernelErrorKind::RuleSetLoad;
    }
    if lower.contains("decode config")
        || lower.contains("parse config")
        || lower.contains("unknown field")
        || lower.contains("invalid config")
        || lower.contains("initialize inbound")
        || lower.contains("initialize outbound")
    {
        return KernelErrorKind::ConfigInvalid;
    }
    if lower.contains("dns:")
        || lower.contains("dns/")
        || lower.contains("lookup ")
        || lower.contains("no such host")
        || lower.contains("server misbehaving")
        || lower.contains("nxdomain")
    {
        return KernelErrorKind::DnsResolve;
    }
    if lower.contains("tls")
        || lower.contains("x509")
        || lower.contains("certificate")
        || lower.contains("handshake")
        || lower.contains("dial ")
        || lower.contains("connection refused")
        || lower.contains("connection reset")
        || lower.contains("i/o timeout")
        || lower.contains("quic")
        || lower.contains("outbound/")
    {
        return KernelErrorKind::UpstreamOrTls;
    }
    KernelErrorKind::Unknown
}

pub fn classify_exit_code(code: u32) -> Option<KernelErrorKind> {
    match code {
        0 => None,
        0xC000_0135 | 0xC000_0139 | 0xC000_007B => Some(KernelErrorKind::MissingDependency),
        0xC000_0005 | 0xC000_00FD | 0xC000_0409 | 0xC000_001D | 2 => {
            Some(KernelErrorKind::ProcessCrash)
        }
        5 => Some(KernelErrorKind::PermissionDenied),
        _ => None,
    }
}

impl KernelLogs {
    pub fn with_sensitive_terms(mut terms: Vec<String>) -> Self {
        terms.retain(|term| !term.is_empty());
        terms.sort_by_key(|term| std::cmp::Reverse(term.len()));
        terms.dedup();
        Self {
            sensitive_terms: terms,
            ..Default::default()
        }
    }

    pub fn slow_startup_task(&self) -> Option<SlowStartupTask> {
        self.slow_task
    }

    pub fn startup_error_kinds(&self, exit_code: Option<u32>) -> Vec<KernelErrorKind> {
        let mut kinds: Vec<KernelErrorKind> = self.startup_error_kinds.iter().copied().collect();
        if let Some(code) = exit_code {
            if let Some(k) = classify_exit_code(code) {
                if !kinds.contains(&k) {
                    kinds.push(k);
                }
            }
        }
        if kinds.len() > 1 {
            kinds.retain(|k| *k != KernelErrorKind::Unknown);
        }
        kinds
    }

    pub fn drain_levels(&mut self) -> Vec<String> {
        self.levels.drain(..).map(str::to_owned).collect()
    }

    pub fn drain_lines(&mut self) -> Vec<String> {
        self.lines.drain(..).collect()
    }

    pub fn drain_dropped_log_lines(&mut self) -> u64 {
        std::mem::take(&mut self.dropped_log_lines)
    }

    pub fn drain_error_kinds(&mut self) -> Vec<KernelErrorKind> {
        self.error_kinds.drain(..).collect()
    }

    pub fn record(&mut self, line: &str) {
        let clean = strip_ansi(line);
        let trimmed = clean.trim();
        if trimmed.is_empty() {
            return;
        }
        let lower = trimmed.to_ascii_lowercase();
        let is_panic = lower.starts_with("panic:")
            || lower.contains("fatal error:")
            || lower.contains("runtime error:");
        let level = if is_panic || trimmed.contains("ERROR") || trimmed.contains("FATAL") {
            let kind = classify_kernel_error_line(trimmed);
            if self.error_kinds.len() >= 200 {
                self.error_kinds.pop_front();
            }
            self.error_kinds.push_back(kind);
            if self.startup_error_kinds.len() < 8 {
                self.startup_error_kinds.insert(kind);
            }
            "ERROR"
        } else if trimmed.contains("WARN") {
            if let Some(task) = trimmed.strip_suffix(" take too much time to finish!") {
                use SlowStartupTask::*;
                if task.ends_with("open interface") {
                    self.slow_task = Some(TunOpen);
                } else if task.ends_with("starting tun stack") {
                    self.slow_task = Some(TunStack);
                } else if task.ends_with("starting tun interface") {
                    self.slow_task = Some(TunInterface);
                } else if task.ends_with("start clash server") {
                    self.slow_task = Some(ClashServer);
                } else if self.slow_task.is_none() && task.ends_with("start inbound") {
                    self.slow_task = Some(Inbound);
                }
            }
            "WARN"
        } else {
            "INFO"
        };
        if self.levels.len() >= 200 {
            self.levels.pop_front();
        }
        self.levels.push_back(level);

        if self.lines.len() >= MAX_RETAINED_LOG_LINES {
            self.lines.pop_front();
            self.dropped_log_lines = self.dropped_log_lines.saturating_add(1);
        }
        let mut redacted = chengliu_domain::redact_kernel_text(trimmed);
        for term in &self.sensitive_terms {
            redacted = redacted.replace(term, "<redacted-tag>");
        }
        let mut line_text: String = redacted.chars().take(MAX_RETAINED_LINE_CHARS).collect();
        if line_text.chars().count() < redacted.chars().count() {
            line_text.push('…');
        }
        self.lines.push_back(line_text);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::BufReader;

    #[test]
    fn classifies_startup_warnings_and_redacts_log_lines() {
        use SlowStartupTask::*;
        for (task, expected) in [
            ("open interface", TunOpen),
            ("starting tun stack", TunStack),
            ("starting tun interface", TunInterface),
            ("finish-start clash server", ClashServer),
            ("post-start inbound", Inbound),
        ] {
            let mut logs = KernelLogs::default();
            logs.record(&format!(
                "\x1b[33mWARN\x1b[0m[0010] inbound/tun[private-tag]: {task} take too much time to finish!"
            ));
            logs.record("WARN[0010] post-start inbound take too much time to finish!");
            logs.record("WARN[0010] unknown warning containing private-data");
            assert_eq!(logs.slow_startup_task(), Some(expected));
            assert_eq!(logs.drain_levels(), ["WARN"; 3]);
        }
    }

    #[test]
    fn arbitrary_warnings_do_not_invent_a_slow_task() {
        let mut logs = KernelLogs::default();
        for _ in 0..201 {
            logs.record("WARN[0010] other warning");
        }
        logs.record("INFO[0010] open interface take too much time to finish!");
        assert_eq!(logs.slow_startup_task(), None);
        assert_eq!(logs.drain_levels().len(), 200);
    }

    #[test]
    fn classifies_kernel_errors_and_panics_without_retaining_secrets() {
        let mut logs = KernelLogs::default();
        logs.record("\x1b[31mFATAL\x1b[0m[0000] start service: open interface private.example: Access is denied.");
        logs.record("ERROR[0001] inbound/tun[my-tun]: failed to load wintun.dll");
        logs.record("ERROR[0002] outbound/vless[secret-node]: tls handshake failed: x509: unknown authority");
        logs.record("ERROR[0003] listen tcp 127.0.0.1:3067: bind: Only one usage of each socket address");
        logs.record("panic: runtime error: invalid memory address or nil pointer dereference");

        let kinds = logs.drain_error_kinds();
        assert_eq!(
            kinds,
            vec![
                KernelErrorKind::PermissionDenied,
                KernelErrorKind::TunDriverOrAdapter,
                KernelErrorKind::UpstreamOrTls,
                KernelErrorKind::PortInUse,
                KernelErrorKind::ProcessCrash,
            ]
        );
        assert_eq!(logs.drain_levels(), ["ERROR"; 5]);
        assert_eq!(
            classify_exit_code(0xC000_0135),
            Some(KernelErrorKind::MissingDependency)
        );
        assert_eq!(
            classify_exit_code(0xC000_0005),
            Some(KernelErrorKind::ProcessCrash)
        );
    }

    #[test]
    fn invalid_utf8_does_not_stop_following_kernel_lines() {
        let bytes = b"ERROR before\nERROR \xB2\xE2\xCA\xD4\nERROR after\n";
        let mut logs = KernelLogs::default();
        read_kernel_lines(BufReader::new(&bytes[..]), |line| logs.record(line)).unwrap();
        assert_eq!(logs.drain_levels(), ["ERROR"; 3]);
    }

    #[test]
    fn oversized_line_is_bounded_and_following_line_survives() {
        let mut bytes = b"INFO ".to_vec();
        bytes.extend(vec![b'a'; MAX_KERNEL_LINE_BYTES + 1024]);
        bytes.extend(b"\nERROR after\n");
        let mut lines = Vec::new();
        read_kernel_lines(BufReader::new(&bytes[..]), |line| lines.push(line.len())).unwrap();
        assert_eq!(lines.len(), 2);
        assert!(lines[0] <= MAX_KERNEL_LINE_BYTES);
        assert_eq!(lines[1], "ERROR after".len());
    }

    #[test]
    fn oversized_utf8_line_does_not_split_a_chinese_character() {
        let mut bytes = b"INFO ".to_vec();
        bytes.extend("测".repeat(MAX_KERNEL_LINE_BYTES).as_bytes());
        bytes.extend(b"\nERROR after\n");
        let mut lines = Vec::new();
        read_kernel_lines(BufReader::new(&bytes[..]), |line| {
            lines.push(line.to_owned())
        })
        .unwrap();
        assert_eq!(lines.len(), 2);
        assert!(!lines[0].contains('\u{fffd}'));
        assert!(lines[0].ends_with('测'));
        assert_eq!(lines[1], "ERROR after");
    }

    #[test]
    fn kernel_log_overflow_has_an_explicit_dropped_count() {
        let mut logs = KernelLogs::default();
        for _ in 0..=MAX_RETAINED_LOG_LINES {
            logs.record("INFO output");
        }
        assert_eq!(logs.drain_dropped_log_lines(), 1);
        assert_eq!(logs.drain_dropped_log_lines(), 0);
    }

    #[test]
    fn kernel_lines_redact_configured_names_outside_brackets() {
        let mut logs = KernelLogs::with_sensitive_terms(vec!["香港 01".to_owned()]);
        logs.record("INFO outbound 香港 01 connected");
        let lines = logs.drain_lines();
        assert!(!lines[0].contains("香港 01"));
    }

    #[test]
    fn kernel_lines_redact_tags_but_keep_timing() {
        let mut logs = KernelLogs::default();
        logs.record("INFO[0010] outbound/vless[香港 01]: connected");
        let lines = logs.drain_lines();
        assert_eq!(
            lines[0],
            "INFO[0010] outbound/vless[<redacted-tag>]: connected"
        );
    }
}
