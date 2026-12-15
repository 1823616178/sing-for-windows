use chengliu_contract::{ErrorCode, HelperRequest, HelperResponse};
use chengliu_core_dist::{
    download_official_zip, run_kernel_check, verify_and_extract_zip, SING_BOX_1_14_9_WINDOWS_AMD64,
};
use chengliu_windows_runtime::{launch_helper, HelperLaunchMode, ProfileStore};
use sha2::{Digest, Sha256};
use std::path::PathBuf;
use std::time::Duration;

const VALID_MINIMAL: &str = include_str!("../../../tests/fixtures/valid_minimal.json");
const STRUCTURE_ONLY: &str = include_str!("../../../docs/examples/structure-only.json");

fn helper_binary_path() -> PathBuf {
    let ws_root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .to_path_buf();
    let exe = ws_root.join("target").join("debug").join("chengliu-helper.exe");
    assert!(
        exe.is_file(),
        "chengliu-helper.exe must be built first (cargo build -p chengliu-windows-helper): {}",
        exe.display()
    );
    exe
}

async fn ensure_cached_official_zip() -> PathBuf {
    let cache_dir = std::env::temp_dir().join("chengliu-m0-official-cache");
    std::fs::create_dir_all(&cache_dir).unwrap();
    let zip_path = cache_dir.join(SING_BOX_1_14_9_WINDOWS_AMD64.zip_name);
    if !zip_path.is_file() {
        download_official_zip(&SING_BOX_1_14_9_WINDOWS_AMD64, &zip_path, |_, _| {})
            .await
            .expect("failed to download official sing-box v1.14.9 x64 ZIP");
    }
    zip_path
}

#[tokio::test]
async fn m0_real_singbox_helper_ipc_job_clash_api_switch_and_crash_cleanup() {
    // 1. Download/reuse official sing-box v1.14.9 x64 ZIP, verify SHA-256, extract, verify version, and check structure-only.json.
    let official_zip = ensure_cached_official_zip().await;
    let tmp = tempfile::tempdir().unwrap();
    let local_cores = tmp.path().join("local-cores");
    let verified =
        verify_and_extract_zip(&SING_BOX_1_14_9_WINDOWS_AMD64, &official_zip, &local_cores)
            .expect("official v1.14.9 ZIP verification failed");
    assert_eq!(verified.version, "1.14.9");
    assert_eq!(verified.arch, "amd64");
    assert!(verified.build_tags.iter().any(|t| t == "with_quic"));
    assert!(verified.build_tags.iter().any(|t| t == "with_clash_api"));

    let structure_path = tmp.path().join("structure-only.json");
    std::fs::write(&structure_path, STRUCTURE_ONLY).unwrap();
    run_kernel_check(&verified.exe_path, &structure_path)
        .expect("real sing-box.exe check failed on structure-only.json");

    let mut hy: serde_json::Value = serde_json::from_str(VALID_MINIMAL).unwrap();
    hy["outbounds"][1] = serde_json::json!({
        "type":"hysteria2", "tag":"香港 01", "server":"192.0.2.1","server_port":443,
        "password":"test-only","tls":{"enabled":true,"server_name":"example.invalid"},
        "obfs":{"type":"salamander","password":"test-obfs"}
    });
    let hy_path = tmp.path().join("hysteria2.json");
    std::fs::write(&hy_path,serde_json::to_vec(&hy).unwrap()).unwrap();
    run_kernel_check(&verified.exe_path,&hy_path).expect("Hysteria2 validation");

    // 2. Launch REAL chengliu-helper.exe over restricted Named Pipe (SDDL + PID + 32-byte nonce handshake).
    let store = ProfileStore::new(tmp.path().join("user-store")).unwrap();
    let protected_root = tmp.path().join("protected-root");
    let mode = HelperLaunchMode::DirectForTests {
        helper_exe: helper_binary_path(),
        protected_root: protected_root.clone(),
    };

    let sid_install = "m0-install-01";
    let mut install_helper = launch_helper(&mode, &store, sid_install)
        .expect("failed to connect & handshake with chengliu-helper.exe");

    let inst_resp = install_helper
        .client
        .send_request(&HelperRequest::InstallCore {
            zip_path: official_zip.to_string_lossy().into_owned(),
            expected_zip_sha256: SING_BOX_1_14_9_WINDOWS_AMD64.zip_sha256.to_string(),
            expected_version: "1.14.9".to_string(),
            expected_arch: "amd64".to_string(),
        })
        .unwrap();
    match inst_resp {
        HelperResponse::CoreInstalled {
            version,
            arch,
            exe_sha256,
            ..
        } => {
            assert_eq!(version, "1.14.9");
            assert_eq!(arch, "amd64");
            assert_eq!(
                exe_sha256,
                SING_BOX_1_14_9_WINDOWS_AMD64.exe_sha256.unwrap()
            );
        }
        other => panic!("unexpected InstallCore response: {other:?}"),
    }
    drop(install_helper);

    // 3. Start REAL sing-box.exe inside Win32 Job Object (test_no_tun: true), verify Clash API & live Chinese-node switch!
    let raw_cfg_path = tmp.path().join("valid_minimal.json");
    std::fs::write(&raw_cfg_path, VALID_MINIMAL).unwrap();
    let raw_sha = hex::encode(Sha256::digest(VALID_MINIMAL.as_bytes()));

    // W05 tamper check: wrong SHA-256 must be rejected by helper!
    let mut tamper_helper = launch_helper(&mode, &store, "m0-tamper-01").unwrap();
    let tamper_resp = tamper_helper
        .client
        .send_request(&HelperRequest::StartSession {
            session_id: "m0-tamper-01".to_string(),
            profile_id: "prf-test".to_string(),
            revision: 1,
            core_version: "1.14.9".to_string(),
            raw_config_path: raw_cfg_path.to_string_lossy().into_owned(),
            raw_config_sha256: "0000000000000000000000000000000000000000000000000000000000000000"
                .to_string(),
            staged_rules: Vec::new(),
            preferred_node: None,
            test_no_tun: true,
        })
        .unwrap();
    match tamper_resp {
        HelperResponse::Error { error } => assert_eq!(error.code, ErrorCode::CoreIntegrityFailed),
        other => panic!("expected tamper rejection, got: {other:?}"),
    }
    drop(tamper_helper);

    // Real start -> switch "香港 01" -> "香港 02" -> readback -> query status -> stop!
    let sid = "m0-real-run-01";
    let mut run_helper = launch_helper(&mode, &store, sid).unwrap();
    let start_resp = run_helper
        .client
        .send_request(&HelperRequest::StartSession {
            session_id: sid.to_string(),
            profile_id: "prf-test".to_string(),
            revision: 1,
            core_version: "1.14.9".to_string(),
            raw_config_path: raw_cfg_path.to_string_lossy().into_owned(),
            raw_config_sha256: raw_sha.clone(),
            staged_rules: Vec::new(),
            preferred_node: Some("香港 01".to_string()),
            test_no_tun: true,
        })
        .unwrap();
    let kernel_pid = match start_resp {
        HelperResponse::SessionStarted {
            kernel_pid,
            active_group,
            active_node,
            members,
            ..
        } => {
            assert!(kernel_pid > 0);
            assert_eq!(active_group, "节点 选择");
            assert_eq!(active_node, "香港 01");
            assert_eq!(members, vec!["香港 01".to_string(), "香港 02".to_string()]);
            kernel_pid
        }
        other => panic!("unexpected StartSession response: {other:?}"),
    };

    // W02: Live switch to Chinese + space node and verify readback
    let sel_resp = run_helper
        .client
        .send_request(&HelperRequest::SelectNode {
            session_id: sid.to_string(),
            group_tag: "节点 选择".to_string(),
            member_tag: "香港 02".to_string(),
        })
        .unwrap();
    match sel_resp {
        HelperResponse::NodeSelected { active_node, .. } => assert_eq!(active_node, "香港 02"),
        other => panic!("unexpected SelectNode response: {other:?}"),
    }

    // Query live status & traffic
    tokio::time::sleep(Duration::from_millis(1200)).await;
    let status_resp = run_helper
        .client
        .send_request(&HelperRequest::QueryStatus {
            session_id: sid.to_string(),
        })
        .unwrap();
    match status_resp {
        HelperResponse::StatusReport {
            alive,
            control_api_healthy,
            active_node,
            ..
        } => {
            assert!(alive);
            assert!(control_api_healthy);
            assert_eq!(active_node.as_deref(), Some("香港 02"));
        }
        other => panic!("unexpected QueryStatus response: {other:?}"),
    }

    // Normal stop -> verify clean exit and removal of recovery ledger & session dir!
    let stop_resp = run_helper
        .client
        .send_request(&HelperRequest::StopSession {
            session_id: sid.to_string(),
            reason: "m0_test_done".to_string(),
        })
        .unwrap();
    match stop_resp {
        HelperResponse::SessionStopped {
            graceful,
            network_clean,
            ..
        } => {
            println!("M0 StopSession: graceful={graceful}, network_clean={network_clean}");
            assert!(graceful, "expected graceful Ctrl+Break shutdown of sing-box.exe!");
            assert!(network_clean);
        }
        other => panic!("unexpected StopSession response: {other:?}"),
    }
    drop(run_helper);

    assert!(!protected_root.join("recovery.json").exists());
    assert!(!protected_root.join("sessions").join(sid).exists());
    assert!(!is_pid_running(kernel_pid), "orphan sing-box.exe left running!");

    // 4. W04: Client crash / sudden pipe disconnect MUST automatically kill sing-box.exe & clean up!
    let sid_crash = "m0-crash-02";
    let mut crash_helper = launch_helper(&mode, &store, sid_crash).unwrap();
    let crash_start = crash_helper
        .client
        .send_request(&HelperRequest::StartSession {
            session_id: sid_crash.to_string(),
            profile_id: "prf-test".to_string(),
            revision: 1,
            core_version: "1.14.9".to_string(),
            raw_config_path: raw_cfg_path.to_string_lossy().into_owned(),
            raw_config_sha256: raw_sha,
            staged_rules: Vec::new(),
            preferred_node: None,
            test_no_tun: true,
        })
        .unwrap();
    let crash_pid = match crash_start {
        HelperResponse::SessionStarted { kernel_pid, .. } => kernel_pid,
        other => panic!("unexpected crash test start: {other:?}"),
    };
    assert!(is_pid_running(crash_pid));

    // Simulate client crash by dropping the Named Pipe without sending StopSession!
    drop(crash_helper);

    // Wait up to 7s for helper to detect disconnect, stop sing-box, and clean up.
    let mut cleaned = false;
    for _ in 0..35 {
        if !is_pid_running(crash_pid) && !protected_root.join("recovery.json").exists() {
            cleaned = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    assert!(cleaned, "helper failed to kill sing-box and clean up after pipe disconnect!");
}

fn is_pid_running(pid: u32) -> bool {
    use windows::Win32::Foundation::{CloseHandle, STILL_ACTIVE};
    use windows::Win32::System::Threading::{
        GetExitCodeProcess, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION,
    };
    unsafe {
        let Ok(h) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) else {
            return false;
        };
        let mut code = 0u32;
        let ok = GetExitCodeProcess(h, &mut code).is_ok() && code == STILL_ACTIVE.0 as u32;
        let _ = CloseHandle(h);
        ok
    }
}
