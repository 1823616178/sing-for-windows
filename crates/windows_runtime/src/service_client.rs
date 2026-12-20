use crate::elevation::{verify_helper, LaunchedHelper};
use crate::pipe_client::HelperPipeClient;
use chengliu_contract::{AppError, TUN_SERVICE_NAME, TUN_SERVICE_PIPE_NAME};
use chengliu_windows_helper::win_sec::{
    normalize_windows_path, reject_reparse_points, to_wide_null,
};
use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};
use windows::core::PCWSTR;
use windows::Win32::Foundation::{
    ERROR_INSUFFICIENT_BUFFER, ERROR_SERVICE_ALREADY_RUNNING,
};
use windows::Win32::System::Services::{
    CloseServiceHandle, OpenSCManagerW, OpenServiceW, QueryServiceConfigW, QueryServiceStatusEx,
    StartServiceW, QUERY_SERVICE_CONFIGW, SC_HANDLE, SC_MANAGER_CONNECT, SC_STATUS_PROCESS_INFO,
    SERVICE_DISABLED, SERVICE_QUERY_CONFIG, SERVICE_QUERY_STATUS, SERVICE_RUNNING, SERVICE_START,
    SERVICE_STATUS_PROCESS, SERVICE_STOPPED, SERVICE_STOP_PENDING,
};

struct ScHandleGuard(SC_HANDLE);

impl Drop for ScHandleGuard {
    fn drop(&mut self) {
        if !self.0.is_invalid() {
            unsafe {
                let _ = CloseServiceHandle(self.0);
            }
        }
    }
}

/// Parse an SCM `lpBinaryPathName` command line into `(exe_path, trailing_args)`.
/// Only accepts the exact `--service` flag with no extra arguments.
pub(crate) fn parse_service_binary_command_line(raw: &str) -> Option<(PathBuf, &str)> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let (exe_str, rest) = if let Some(after_quote) = trimmed.strip_prefix('"') {
        let end = after_quote.find('"')?;
        (&after_quote[..end], after_quote[end + 1..].trim())
    } else {
        match trimmed.find(char::is_whitespace) {
            Some(idx) => (&trimmed[..idx], trimmed[idx..].trim()),
            None => (trimmed, ""),
        }
    };
    if exe_str.is_empty() {
        return None;
    }
    Some((PathBuf::from(exe_str), rest))
}

fn service_matches_helper_exe(svc: SC_HANDLE, expected_helper_exe: &Path) -> bool {
    let mut needed = 0u32;
    let first = unsafe { QueryServiceConfigW(svc, None, 0, &mut needed) };
    if first.is_ok() || needed == 0 {
        return false;
    }
    if first
        .err()
        .is_some_and(|e| e.code() != ERROR_INSUFFICIENT_BUFFER.to_hresult())
    {
        return false;
    }

    let mut buf = vec![0u8; needed as usize + 64];
    let ok = unsafe {
        QueryServiceConfigW(
            svc,
            Some(buf.as_mut_ptr().cast::<QUERY_SERVICE_CONFIGW>()),
            buf.len() as u32,
            &mut needed,
        )
    };
    if ok.is_err() {
        return false;
    }
    let cfg = unsafe { &*(buf.as_ptr() as *const QUERY_SERVICE_CONFIGW) };
    if cfg.dwStartType == SERVICE_DISABLED || cfg.lpBinaryPathName.is_null() {
        return false;
    }
    let Ok(cmdline) = (unsafe { cfg.lpBinaryPathName.to_string() }) else {
        return false;
    };
    let Some((svc_exe, args)) = parse_service_binary_command_line(&cmdline) else {
        return false;
    };
    if args != "--service" {
        return false;
    }
    if reject_reparse_points(&svc_exe).is_err() {
        return false;
    }
    normalize_windows_path(&svc_exe) == normalize_windows_path(expected_helper_exe)
}

fn query_service_process_status(svc: SC_HANDLE) -> Option<SERVICE_STATUS_PROCESS> {
    let mut status = SERVICE_STATUS_PROCESS::default();
    let mut needed = 0u32;
    let buf = unsafe {
        std::slice::from_raw_parts_mut(
            (&mut status as *mut SERVICE_STATUS_PROCESS).cast::<u8>(),
            std::mem::size_of::<SERVICE_STATUS_PROCESS>(),
        )
    };
    let ok = unsafe { QueryServiceStatusEx(svc, SC_STATUS_PROCESS_INFO, Some(buf), &mut needed) };
    ok.ok().map(|()| status)
}

/// Non-destructive probe: returns `true` iff `ChengliuTunService` is installed,
/// enabled, points to the exact digest-verified sibling `chengliu-helper.exe --service`,
/// and the current interactive user can open it for status/start.
pub fn probe_verified_tun_service(helper_exe: &Path) -> bool {
    if verify_helper(helper_exe).is_err() {
        return false;
    }
    let scm = match unsafe { OpenSCManagerW(PCWSTR::null(), PCWSTR::null(), SC_MANAGER_CONNECT) } {
        Ok(h) => ScHandleGuard(h),
        Err(_) => return false,
    };
    let name_w = to_wide_null(OsStr::new(TUN_SERVICE_NAME));
    let svc = match unsafe {
        OpenServiceW(
            scm.0,
            PCWSTR(name_w.as_ptr()),
            SERVICE_QUERY_CONFIG | SERVICE_QUERY_STATUS | SERVICE_START,
        )
    } {
        Ok(h) => ScHandleGuard(h),
        Err(_) => return false,
    };
    service_matches_helper_exe(svc.0, helper_exe)
}

/// Short-lived cache for the non-destructive availability probe.
///
/// The probe hashes the whole helper binary and queries the SCM, which is too
/// expensive to repeat on every snapshot. Every connection still re-verifies the
/// digest and service configuration in `connect_verified_tun_service`, so a stale
/// cache entry can only cause a needless UAC fallback, never an unverified session.
const PROBE_CACHE_TTL: Duration = Duration::from_secs(5);

static PROBE_CACHE: OnceLock<Mutex<Option<(Instant, bool)>>> = OnceLock::new();

/// Cached variant of [`probe_verified_tun_service`] for UI and recovery hints.
pub fn probe_verified_tun_service_cached(helper_exe: &Path) -> bool {
    let cell = PROBE_CACHE.get_or_init(|| Mutex::new(None));
    if let Ok(guard) = cell.lock() {
        if let Some((checked_at, result)) = *guard {
            if checked_at.elapsed() < PROBE_CACHE_TTL {
                return result;
            }
        }
    }
    let result = probe_verified_tun_service(helper_exe);
    if let Ok(mut guard) = cell.lock() {
        *guard = Some((Instant::now(), result));
    }
    result
}
/// Start (if needed) and connect to the verified on-demand `ChengliuTunService`.
/// Returns `Ok(None)` when the service is unavailable, mismatched, disabled, or
/// lacks start permission so the caller can cleanly fall back to on-demand UAC.
pub fn connect_verified_tun_service(
    helper_exe: &Path,
    session_id: &str,
) -> Result<Option<LaunchedHelper>, AppError> {
    // Pin and verify the helper binary digest first; a tampered binary must never fall back.
    let _helper_guard = verify_helper(helper_exe)?;

    let scm = match unsafe { OpenSCManagerW(PCWSTR::null(), PCWSTR::null(), SC_MANAGER_CONNECT) } {
        Ok(h) => ScHandleGuard(h),
        Err(_) => return Ok(None),
    };
    let name_w = to_wide_null(OsStr::new(TUN_SERVICE_NAME));
    let svc = match unsafe {
        OpenServiceW(
            scm.0,
            PCWSTR(name_w.as_ptr()),
            SERVICE_QUERY_CONFIG | SERVICE_QUERY_STATUS | SERVICE_START,
        )
    } {
        Ok(h) => ScHandleGuard(h),
        Err(_) => return Ok(None),
    };
    if !service_matches_helper_exe(svc.0, helper_exe) {
        return Ok(None);
    }

    // If the service is currently stopping (e.g. right after idle auto-exit began), wait briefly.
    let stop_deadline = Instant::now() + Duration::from_secs(4);
    while let Some(st) = query_service_process_status(svc.0) {
        if st.dwCurrentState != SERVICE_STOP_PENDING || Instant::now() >= stop_deadline {
            break;
        }
        std::thread::sleep(Duration::from_millis(80));
    }

    if let Some(st) = query_service_process_status(svc.0) {
        if st.dwCurrentState == SERVICE_STOPPED {
            if let Err(err) = unsafe { StartServiceW(svc.0, None) } {
                if err.code() != ERROR_SERVICE_ALREADY_RUNNING.to_hresult() {
                    return Ok(None);
                }
            }
        }
    } else {
        return Ok(None);
    }

    // Wait for SERVICE_RUNNING with a valid process ID.
    let start_deadline = Instant::now() + Duration::from_secs(8);
    let mut service_pid = 0u32;
    while Instant::now() < start_deadline {
        let Some(st) = query_service_process_status(svc.0) else {
            return Ok(None);
        };
        if st.dwCurrentState == SERVICE_RUNNING && st.dwProcessId != 0 {
            service_pid = st.dwProcessId;
            break;
        }
        if st.dwCurrentState == SERVICE_STOPPED {
            // Service exited right after starting (e.g. configuration failure): fall back to UAC.
            return Ok(None);
        }
        std::thread::sleep(Duration::from_millis(80));
    }
    if service_pid == 0 {
        return Ok(None);
    }

    // Wait longer than a single TUN teardown cycle so rapid reconnects wait for the
    // single-instance service pipe to reopen instead of spuriously falling back to UAC.
    let Ok(client) = HelperPipeClient::connect_service_and_handshake(
        TUN_SERVICE_PIPE_NAME,
        session_id,
        service_pid,
        Duration::from_secs(15),
    ) else {
        return Ok(None);
    };

    Ok(Some(LaunchedHelper {
        pipe_name: TUN_SERVICE_PIPE_NAME.to_string(),
        session_id: session_id.to_string(),
        client,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_quoted_and_unquoted_service_command_lines() {
        let (p, args) = parse_service_binary_command_line(
            r#""C:\Program Files\Chengliu\chengliu-helper.exe" --service"#,
        )
        .unwrap();
        assert_eq!(
            p,
            PathBuf::from(r"C:\Program Files\Chengliu\chengliu-helper.exe")
        );
        assert_eq!(args, "--service");

        let (p2, args2) =
            parse_service_binary_command_line(r"C:\Chengliu\chengliu-helper.exe --service")
                .unwrap();
        assert_eq!(p2, PathBuf::from(r"C:\Chengliu\chengliu-helper.exe"));
        assert_eq!(args2, "--service");

        let (_, extra) = parse_service_binary_command_line(
            r#""C:\Program Files\Chengliu\chengliu-helper.exe" --service --extra"#,
        )
        .unwrap();
        assert_ne!(extra, "--service");
        assert!(parse_service_binary_command_line("").is_none());
    }
}
