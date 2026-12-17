//! A second, unelevated helper waits on a private pipe. The kernel job dies
//! with its owner, but HKCU settings survive even TerminateProcess.
use super::*;
use std::io::Read;
use std::os::windows::{fs::OpenOptionsExt, process::CommandExt};
use std::process::{ChildStdin, Command, Stdio};

fn fingerprint(ledger: &RecoveryLedger) -> Result<String, AppError> {
    let bytes = serde_json::to_vec(&(
        &ledger.session_id,
        ledger.kernel_pid,
        ledger.started_at_ms,
        &ledger.system_proxy,
    ))
    .map_err(|_| guard_error())?;
    Ok(format!("{:x}", Sha256::digest(bytes)))
}

fn guard_error() -> AppError {
    AppError::new(
        ErrorCode::Storage,
        ErrorStage::Recovery,
        "无法确认系统代理退出保护，已中止操作",
    )
}

pub(super) fn arm(root: &Path, ledger: &RecoveryLedger) -> Result<ChildStdin, AppError> {
    // On Windows dropping Child releases the process handle without terminating
    // it. Only the write end of this pipe must live as long as the proxy.
    let mut child = Command::new(std::env::current_exe().map_err(|_| guard_error())?)
        .arg("--watch-local-proxy")
        .arg(root)
        .arg(fingerprint(ledger)?)
        .creation_flags(0x08000000)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| guard_error())?;
    child.stdin.take().ok_or_else(guard_error)
}

pub fn watch_local_proxy(root: &Path, expected: &str) -> Result<(), AppError> {
    if !root.is_absolute()
        || expected.len() != 64
        || std::io::stdin().read(&mut [0]).map_err(|_| guard_error())? != 0
    {
        return Err(guard_error());
    }
    recover(root, expected, restore_orphan)
}

// Always leave directory cleanup and ledger removal to normal recovery.
fn recover(
    root: &Path,
    expected: &str,
    restore: impl FnOnce(&AppliedSystemProxy) -> Result<(), AppError>,
) -> Result<(), AppError> {
    let path = root.join("recovery.json");
    if !path.try_exists().map_err(|_| guard_error())? {
        return Ok(());
    }
    let lock = root.join("session.lock");
    reject_reparse_points(&lock)?;
    let start = Instant::now();
    let _lease = loop {
        match fs::OpenOptions::new().write(true).share_mode(0).open(&lock) {
            Ok(file) => break file,
            Err(_) if start.elapsed() < Duration::from_secs(2) => {
                std::thread::sleep(Duration::from_millis(50))
            }
            Err(_) => return Err(guard_error()),
        }
    };
    reject_reparse_points(&path)?;
    let ledger: RecoveryLedger =
        serde_json::from_reader(fs::File::open(path).map_err(|_| guard_error())?)
            .map_err(|_| guard_error())?;
    if ledger.proxy_mode == ProxyMode::LocalProxy && fingerprint(&ledger)? == expected {
        if let Some(applied) = ledger.system_proxy.as_ref() {
            return restore(applied);
        }
    }
    Ok(())
}

pub(super) fn restore_orphan(applied: &AppliedSystemProxy) -> Result<(), AppError> {
    let port = applied
        .proxy_server
        .strip_prefix("127.0.0.1:")
        .and_then(|s| s.parse::<u16>().ok())
        .ok_or_else(guard_error)?;
    // A new listener on this port might belong to another proxy. Give the
    // old job time to exit, then keep the journal for a later check.
    let start = Instant::now();
    while crate::win_net::loopback_listener_pid(port)?.is_some() {
        if start.elapsed() >= Duration::from_secs(2) {
            return Err(guard_error());
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    SystemProxyManager::windows().restore(applied).map(|_| ())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_matching_orphan_can_restore_and_journal_is_retained() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let applied = AppliedSystemProxy {
            proxy_server: "127.0.0.1:3080".into(),
            bypass_local: Some(true),
            baseline: Default::default(),
        };
        let mut ledger = RecoveryLedger {
            session_id: "session".into(),
            kernel_pid: 42,
            started_at_ms: 1,
            profile_id: "p".into(),
            revision: 1,
            proxy_mode: ProxyMode::LocalProxy,
            adapter_name: None,
            adapter_luid: None,
            tun_dns_servers: vec![],
            network_baseline: None,
            session_dir: String::new(),
            system_proxy: Some(applied.clone()),
        };
        let token = fingerprint(&ledger).unwrap();
        let lease = HelperController::new(root.into())
            .unwrap()
            .acquire_lease()
            .unwrap();
        recovery::persist_ledger(root, &ledger).unwrap();
        assert!(recover(root, &token, |_| panic!("active lease")).is_err());
        drop(lease);
        let mut called = false;
        recover(root, &token, |p| {
            assert_eq!(p, &applied);
            called = true;
            Ok(())
        })
        .unwrap();
        assert!(called && root.join("recovery.json").exists());
        ledger.session_id.push('2');
        recovery::persist_ledger(root, &ledger).unwrap();
        recover(root, &token, |_| panic!("new session")).unwrap();
    }
}
