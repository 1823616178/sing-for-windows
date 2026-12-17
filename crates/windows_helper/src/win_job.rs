use crate::win_sec::{ignore_ctrl_break_in_helper, to_wide_null};
use chengliu_contract::{AppError, ErrorCode, ErrorStage, KernelErrorKind, SlowStartupTask};
use std::collections::{BTreeSet, VecDeque};
use std::ffi::OsStr;
use std::fs::File;
use std::io::{BufRead, BufReader};
use std::os::windows::io::FromRawHandle;
use std::path::Path;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};
use windows::core::{PCWSTR, PWSTR};
use windows::Win32::Foundation::{
    CloseHandle, SetHandleInformation, HANDLE, HANDLE_FLAG_INHERIT, STILL_ACTIVE, WAIT_OBJECT_0,
};
use windows::Win32::Security::SECURITY_ATTRIBUTES;
use windows::Win32::System::Console::{
    AllocConsole, GenerateConsoleCtrlEvent, GetConsoleWindow, CTRL_BREAK_EVENT,
};
use windows::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation,
    SetInformationJobObject, TerminateJobObject, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
    JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
};
use windows::Win32::System::Pipes::CreatePipe;
use windows::Win32::System::Threading::{
    CreateProcessW, GetExitCodeProcess, ResumeThread, WaitForSingleObject,
    CREATE_NEW_PROCESS_GROUP, CREATE_SUSPENDED, CREATE_UNICODE_ENVIRONMENT, PROCESS_INFORMATION,
    STARTF_USESHOWWINDOW, STARTF_USESTDHANDLES, STARTUPINFOW,
};
use windows::Win32::UI::WindowsAndMessaging::SW_HIDE;

/// Ensure the current process has a console attached (in Session 0 Windows services,
/// AllocConsole creates a headless invisible console) and ignores CTRL_BREAK_EVENT so
/// child process groups can be gracefully stopped with CTRL_BREAK_EVENT.
pub fn ensure_hidden_console_for_ctrl_break() {
    unsafe {
        if GetConsoleWindow().0.is_null() {
            let _ = AllocConsole();
        }
    }
    ignore_ctrl_break_in_helper();
}

/// Managed `sing-box.exe` child process attached to a Win32 Job Object (`KILL_ON_JOB_CLOSE`).
pub struct ManagedKernelProcess {
    job: HANDLE,
    process: HANDLE,
    pid: u32,
    logs: Arc<Mutex<KernelLogs>>,
    reader_eof: Arc<(Mutex<bool>, Condvar)>,
}

/// Upper bound of retained kernel log lines kept in memory for the UI.
const MAX_RETAINED_LOG_LINES: usize = 200;
/// Per-line cap so a single pathological line cannot blow up the IPC frame budget.
const MAX_RETAINED_LINE_CHARS: usize = 2_000;

#[derive(Default)]
struct KernelLogs {
    levels: VecDeque<&'static str>,
    /// ANSI-stripped, redacted kernel output lines retained for display.
    lines: VecDeque<String>,
    dropped_log_lines: u64,
    sensitive_terms: Vec<String>,
    error_kinds: VecDeque<KernelErrorKind>,
    startup_error_kinds: BTreeSet<KernelErrorKind>,
    slow_task: Option<SlowStartupTask>,
}

fn strip_ansi(line: &str) -> String {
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

const MAX_KERNEL_LINE_BYTES: usize = 64 * 1024;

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

fn read_kernel_lines<R: BufRead>(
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
    {
        return KernelErrorKind::RouteOrDnsConfig;
    }
    if lower.contains("rule-set")
        || lower.contains("rule_set")
        || lower.contains(".srs")
    {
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
    fn with_sensitive_terms(mut terms: Vec<String>) -> Self {
        terms.retain(|term| !term.is_empty());
        terms.sort_by_key(|term| std::cmp::Reverse(term.len()));
        terms.dedup();
        Self {
            sensitive_terms: terms,
            ..Default::default()
        }
    }

    fn drain_dropped_log_lines(&mut self) -> u64 {
        std::mem::take(&mut self.dropped_log_lines)
    }

    fn record(&mut self, line: &str) {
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
            // sing-box 1.14.9 common/taskmonitor emits nested warnings.
            // Keep only known task categories, preferring the specific one.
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

        // Retain the full (redacted) line so the UI can show complete kernel output
        // instead of only aggregated level markers.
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

// Win32 HANDLEs for Job and Process are kernel handles safe to transfer across threads.
unsafe impl Send for ManagedKernelProcess {}
unsafe impl Sync for ManagedKernelProcess {}

impl ManagedKernelProcess {
    /// Launch `exe_path run -c config_path` suspended, attach to a `KILL_ON_JOB_CLOSE` Job Object,
    /// then resume execution. Window is hidden and stdout/stderr are scrubbed into a bounded ring.
    pub fn spawn(
        exe_path: &Path,
        config_path: &Path,
        working_dir: &Path,
        session_temp_dir: &Path,
        sensitive_terms: &[String],
    ) -> Result<Self, AppError> {
        unsafe {
            // 1. Create Job Object with KILL_ON_JOB_CLOSE (no breakaway).
            let job = CreateJobObjectW(None, PCWSTR::null()).map_err(|_| {
                AppError::new(
                    ErrorCode::Internal,
                    ErrorStage::Launch,
                    "无法创建进程隔离 Job Object",
                )
            })?;

            let mut info = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
            info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            if SetInformationJobObject(
                job,
                JobObjectExtendedLimitInformation,
                (&info as *const JOBOBJECT_EXTENDED_LIMIT_INFORMATION).cast(),
                std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
            )
            .is_err()
            {
                let _ = CloseHandle(job);
                return Err(AppError::new(
                    ErrorCode::Internal,
                    ErrorStage::Launch,
                    "无法配置 Job Object 关闭清理策略",
                ));
            }

            // 2. Create stdout/stderr pipe for scrubbed kernel logs.
            let sa = SECURITY_ATTRIBUTES {
                nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
                lpSecurityDescriptor: std::ptr::null_mut(),
                bInheritHandle: true.into(),
            };
            let mut read_pipe = HANDLE::default();
            let mut write_pipe = HANDLE::default();
            if CreatePipe(&mut read_pipe, &mut write_pipe, Some(&sa), 64 * 1024).is_err() {
                let _ = CloseHandle(job);
                return Err(AppError::new(
                    ErrorCode::Internal,
                    ErrorStage::Launch,
                    "无法创建内核输出通道",
                ));
            }
            let _ = SetHandleInformation(read_pipe, HANDLE_FLAG_INHERIT.0, Default::default());

            // 3. Build minimal clean UTF-16 environment block.
            let env_block = build_clean_env_block(session_temp_dir);
            let app_wide = to_wide_null(exe_path.as_os_str());
            let cmdline = format!(
                "\"{}\" run -c \"{}\"",
                exe_path.display(),
                config_path.display()
            );
            let mut cmd_wide = to_wide_null(OsStr::new(&cmdline));
            let cwd_wide = to_wide_null(working_dir.as_os_str());

            let si = STARTUPINFOW {
                cb: std::mem::size_of::<STARTUPINFOW>() as u32,
                dwFlags: STARTF_USESTDHANDLES | STARTF_USESHOWWINDOW,
                wShowWindow: SW_HIDE.0 as u16,
                hStdOutput: write_pipe,
                hStdError: write_pipe,
                hStdInput: HANDLE::default(),
                ..Default::default()
            };

            let mut pi = PROCESS_INFORMATION::default();
            // Do NOT pass CREATE_NO_WINDOW here: the helper itself runs on a hidden console,
            // so inheriting it with CREATE_NEW_PROCESS_GROUP + SW_HIDE keeps sing-box completely
            // invisible while allowing GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, child_pid)
            // to trigger a clean graceful shutdown of sing-box (closing cache.db & Wintun)!
            let creation_flags =
                CREATE_SUSPENDED | CREATE_NEW_PROCESS_GROUP | CREATE_UNICODE_ENVIRONMENT;

            let create_res = CreateProcessW(
                PCWSTR(app_wide.as_ptr()),
                Some(PWSTR(cmd_wide.as_mut_ptr())),
                None,
                None,
                true,
                creation_flags,
                Some(env_block.as_ptr().cast()),
                PCWSTR(cwd_wide.as_ptr()),
                &si,
                &mut pi,
            );

            // Parent no longer needs write end of pipe.
            let _ = CloseHandle(write_pipe);

            if create_res.is_err() {
                let _ = CloseHandle(read_pipe);
                let _ = CloseHandle(job);
                return Err(AppError::new(
                    ErrorCode::Internal,
                    ErrorStage::Launch,
                    "无法启动 sing-box 内核进程",
                ));
            }

            // 4. Assign suspended process to Job Object BEFORE resuming its thread.
            if AssignProcessToJobObject(job, pi.hProcess).is_err() {
                let _ = TerminateJobObject(job, 1);
                let _ = CloseHandle(pi.hThread);
                let _ = CloseHandle(pi.hProcess);
                let _ = CloseHandle(read_pipe);
                let _ = CloseHandle(job);
                return Err(AppError::new(
                    ErrorCode::Internal,
                    ErrorStage::Launch,
                    "无法将内核进程绑定至 Job Object，已取消启动",
                ));
            }

            let resume = ResumeThread(pi.hThread);
            let _ = CloseHandle(pi.hThread);
            if resume == u32::MAX {
                let _ = TerminateJobObject(job, 1);
                let _ = CloseHandle(pi.hProcess);
                let _ = CloseHandle(read_pipe);
                let _ = CloseHandle(job);
                return Err(AppError::new(
                    ErrorCode::Internal,
                    ErrorStage::Launch,
                    "无法恢复内核主线程执行",
                ));
            }

            let logs = Arc::new(Mutex::new(KernelLogs::with_sensitive_terms(
                sensitive_terms.to_vec(),
            )));
            let logs_bg = Arc::clone(&logs);
            let reader_eof = Arc::new((Mutex::new(false), Condvar::new()));
            let reader_eof_bg = Arc::clone(&reader_eof);
            let raw_read = read_pipe.0 as usize;
            std::thread::spawn(move || {
                let file = File::from_raw_handle(raw_read as *mut std::ffi::c_void);
                let _ = read_kernel_lines(BufReader::new(file), |line| {
                    if let Ok(mut guard) = logs_bg.lock() {
                        guard.record(line);
                    }
                });
                let (lock, cvar) = &*reader_eof_bg;
                if let Ok(mut done) = lock.lock() {
                    *done = true;
                    cvar.notify_all();
                }
            });

            Ok(Self {
                job,
                process: pi.hProcess,
                pid: pi.dwProcessId,
                logs,
                reader_eof,
            })
        }
    }

    pub fn pid(&self) -> u32 {
        self.pid
    }

    pub fn is_alive(&self) -> bool {
        self.exit_code().is_none()
    }

    pub fn exit_code(&self) -> Option<u32> {
        unsafe {
            let mut code = 0u32;
            if GetExitCodeProcess(self.process, &mut code).is_ok() {
                (code != STILL_ACTIVE.0 as u32).then_some(code)
            } else {
                Some(1)
            }
        }
    }

    /// Wait briefly for the stdout/stderr reader thread to consume trailing FATAL lines
    /// after the child process exits, preventing a race where the fatal reason is lost.
    pub fn wait_logs_drained(&self, max_wait: Duration) {
        let (lock, cvar) = &*self.reader_eof;
        let Ok(mut done) = lock.lock() else {
            return;
        };
        let deadline = Instant::now() + max_wait;
        while !*done {
            let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                break;
            };
            let Ok((guard, res)) = cvar.wait_timeout(done, remaining) else {
                break;
            };
            done = guard;
            if res.timed_out() {
                break;
            }
        }
    }

    pub(crate) fn slow_startup_task(&self) -> Option<SlowStartupTask> {
        self.logs.lock().ok()?.slow_task
    }

    pub(crate) fn startup_error_kinds(&self) -> Vec<KernelErrorKind> {
        let mut kinds: Vec<KernelErrorKind> = self
            .logs
            .lock()
            .ok()
            .map(|g| g.startup_error_kinds.iter().copied().collect())
            .unwrap_or_default();
        if let Some(code) = self.exit_code() {
            if let Some(k) = classify_exit_code(code) {
                if !kinds.contains(&k) {
                    kinds.push(k);
                }
            }
        }
        // Drop generic Unknown when more specific error categories were identified.
        if kinds.len() > 1 {
            kinds.retain(|k| *k != KernelErrorKind::Unknown);
        }
        kinds
    }

    pub fn drain_logs(&self) -> Vec<String> {
        if let Ok(mut guard) = self.logs.lock() {
            guard.levels.drain(..).map(str::to_owned).collect()
        } else {
            Vec::new()
        }
    }

    pub fn drain_dropped_log_lines(&self) -> u64 {
        self.logs
            .lock()
            .map(|mut guard| guard.drain_dropped_log_lines())
            .unwrap_or(0)
    }

    /// Drain the retained (ANSI-stripped, redacted) full kernel output lines.
    pub fn drain_log_lines(&self) -> Vec<String> {
        if let Ok(mut guard) = self.logs.lock() {
            guard.lines.drain(..).collect()
        } else {
            Vec::new()
        }
    }

    pub fn drain_error_kinds(&self) -> Vec<KernelErrorKind> {
        if let Ok(mut guard) = self.logs.lock() {
            guard.error_kinds.drain(..).collect()
        } else {
            Vec::new()
        }
    }

    /// Request graceful exit via CTRL_BREAK_EVENT and wait up to `timeout`;
    /// falls back to `TerminateJobObject` on timeout to guarantee zero orphan processes.
    /// Returns `true` if the child exited gracefully before forced Job termination.
    pub fn stop(&self, timeout: Duration) -> bool {
        if !self.is_alive() {
            return true;
        }
        unsafe {
            let _ = GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, self.pid);
            let deadline = Instant::now() + timeout;
            while Instant::now() < deadline {
                let wait = WaitForSingleObject(self.process, 100);
                if wait == WAIT_OBJECT_0 {
                    return true;
                }
            }
            let _ = TerminateJobObject(self.job, 1);
            let _ = WaitForSingleObject(self.process, 2_000);
            false
        }
    }
}

impl Drop for ManagedKernelProcess {
    fn drop(&mut self) {
        let _ = self.stop(Duration::from_secs(2));
        unsafe {
            let _ = CloseHandle(self.process);
            let _ = CloseHandle(self.job);
        }
    }
}

fn build_clean_env_block(session_temp_dir: &Path) -> Vec<u16> {
    let mut entries: Vec<String> = Vec::new();
    for key in ["SYSTEMROOT", "WINDIR", "COMSPEC"] {
        if let Ok(val) = std::env::var(key) {
            entries.push(format!("{key}={val}"));
        }
    }
    let tmp = session_temp_dir.to_string_lossy();
    entries.push(format!("TEMP={tmp}"));
    entries.push(format!("TMP={tmp}"));

    let mut out: Vec<u16> = Vec::new();
    for entry in entries {
        out.extend(entry.encode_utf16());
        out.push(0);
    }
    out.push(0);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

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
            assert_eq!(logs.slow_task, Some(expected));
            assert_eq!(logs.levels, ["WARN"; 3]);
        }
    }

    #[test]
    fn arbitrary_warnings_do_not_invent_a_slow_task() {
        let mut logs = KernelLogs::default();
        for _ in 0..201 {
            logs.record("WARN[0010] other warning");
        }
        logs.record("INFO[0010] open interface take too much time to finish!");
        assert_eq!(logs.slow_task, None);
        assert_eq!(logs.levels.len(), 200);
    }

    #[test]
    fn classifies_kernel_errors_and_panics_without_retaining_secrets() {
        let mut logs = KernelLogs::default();
        logs.record("\x1b[31mFATAL\x1b[0m[0000] start service: open interface private.example: Access is denied.");
        logs.record("ERROR[0001] inbound/tun[my-tun]: failed to load wintun.dll");
        logs.record("ERROR[0002] outbound/vless[secret-node]: tls handshake failed: x509: unknown authority");
        logs.record("ERROR[0003] listen tcp 127.0.0.1:3067: bind: Only one usage of each socket address");
        logs.record("panic: runtime error: invalid memory address or nil pointer dereference");

        let kinds: Vec<_> = logs.error_kinds.iter().copied().collect();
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
        assert_eq!(logs.levels, ["ERROR"; 5]);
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
        assert_eq!(logs.levels, ["ERROR"; 3]);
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
        assert!(!logs.lines[0].contains("香港 01"));
    }

    #[test]
    fn kernel_lines_redact_tags_but_keep_timing() {
        let mut logs = KernelLogs::default();
        logs.record("INFO[0010] outbound/vless[香港 01]: connected");
        assert_eq!(
            logs.lines[0],
            "INFO[0010] outbound/vless[<redacted-tag>]: connected"
        );
    }
}
