use chengliu_app::{AppConfig, AppService, FakeKernelRuntime};
use chengliu_contract::{ConnectionPhase, RecoveryItem};
use chengliu_storage::ProfileStore;
use std::sync::Arc;
use tokio::time::{sleep, timeout, Duration};

const VALID_MINIMAL: &str = include_str!("../../../tests/fixtures/valid_minimal.json");

#[tokio::test]
async fn helper_pipe_loss_ends_the_session_and_preserves_unresolved_cleanup() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, rt, id) = prepare_probe(&dir).await;
    svc.connect(id, 1).await.unwrap();
    connected(&svc).await;
    rt.residual_on_stop.lock().unwrap().push(RecoveryItem {
        category: "system_proxy".into(),
        identifier: "test".into(),
        description: "verify".into(),
        owned_by_session: true,
        modified_externally: false,
    });
    *rt.force_pipe_loss.lock().unwrap() = true;
    timeout(Duration::from_secs(4), async {
        while svc.get_snapshot().session_id.is_some() {
            sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let snapshot = svc.get_snapshot();
    assert_eq!(snapshot.phase, ConnectionPhase::RecoveryPending);
    assert_eq!(snapshot.recovery_items.len(), 1);
    assert!(!snapshot.system_proxy_active);
    assert!(rt.running_session.lock().unwrap().is_none());
}

#[tokio::test]
async fn probe_validates_live_members_and_rejects_old_sessions() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, rt, id) = prepare_probe(&dir).await;
    svc.connect(id, 1).await.unwrap();
    connected(&svc).await;
    let sid = svc.get_snapshot().session_id.unwrap();
    let nodes = vec!["MARKER_NODE_731".to_owned(), "香港 02".to_owned()];
    rt.probe_results
        .lock()
        .unwrap()
        .insert(nodes[1].clone(), 23);
    let batch = svc.probe_nodes(sid.clone(), nodes.clone()).await.unwrap();
    assert_eq!(batch.delays, vec![None, Some(23)]);
    assert_eq!(batch.countries, vec![Some("US"), None]);
    assert!(!serde_json::to_string(&batch).unwrap().contains("8.8.8.8"));
    assert!(!serde_json::to_string(&svc.get_snapshot())
        .unwrap()
        .contains("8.8.8.8"));
    assert!(svc.probe_nodes("old".into(), nodes.clone()).await.is_err());
    assert!(svc
        .probe_nodes(sid.clone(), vec!["not-a-member".into()])
        .await
        .is_err());
    assert!(svc
        .probe_nodes(sid.clone(), vec![nodes[0].clone(); 7])
        .await
        .is_err());
    svc.disconnect(Some(sid.clone())).await.unwrap();
    assert!(svc.probe_nodes(sid, nodes).await.is_err());
}

#[tokio::test]
async fn core_and_portal_failures_are_written_to_the_log() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, _rt, _id) = prepare_probe(&dir).await;
    svc.prepare_core_offline(dir.path().join("missing.zip").to_string_lossy().into_owned())
        .await
        .unwrap_err();
    assert!(svc
        .get_snapshot()
        .logs
        .iter()
        .any(|entry| entry.message.contains("代理核心安装失败")));
    svc.sync_portal_config("missing", 1).await.unwrap_err();
    assert!(svc
        .get_snapshot()
        .logs
        .iter()
        .any(|entry| entry.message.contains("账号配置同步失败")));
}

#[tokio::test]
async fn hysteria2_appears_in_selector_and_validates() {
    let mut config: serde_json::Value = serde_json::from_str(VALID_MINIMAL).unwrap();
    config["outbounds"][1] = serde_json::json!({
        "type":"hysteria2", "tag":"香港 01","server":"192.0.2.1","server_port":443,
        "password":"test-only","tls":{"enabled":true,"server_name":"example.invalid"},
        "obfs":{"type":"salamander","password":"test-obfs"}
    });
    let analyzed =
        chengliu_domain::analyze_config_bytes(&serde_json::to_vec(&config).unwrap(), false)
            .unwrap();
    assert!(analyzed.can_activate());
    assert_eq!(analyzed.nodes[0].protocol, "HYSTERIA2");
    assert!(!analyzed.nodes[0].transport_summary.contains("test-only"));
}

async fn connected(svc: &AppService) {
    timeout(Duration::from_secs(3), async {
        while svc.get_snapshot().phase != ConnectionPhase::Connected {
            sleep(Duration::from_millis(5)).await
        }
    })
    .await
    .unwrap()
}

async fn prepare_probe(
    dir: &tempfile::TempDir,
) -> (Arc<AppService>, Arc<FakeKernelRuntime>, String) {
    let rt = Arc::new(FakeKernelRuntime::new());
    let store = ProfileStore::new(dir.path().into()).unwrap();
    let svc = AppService::new(
        store,
        rt.clone(),
        AppConfig {
            test_no_tun: true,
            assume_core_ready_for_tests: true,
            ..Default::default()
        },
    )
    .unwrap();
    let f = dir.path().join("probe.json");
    let raw = VALID_MINIMAL
        .replace("香港 01", "MARKER_NODE_731")
        .replace("192.0.2.1", "8.8.8.8")
        .replace("192.0.2.2", "10.0.0.2");
    std::fs::write(&f, raw).unwrap();
    let prev = svc
        .preview_import_file(f.to_string_lossy().into_owned(), None)
        .unwrap();
    let st = svc
        .stage_rules(prev.preview_id, prev.raw_sha256, true)
        .await
        .unwrap();
    let p = svc
        .commit_profile(st.staged_id, "PRIVATE_NAME_731".into(), None, true)
        .unwrap();
    (svc, rt, p.id)
}
async fn refresh(svc: &Arc<AppService>, id: &str) {
    let p = svc
        .refresh_profile_preview(id.to_string(), true)
        .await
        .unwrap();
    let st = svc
        .stage_rules(p.preview_id, p.raw_sha256, true)
        .await
        .unwrap();
    svc.commit_profile(st.staged_id, "probe".into(), Some(1), false)
        .unwrap();
}

#[tokio::test]
async fn rollback_and_refresh_never_reuses_a_revision() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, _rt, id) = prepare_probe(&dir).await;
    svc.connect(id.clone(), 1).await.unwrap();
    connected(&svc).await;
    svc.disconnect(None).await.unwrap();
    refresh(&svc, &id).await;
    svc.rollback_profile(id.clone()).unwrap();
    refresh(&svc, &id).await;
    let store = ProfileStore::new(dir.path().to_path_buf()).unwrap();
    let idx = store.load_index().unwrap();
    let versions = idx.profiles[0]
        .revisions
        .iter()
        .map(|r| r.revision)
        .collect::<Vec<_>>();
    assert_eq!(versions, vec![1, 3]);
    assert!(store.read_raw_config(&id, 1).is_ok());
    assert!(store.read_raw_config(&id, 2).is_err());
    assert!(store.read_raw_config(&id, 3).is_ok());
}
#[tokio::test]
async fn reconnect_is_serialized_with_late_start_cleanup() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, rt, id) = prepare_probe(&dir).await;
    *rt.start_delay_ms.lock().unwrap() = 150;
    let op = svc.connect(id.clone(), 1).await.unwrap();
    tokio::task::yield_now().await;
    assert_eq!(svc.get_snapshot().phase, ConnectionPhase::Starting);
    *rt.start_delay_ms.lock().unwrap() = 0;
    let (cancelled, restarted) = tokio::join!(biased;svc.cancel_operation(op),svc.connect(id,1));
    cancelled.unwrap();
    restarted.unwrap();
    connected(&svc).await;
    let new_sid = svc.get_snapshot().session_id.unwrap();
    assert_eq!(rt.running_session.lock().unwrap().as_ref(), Some(&new_sid));
    svc.disconnect(None).await.unwrap();
}
#[tokio::test]
async fn recheck_preserves_active_session_and_disconnect() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, rt, id) = prepare_probe(&dir).await;
    svc.connect(id, 1).await.unwrap();
    connected(&svc).await;
    rt.residual_on_stop.lock().unwrap().push(RecoveryItem {
        category: "ledger".into(),
        identifier: "recovery.json".into(),
        description: "probe".into(),
        owned_by_session: true,
        modified_externally: false,
    });
    let after = svc.recheck_recovery().await.unwrap();
    assert_eq!(after.phase, ConnectionPhase::Connected);
    assert_eq!(after.session_id, *rt.running_session.lock().unwrap());
    assert_eq!(
        svc.disconnect(None).await.unwrap().phase,
        ConnectionPhase::RecoveryPending
    );
    assert!(rt.running_session.lock().unwrap().is_none());
    rt.residual_on_stop.lock().unwrap().clear();
    assert_eq!(
        svc.recheck_recovery().await.unwrap().phase,
        ConnectionPhase::Disconnected
    );
}
#[tokio::test]
async fn diagnostics_do_not_record_profile_or_node_names() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, _rt, id) = prepare_probe(&dir).await;
    svc.connect(id, 1).await.unwrap();
    connected(&svc).await;
    svc.select_node(
        svc.get_snapshot().session_id,
        "节点 选择".into(),
        "MARKER_NODE_731".into(),
    )
    .await
    .unwrap();
    for secret in ["MARKER_NODE_731", "PRIVATE_NAME_731"] {
        assert!(!svc.export_sanitized_logs().contains(secret));
        assert!(svc
            .get_snapshot()
            .logs
            .iter()
            .all(|l| !l.message.contains(secret)));
    }
    svc.disconnect(None).await.unwrap();
}
#[tokio::test]
async fn live_revision_is_pinned_until_disconnect() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, _rt, id) = prepare_probe(&dir).await;
    svc.connect(id.clone(), 1).await.unwrap();
    connected(&svc).await;
    refresh(&svc, &id).await;
    let snap = svc.get_snapshot();
    assert_eq!(snap.running_profile.unwrap().revision, 1);
    assert_eq!(snap.profiles[0].revision, 2);
    assert_eq!(snap.profiles[0].last_good_revision, Some(1));
    let stopped = svc.disconnect(None).await.unwrap();
    assert!(stopped.running_profile.is_none());
    assert_eq!(stopped.profiles[0].revision, 2);
}

#[cfg(windows)]
#[tokio::test]
async fn failed_index_commit_keeps_old_revision_and_candidate() {
    use std::os::windows::fs::OpenOptionsExt;
    let dir = tempfile::tempdir().unwrap();
    let (svc, _rt, id) = prepare_probe(&dir).await;
    let p = svc.refresh_profile_preview(id.clone(), true).await.unwrap();
    let st = svc
        .stage_rules(p.preview_id, p.raw_sha256, true)
        .await
        .unwrap();
    let lock = std::fs::OpenOptions::new()
        .read(true)
        .share_mode(1)
        .open(dir.path().join("index.json"))
        .unwrap();
    assert!(svc
        .commit_profile(st.staged_id.clone(), "probe".into(), Some(1), false)
        .is_err());
    assert_eq!(svc.get_snapshot().profiles[0].revision, 1);
    let store = ProfileStore::new(dir.path().into()).unwrap();
    assert!(store.read_raw_config(&id, 1).is_ok());
    assert_eq!(store.load_index().unwrap().profiles[0].current_revision, 1);
    drop(lock);
    assert_eq!(
        svc.commit_profile(st.staged_id, "probe".into(), Some(1), false)
            .unwrap()
            .revision,
        2
    );
}

#[tokio::test]
async fn select_node_is_not_blocked_by_slow_poll_and_ignores_stale_poll_result() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, rt, id) = prepare_probe(&dir).await;
    *rt.poll_delay_ms.lock().unwrap() = 700;
    svc.connect(id, 1).await.unwrap();
    connected(&svc).await;
    let sid = svc.get_snapshot().session_id.unwrap();
    assert_eq!(
        svc.get_snapshot().active_node.as_deref(),
        Some("MARKER_NODE_731")
    );

    // Let the first 1 Hz poll enter `poll_status` (holding the pre-switch snapshot for 700ms).
    sleep(Duration::from_millis(100)).await;

    // `select_node` must NOT wait for the 700ms poll to finish!
    let started = std::time::Instant::now();
    let switched = svc
        .select_node(Some(sid.clone()), "节点 选择".into(), "香港 02".into())
        .await
        .unwrap();
    assert!(
        started.elapsed() < Duration::from_millis(450),
        "select_node blocked behind slow poll: {:?}",
        started.elapsed()
    );
    assert_eq!(switched.active_node.as_deref(), Some("香港 02"));

    // Wait for the stale pre-switch poll (carrying "MARKER_NODE_731") to finish;
    // it must NEVER revert `active_node` back to the old node or drop phase.
    sleep(Duration::from_millis(800)).await;
    let after = svc.get_snapshot();
    assert_eq!(after.phase, ConnectionPhase::Connected);
    assert_eq!(after.active_node.as_deref(), Some("香港 02"));
    svc.disconnect(Some(sid)).await.unwrap();
}

#[tokio::test]
async fn yielded_busy_poll_does_not_mark_control_api_lost() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, rt, id) = prepare_probe(&dir).await;
    svc.connect(id, 1).await.unwrap();
    connected(&svc).await;
    *rt.poll_busy_once.lock().unwrap() = true;
    sleep(Duration::from_millis(1200)).await;
    let snap = svc.get_snapshot();
    assert_eq!(snap.phase, ConnectionPhase::Connected);
    assert!(snap.control_api_healthy);
    svc.disconnect(snap.session_id).await.unwrap();
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn linux_tun_route_loss_self_heals_without_legacy_auto_reconnect_preference() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, rt, id) = prepare_probe(&dir).await;
    let mut prefs = svc.get_snapshot().preferences;
    prefs.proxy_mode = chengliu_contract::ProxyMode::Tun;
    prefs.auto_reconnect = false;
    svc.update_preferences(prefs).unwrap();
    svc.connect(id, 1).await.unwrap();
    connected(&svc).await;
    let old_sid = svc.get_snapshot().session_id.unwrap();

    *rt.force_network_unhealthy.lock().unwrap() = true;
    timeout(Duration::from_secs(6), async {
        while !svc
            .get_snapshot()
            .logs
            .iter()
            .any(|entry| entry.message.contains("将在 5 秒后自动重建连接"))
        {
            sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();

    let degraded = svc.get_snapshot();
    assert_eq!(degraded.phase, ConnectionPhase::ControlApiLost);
    assert!(degraded.control_api_healthy);
    assert_eq!(
        degraded.reachability,
        chengliu_contract::ReachabilityState::Unreachable
    );
    assert!(degraded
        .last_error
        .is_some_and(|error| error.user_message.contains("策略路由失效")));

    *rt.force_network_unhealthy.lock().unwrap() = false;
    let recovered = timeout(Duration::from_secs(10), async {
        loop {
            let snapshot = svc.get_snapshot();
            if snapshot.phase == ConnectionPhase::Connected
                && snapshot.session_id.as_deref() != Some(old_sid.as_str())
            {
                break snapshot;
            }
            sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    let new_sid = recovered.session_id.clone().unwrap();
    assert_ne!(new_sid, old_sid);
    assert!(recovered.control_api_healthy);
    assert!(!recovered.preferences.auto_reconnect);
    assert_eq!(
        rt.running_session.lock().unwrap().as_deref(),
        Some(new_sid.as_str())
    );
    assert!(recovered
        .logs
        .iter()
        .any(|entry| { entry.message.contains("TUN 策略路由持续异常") }));
    svc.disconnect(Some(new_sid)).await.unwrap();
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn linux_reachability_uses_active_node_probe_without_rebuilding_tun() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, rt, id) = prepare_probe(&dir).await;
    rt.probe_results
        .lock()
        .unwrap()
        .insert("MARKER_NODE_731".into(), 37);
    let mut prefs = svc.get_snapshot().preferences;
    prefs.proxy_mode = chengliu_contract::ProxyMode::Tun;
    prefs.auto_reconnect = false;
    svc.update_preferences(prefs).unwrap();
    svc.connect(id, 1).await.unwrap();
    connected(&svc).await;

    timeout(Duration::from_secs(3), async {
        while svc.get_snapshot().reachability != chengliu_contract::ReachabilityState::Available {
            sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    let sid = svc.get_snapshot().session_id.unwrap();
    svc.select_node(Some(sid.clone()), "节点 选择".into(), "香港 02".into())
        .await
        .unwrap();
    timeout(Duration::from_secs(3), async {
        while svc.get_snapshot().reachability != chengliu_contract::ReachabilityState::Unreachable {
            sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();

    let snapshot = svc.get_snapshot();
    assert_eq!(snapshot.phase, ConnectionPhase::Connected);
    assert!(snapshot.control_api_healthy);
    assert_eq!(snapshot.session_id.as_deref(), Some(sid.as_str()));
    assert_eq!(
        rt.running_session.lock().unwrap().as_deref(),
        Some(sid.as_str())
    );
    assert!(!snapshot
        .logs
        .iter()
        .any(|entry| entry.message.contains("自动重建连接")));
    svc.disconnect(Some(sid)).await.unwrap();
}
