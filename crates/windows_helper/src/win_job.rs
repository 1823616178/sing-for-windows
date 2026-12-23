use crate::win_sec::{ignore_ctrl_break_in_helper, to_wide_null};
pub use chengliu_clash_api::kernel_log::{
    classify_exit_code, classify_kernel_error_line, read_kernel_lines, strip_ansi, KernelLogs,
    MAX_KERNEL_LINE_BYTES, MAX_RETAINED_LINE_CHARS, MAX_RETAINED_LOG_LINES,
};
use chengliu_contract::{AppError, ErrorCode, ErrorStage, KernelErrorKind, SlowStartupTask};
use std::ffi::OsStr;
use std::fs::File;
use std::io::BufReader;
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
        self.logs.lock().ok()?.slow_startup_task()
    }

    pub(crate) fn startup_error_kinds(&self) -> Vec<KernelErrorKind> {
        self.logs
            .lock()
            .ok()
            .map(|g| g.startup_error_kinds(self.exit_code()))
            .unwrap_or_default()
    }

    pub fn drain_logs(&self) -> Vec<String> {
        if let Ok(mut guard) = self.logs.lock() {
            guard.drain_levels()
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

    pub fn drain_log_lines(&self) -> Vec<String> {
        if let Ok(mut guard) = self.logs.lock() {
            guard.drain_lines()
        } else {
            Vec::new()
        }
    }

    pub fn drain_error_kinds(&self) -> Vec<KernelErrorKind> {
        if let Ok(mut guard) = self.logs.lock() {
            guard.drain_error_kinds()
        } else {
            Vec::new()
        }
    }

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
