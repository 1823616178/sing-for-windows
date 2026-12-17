use chengliu_app::{AppConfig, AppService};
use chengliu_contract::{ConnectionPhase, UserPreferences};
use chengliu_windows_runtime::ProfileStore;
use std::sync::Arc;
const VALID_MINIMAL: &str = include_str!("../../../tests/fixtures/valid_minimal.json");
use chengliu_app::{KernelRuntime, WindowsKernelRuntime};
use chengliu_windows_runtime::HelperLaunchMode;
use tokio::time::{sleep, Duration};
#[path = "../../../tests/helper_binary.rs"]
mod helper_binary;

#[tokio::test]
#[ignore = "requires the cached M0 ZIP and the debug helper"]
async fn live_recheck_keeps_real_kernel_controllable() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("helper");
    let store = ProfileStore::new(tmp.path().join("user")).unwrap();
    let helper_exe = helper_binary::helper_binary_path().canonicalize().unwrap();
    let rt = Arc::new(WindowsKernelRuntime::new(
        HelperLaunchMode::DirectForTests {
            helper_exe,
            protected_root: root.clone(),
        },
        store.clone(),
    ));
    let s = AppService::new(
        store,
        rt.clone(),
        AppConfig {
            test_no_tun: true,
            ..Default::default()
        },
    )
    .unwrap();
    let zip = std::env::temp_dir()
        .join("chengliu-m0-official-cache")
        .join(chengliu_core_dist::current_manifest().zip_name);
    s.prepare_core_offline(zip.to_string_lossy().into_owned())
        .await
        .unwrap();
    let f = tmp.path().join("fake.json");
    std::fs::write(&f, VALID_MINIMAL).unwrap();
    let p = s
        .preview_import_file(f.to_string_lossy().into_owned(), None)
        .unwrap();
    let st = s
        .stage_rules(p.preview_id, p.raw_sha256, true)
        .await
        .unwrap();
    let pr = s
        .commit_profile(st.staged_id, "test".into(), None, true)
        .unwrap();
    let free_port = {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        l.local_addr().unwrap().port()
    };
    s.update_preferences(UserPreferences {
        local_proxy_port: free_port,
        ..Default::default()
    })
    .unwrap();
    s.connect(pr.id, 1).await.unwrap();
    for _ in 0..300 {
        sleep(Duration::from_millis(100)).await;
        if matches!(
            s.get_snapshot().phase,
            ConnectionPhase::Connected | ConnectionPhase::Failed
        ) {
            break;
        }
    }
    let before = s.get_snapshot();
    println!(
        "Actual before: {:?}, error: {:?}",
        before.phase, before.last_error
    );
    assert_eq!(before.phase, ConnectionPhase::Connected);
    let sid = before.session_id.unwrap();
    let after = s.recheck_recovery().await.unwrap();
    let dc = s.disconnect(None).await.unwrap();
    let alive = rt
        .query_status(&sid)
        .await
        .map(|x| x.alive)
        .unwrap_or(false);
    println!(
        "After recovery {:?}, after disconnect {:?}, actual alive: {}",
        after.phase, dc.phase, alive
    );
    if alive {
        rt.stop_session(&sid, "test_cleanup").await.unwrap();
    }
    println!("Cleaned: {}", !root.join("recovery.json").exists());
    assert!(!alive);
    assert_eq!(after.session_id, Some(sid));
    assert_eq!(dc.phase, ConnectionPhase::Disconnected);
    assert!(!root.join("recovery.json").exists());
}

#[tokio::test]
#[ignore = "requires elevation; creates and removes a real test TUN adapter"]
async fn real_tun_start_probe_and_cleanup() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("helper");
    let store = ProfileStore::new(tmp.path().join("user")).unwrap();
    let helper_exe = helper_binary::helper_binary_path().canonicalize().unwrap();
    let rt = Arc::new(WindowsKernelRuntime::new(
        HelperLaunchMode::DirectForTests {
            helper_exe,
            protected_root: root.clone(),
        },
        store.clone(),
    ));
    let s = AppService::new(store, rt.clone(), AppConfig::default()).unwrap();
    let zip = std::env::temp_dir()
        .join("chengliu-m0-official-cache")
        .join(chengliu_core_dist::current_manifest().zip_name);
    s.prepare_core_offline(zip.to_string_lossy().into_owned())
        .await
        .unwrap();
    let f = tmp.path().join("tun-test.json");
    std::fs::write(&f, VALID_MINIMAL).unwrap();
    let p = s
        .preview_import_file(f.to_string_lossy().into_owned(), None)
        .unwrap();
    let st = s
        .stage_rules(p.preview_id, p.raw_sha256, true)
        .await
        .unwrap();
    let pr = s
        .commit_profile(st.staged_id, "test".into(), None, true)
        .unwrap();
    s.update_preferences(UserPreferences {
        proxy_mode: chengliu_contract::ProxyMode::Tun,
        ..Default::default()
    })
    .unwrap();
    s.connect(pr.id, 1).await.unwrap();
    for _ in 0..400 {
        sleep(Duration::from_millis(100)).await;
        if matches!(
            s.get_snapshot().phase,
            ConnectionPhase::Connected | ConnectionPhase::Failed
        ) {
            break;
        }
    }
    let before = s.get_snapshot();
    assert_eq!(
        before.phase,
        ConnectionPhase::Connected,
        "error: {:?}; logs: {:?}",
        before.last_error,
        before.logs
    );
    let sid = before.session_id.unwrap();
    let session_dir = root.join("sessions").join(&sid);
    assert!(session_dir.is_dir());
    let ledger: serde_json::Value =
        serde_json::from_slice(&std::fs::read(root.join("recovery.json")).unwrap()).unwrap();
    assert_eq!(ledger["adapter_name"].as_str(), Some("ChengliuTest"));
    assert!(ledger["adapter_luid"].as_u64().is_some());
    let status = rt.query_status(&sid).await.unwrap();
    assert!(status.alive && status.control_api_healthy && status.network_healthy);
    let delays = s
        .probe_nodes(sid.clone(), vec!["香港 01".to_owned()])
        .await
        .unwrap();
    assert_eq!(delays.len(), 1);
    sleep(Duration::from_millis(1500)).await;
    assert!(s
        .get_snapshot()
        .logs
        .iter()
        .all(|entry| !entry.message.contains("香港 01")));
    let dc = s.disconnect(None).await.unwrap();
    let alive = rt
        .query_status(&sid)
        .await
        .map(|x| x.alive)
        .unwrap_or(false);
    if alive {
        rt.stop_session(&sid, "test_cleanup").await.unwrap();
    }
    assert!(!alive);
    assert!(!session_dir.exists());
    assert_eq!(dc.phase, ConnectionPhase::Disconnected);
    assert!(!root.join("recovery.json").exists());
}
