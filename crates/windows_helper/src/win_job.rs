use crate::win_sec::to_wide_null;
use chengliu_contract::{AppError, ErrorCode, ErrorStage, SlowStartupTask};
use std::collections::VecDeque;
use std::ffi::OsStr;
use std::fs::File;
use std::io::{BufRead, BufReader};
use std::os::windows::io::FromRawHandle;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use windows::core::{PCWSTR, PWSTR};
use windows::Win32::Foundation::{
    CloseHandle, SetHandleInformation, HANDLE, HANDLE_FLAG_INHERIT, STILL_ACTIVE, WAIT_OBJECT_0,
};
use windows::Win32::Security::SECURITY_ATTRIBUTES;
use windows::Win32::System::Console::{GenerateConsoleCtrlEvent, CTRL_BREAK_EVENT};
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

/// Managed `sing-box.exe` child process attached to a Win32 Job Object (`KILL_ON_JOB_CLOSE`).
pub struct ManagedKernelProcess {
    job: HANDLE,
    process: HANDLE,
    pid: u32,
    logs: Arc<Mutex<KernelLogs>>,
}

#[derive(Default)]
struct KernelLogs {
    levels: VecDeque<&'static str>,
    slow_task: Option<SlowStartupTask>,
}

impl KernelLogs {
    fn record(&mut self, line: &str) {
        if line.trim().is_empty() {
            return;
        }
        let level = if line.contains("ERROR") || line.contains("FATAL") {
            "ERROR"
        } else if line.contains("WARN") {
            // sing-box 1.14.9 common/taskmonitor emits nested warnings.
            // Keep only known task categories, preferring the specific one.
            if let Some(task) = line
                .trim_end()
                .strip_suffix(" take too much time to finish!")
            {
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

            let logs = Arc::new(Mutex::new(KernelLogs::default()));
            let logs_bg = Arc::clone(&logs);
            let raw_read = read_pipe.0 as usize;
            std::thread::spawn(move || {
                let file = File::from_raw_handle(raw_read as *mut std::ffi::c_void);
                let reader = BufReader::new(file);
                for line in reader.lines().map_while(Result::ok) {
                    if let Ok(mut guard) = logs_bg.lock() {
                        guard.record(&line);
                    }
                }
            });

            Ok(Self {
                job,
                process: pi.hProcess,
                pid: pi.dwProcessId,
                logs,
            })
        }
    }

    pub fn pid(&self) -> u32 {
        self.pid
    }

    pub fn is_alive(&self) -> bool {
        unsafe {
            let mut code = 0u32;
            if GetExitCodeProcess(self.process, &mut code).is_ok() {
                code == STILL_ACTIVE.0 as u32
            } else {
                false
            }
        }
    }

    pub(crate) fn slow_startup_task(&self) -> Option<SlowStartupTask> {
        self.logs.lock().ok()?.slow_task
    }

    pub fn drain_logs(&self) -> Vec<String> {
        if let Ok(mut guard) = self.logs.lock() {
            guard.levels.drain(..).map(str::to_owned).collect()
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
    fn classifies_startup_warnings_without_retaining_tags_or_raw_lines() {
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
}
