#[cfg(target_os = "linux")]
use chengliu_clash_api::kernel_log::{read_kernel_lines, KernelLogs};
#[cfg(target_os = "linux")]
use chengliu_contract::{AppError, ErrorCode, ErrorStage, KernelErrorKind, SlowStartupTask};
#[cfg(target_os = "linux")]
use std::io::BufReader;
#[cfg(target_os = "linux")]
use std::os::unix::process::{CommandExt, ExitStatusExt};
#[cfg(target_os = "linux")]
use std::path::Path;
#[cfg(target_os = "linux")]
use std::process::{Child, Command, Stdio};
#[cfg(target_os = "linux")]
use std::sync::{Arc, Condvar, Mutex};
#[cfg(target_os = "linux")]
use std::time::{Duration, Instant};

#[cfg(target_os = "linux")]
pub struct ManagedLinuxKernel {
    child: Mutex<Child>,
    pid: u32,
    cached_exit_code: Mutex<Option<u32>>,
    logs: Arc<Mutex<KernelLogs>>,
    readers_done: Arc<(Mutex<u8>, Condvar)>,
}

#[cfg(target_os = "linux")]
impl ManagedLinuxKernel {
    pub fn spawn(
        exe_path: &Path,
        config_path: &Path,
        working_dir: &Path,
        session_temp_dir: &Path,
        sensitive_terms: &[String],
    ) -> Result<Self, AppError> {
        let mut cmd = Command::new(exe_path);
        cmd.arg("run")
            .arg("-c")
            .arg(config_path)
            .current_dir(working_dir)
            .env_clear()
            .env(
                "PATH",
                "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
            )
            .env("HOME", session_temp_dir)
            .env("TMPDIR", session_temp_dir)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        let parent_pid = unsafe { libc::getpid() };
        unsafe {
            cmd.pre_exec(move || {
                // Start a dedicated session/process group so stop() signals only this
                // kernel tree, and arm PR_SET_PDEATHSIG so an abrupt TUI crash never
                // leaves an orphaned sing-box behind.
                let _ = libc::setsid();
                let _ = libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM);
                if libc::getppid() != parent_pid {
                    libc::_exit(1);
                }
                Ok(())
            });
        }

        let mut child = cmd.spawn().map_err(|_| {
            AppError::new(
                ErrorCode::Internal,
                ErrorStage::Launch,
                "无法启动 sing-box 内核进程",
            )
        })?;
        let pid = child.id();

        let logs = Arc::new(Mutex::new(KernelLogs::with_sensitive_terms(
            sensitive_terms.to_vec(),
        )));
        let readers_done = Arc::new((Mutex::new(0u8), Condvar::new()));

        if let Some(stdout) = child.stdout.take() {
            let logs_bg = Arc::clone(&logs);
            let done_bg = Arc::clone(&readers_done);
            std::thread::spawn(move || {
                let _ = read_kernel_lines(BufReader::new(stdout), |line| {
                    if let Ok(mut guard) = logs_bg.lock() {
                        guard.record(line);
                    }
                });
                let (lock, cvar) = &*done_bg;
                if let Ok(mut count) = lock.lock() {
                    *count = count.saturating_add(1);
                    cvar.notify_all();
                }
            });
        } else {
            *readers_done.0.lock().unwrap() += 1;
        }

        if let Some(stderr) = child.stderr.take() {
            let logs_bg = Arc::clone(&logs);
            let done_bg = Arc::clone(&readers_done);
            std::thread::spawn(move || {
                let _ = read_kernel_lines(BufReader::new(stderr), |line| {
                    if let Ok(mut guard) = logs_bg.lock() {
                        guard.record(line);
                    }
                });
                let (lock, cvar) = &*done_bg;
                if let Ok(mut count) = lock.lock() {
                    *count = count.saturating_add(1);
                    cvar.notify_all();
                }
            });
        } else {
            *readers_done.0.lock().unwrap() += 1;
        }

        Ok(Self {
            child: Mutex::new(child),
            pid,
            cached_exit_code: Mutex::new(None),
            logs,
            readers_done,
        })
    }

    pub fn pid(&self) -> u32 {
        self.pid
    }

    pub fn exit_code(&self) -> Option<u32> {
        if let Some(code) = *self.cached_exit_code.lock().unwrap() {
            return Some(code);
        }
        let mut child = self.child.lock().unwrap();
        match child.try_wait() {
            Ok(Some(status)) => {
                let code = status
                    .code()
                    .map(|c| c as u32)
                    .or_else(|| status.signal().map(|s| 128u32.saturating_add(s as u32)))
                    .unwrap_or(1);
                *self.cached_exit_code.lock().unwrap() = Some(code);
                Some(code)
            }
            Ok(None) => None,
            Err(_) => Some(1),
        }
    }

    pub fn is_alive(&self) -> bool {
        self.exit_code().is_none()
    }

    pub fn wait_logs_drained(&self, max_wait: Duration) {
        let (lock, cvar) = &*self.readers_done;
        let Ok(mut count) = lock.lock() else {
            return;
        };
        let deadline = Instant::now() + max_wait;
        while *count < 2 {
            let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                break;
            };
            let Ok((guard, res)) = cvar.wait_timeout(count, remaining) else {
                break;
            };
            count = guard;
            if res.timed_out() {
                break;
            }
        }
    }

    pub fn slow_startup_task(&self) -> Option<SlowStartupTask> {
        self.logs.lock().ok()?.slow_startup_task()
    }

    pub fn startup_error_kinds(&self) -> Vec<KernelErrorKind> {
        self.logs
            .lock()
            .ok()
            .map(|g| g.startup_error_kinds(self.exit_code()))
            .unwrap_or_default()
    }

    pub fn drain_logs(&self) -> Vec<String> {
        self.logs
            .lock()
            .map(|mut g| g.drain_levels())
            .unwrap_or_default()
    }

    pub fn drain_log_lines(&self) -> Vec<String> {
        self.logs
            .lock()
            .map(|mut g| g.drain_lines())
            .unwrap_or_default()
    }

    pub fn drain_dropped_log_lines(&self) -> u64 {
        self.logs
            .lock()
            .map(|mut g| g.drain_dropped_log_lines())
            .unwrap_or(0)
    }

    pub fn drain_error_kinds(&self) -> Vec<KernelErrorKind> {
        self.logs
            .lock()
            .map(|mut g| g.drain_error_kinds())
            .unwrap_or_default()
    }

    /// Gracefully stop ONLY this managed child/process group via SIGTERM,
    /// escalating to SIGKILL after `timeout`. Never kills unrelated `sing-box` processes.
    pub fn stop(&self, timeout: Duration) -> bool {
        if !self.is_alive() {
            return true;
        }
        let pid = self.pid as libc::pid_t;
        unsafe {
            let _ = libc::kill(-pid, libc::SIGTERM);
            let _ = libc::kill(pid, libc::SIGTERM);
        }
        let deadline = Instant::now() + timeout;
        while Instant::now() < deadline {
            if !self.is_alive() {
                return true;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        unsafe {
            let _ = libc::kill(-pid, libc::SIGKILL);
            let _ = libc::kill(pid, libc::SIGKILL);
        }
        let kill_deadline = Instant::now() + Duration::from_secs(2);
        while Instant::now() < kill_deadline {
            if !self.is_alive() {
                break;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        false
    }
}

#[cfg(target_os = "linux")]
impl Drop for ManagedLinuxKernel {
    fn drop(&mut self) {
        let _ = self.stop(Duration::from_secs(2));
    }
}
