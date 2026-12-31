#![cfg(windows)]

use chengliu_app::{AppConfig, AppService};
use chengliu_contract::{ConnectionPhase, ErrorCode, LocalProxyRoutingMode, UserPreferences};
use chengliu_windows_runtime::ProfileStore;
use std::path::PathBuf;
use std::sync::Arc;
const VALID_MINIMAL: &str = include_str!("../../../tests/fixtures/valid_minimal.json");
use chengliu_app::{KernelRuntime, WindowsKernelRuntime};
use chengliu_windows_runtime::HelperLaunchMode;
use tokio::time::{sleep, Duration};
#[path = "../../../tests/helper_binary.rs"]
mod helper_binary;

fn cached_official_zip() -> PathBuf {
    let zip_name = chengliu_core_dist::current_manifest().zip_name;
    let repo_cache = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../target/core-cache")
        .join(zip_name);
    if repo_cache.is_file() {
        return repo_cache;
    }
    std::env::temp_dir()
        .join("chengliu-m0-official-cache")
        .join(zip_name)
}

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
    let zip = cached_official_zip();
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
    s.connect(pr.id.clone(), 1).await.unwrap();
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
    let selected = s
        .select_node(
            Some(sid.clone()),
            before.active_group.unwrap(),
            "香港 02".into(),
        )
        .await
        .unwrap();
    assert_eq!(selected.active_node.as_deref(), Some("香港 02"));
    let switched = s
        .set_routing_mode(LocalProxyRoutingMode::Global)
        .await
        .unwrap();
    assert_eq!(switched.session_id.as_ref(), Some(&sid));
    assert_eq!(
        switched.active_routing_mode,
        Some(LocalProxyRoutingMode::Global)
    );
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

    // A failed port change must finish cleanup before the old settings can start.
    let occupied = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let original = dc.preferences;
    s.update_preferences(UserPreferences {
        local_proxy_port: occupied.local_addr().unwrap().port(),
        ..original.clone()
    })
    .unwrap();
    s.connect(pr.id.clone(), 1).await.unwrap();
    let wait_for_phase = |phase| {
        let svc = s.clone();
        async move {
            tokio::time::timeout(Duration::from_secs(30), async {
                loop {
                    let snap = svc.get_snapshot();
                    if snap.phase == phase && !snap.cleanup_required {
                        return snap;
                    }
                    sleep(Duration::from_millis(100)).await;
                }
            })
            .await
            .unwrap()
        }
    };
    let failed = wait_for_phase(ConnectionPhase::Failed).await;
    assert_eq!(failed.last_error.unwrap().code, ErrorCode::PortConflict);
    assert!(failed.recovery_items.is_empty());
    drop(occupied);
    s.update_preferences(original).unwrap();
    s.connect(pr.id, 1).await.unwrap();
    let restored = wait_for_phase(ConnectionPhase::Connected).await;
    s.disconnect(restored.session_id).await.unwrap();
    assert_eq!(restored.active_local_proxy_port, Some(free_port));
    assert_eq!(restored.active_node.as_deref(), Some("香港 02"));
    assert_eq!(
        restored.active_routing_mode,
        Some(LocalProxyRoutingMode::Global)
    );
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
    let zip = cached_official_zip();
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
    let batch = s
        .probe_nodes(sid.clone(), vec!["香港 01".to_owned()])
        .await
        .unwrap();
    assert_eq!(batch.delays.len(), 1);
    assert_eq!(batch.countries.len(), 1);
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
