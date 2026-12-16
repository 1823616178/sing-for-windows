use chengliu_app::{AppConfig, AppService, FakeKernelRuntime};
use chengliu_contract::{
    ConnectionPhase, ErrorCode, LocalProxyRoutingMode, ProxyMode, UserPreferences,
    DEFAULT_LOCAL_PROXY_PORT,
};
use chengliu_windows_runtime::ProfileStore;
use std::sync::Arc;
use tokio::time::{sleep, timeout, Duration};

const VALID_MINIMAL: &str = include_str!("../../../tests/fixtures/valid_minimal.json");

async fn wait_connected(svc: &AppService) {
    timeout(Duration::from_secs(3), async {
        while svc.get_snapshot().phase != ConnectionPhase::Connected {
            sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("timed out waiting for Connected");
}

async fn setup_service(
    dir: &tempfile::TempDir,
) -> (Arc<AppService>, Arc<FakeKernelRuntime>, String) {
    let rt = Arc::new(FakeKernelRuntime::new());
    let store = ProfileStore::new(dir.path().to_path_buf()).unwrap();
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
    let f = dir.path().join("valid.json");
    std::fs::write(&f, VALID_MINIMAL).unwrap();
    let prev = svc
        .preview_import_file(f.to_string_lossy().into_owned(), None)
        .unwrap();
    let st = svc
        .stage_rules(prev.preview_id, prev.raw_sha256, true)
        .await
        .unwrap();
    let p = svc
        .commit_profile(st.staged_id, "测试配置".into(), None, true)
        .unwrap();
    (svc, rt, p.id)
}

#[tokio::test]
async fn local_proxy_connect_live_routing_and_system_proxy_lifecycle() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, rt, id) = setup_service(&dir).await;

    // Defaults to LocalProxy + Rule + port 3067 + auto system proxy
    let initial = svc.get_snapshot();
    assert_eq!(initial.preferences.proxy_mode, ProxyMode::LocalProxy);
    assert_eq!(
        initial.preferences.local_proxy_routing_mode,
        LocalProxyRoutingMode::Rule
    );
    assert_eq!(
        initial.preferences.local_proxy_port,
        DEFAULT_LOCAL_PROXY_PORT
    );
    assert!(initial.preferences.auto_set_system_proxy);
    assert!(initial.capabilities.supports_local_proxy);

    svc.connect(id, 1).await.unwrap();
    wait_connected(&svc).await;

    let snap = svc.get_snapshot();
    assert_eq!(snap.active_proxy_mode, Some(ProxyMode::LocalProxy));
    assert_eq!(snap.active_routing_mode, Some(LocalProxyRoutingMode::Rule));
    assert_eq!(snap.active_local_proxy_port, Some(DEFAULT_LOCAL_PROXY_PORT));
    assert!(snap.system_proxy_active);
    assert_eq!(
        *rt.current_proxy_mode.lock().unwrap(),
        Some(ProxyMode::LocalProxy)
    );

    // Live switch Rule -> Global
    let snap = svc
        .set_routing_mode(LocalProxyRoutingMode::Global)
        .await
        .unwrap();
    assert_eq!(
        snap.active_routing_mode,
        Some(LocalProxyRoutingMode::Global)
    );
    assert_eq!(
        snap.preferences.local_proxy_routing_mode,
        LocalProxyRoutingMode::Global
    );
    assert_eq!(
        *rt.current_routing_mode.lock().unwrap(),
        Some(LocalProxyRoutingMode::Global)
    );

    // Live switch Global -> Rule
    let snap = svc
        .set_routing_mode(LocalProxyRoutingMode::Rule)
        .await
        .unwrap();
    assert_eq!(snap.active_routing_mode, Some(LocalProxyRoutingMode::Rule));
    assert_eq!(
        snap.preferences.local_proxy_routing_mode,
        LocalProxyRoutingMode::Rule
    );

    // Live toggle Windows System Proxy off & back on
    let snap = svc.set_system_proxy(false).await.unwrap();
    assert!(!snap.system_proxy_active);
    assert!(!snap.preferences.auto_set_system_proxy);
    assert!(!*rt.current_system_proxy_active.lock().unwrap());

    let snap = svc.set_system_proxy(true).await.unwrap();
    assert!(snap.system_proxy_active);
    assert!(snap.preferences.auto_set_system_proxy);

    // Disconnect clears live fields while retaining persisted preferences
    let stopped = svc.disconnect(None).await.unwrap();
    assert_eq!(stopped.phase, ConnectionPhase::Disconnected);
    assert_eq!(stopped.active_proxy_mode, None);
    assert_eq!(stopped.active_routing_mode, None);
    assert_eq!(stopped.active_local_proxy_port, None);
    assert!(!stopped.system_proxy_active);
    assert!(stopped.preferences.auto_set_system_proxy);
}

#[tokio::test]
async fn tun_mode_connect_and_rejects_local_proxy_live_controls() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, rt, id) = setup_service(&dir).await;

    svc.update_preferences(UserPreferences {
        proxy_mode: ProxyMode::Tun,
        ..Default::default()
    })
    .unwrap();

    svc.connect(id, 1).await.unwrap();
    wait_connected(&svc).await;

    let snap = svc.get_snapshot();
    assert_eq!(snap.active_proxy_mode, Some(ProxyMode::Tun));
    assert_eq!(snap.active_routing_mode, None);
    assert_eq!(snap.active_local_proxy_port, None);
    assert!(!snap.system_proxy_active);
    assert_eq!(*rt.current_proxy_mode.lock().unwrap(), Some(ProxyMode::Tun));

    // LocalProxy-only live controls are rejected while connected in TUN mode
    let err_route = svc
        .set_routing_mode(LocalProxyRoutingMode::Global)
        .await
        .unwrap_err();
    assert_eq!(err_route.code, ErrorCode::ValidationFailed);

    let err_sys = svc.set_system_proxy(true).await.unwrap_err();
    assert_eq!(err_sys.code, ErrorCode::ValidationFailed);

    // After disconnect, updating preferences via set_routing_mode / set_system_proxy works
    svc.disconnect(None).await.unwrap();
    let after = svc
        .set_routing_mode(LocalProxyRoutingMode::Global)
        .await
        .unwrap();
    assert_eq!(
        after.preferences.local_proxy_routing_mode,
        LocalProxyRoutingMode::Global
    );
    let after = svc.set_system_proxy(false).await.unwrap();
    assert!(!after.preferences.auto_set_system_proxy);
}

#[tokio::test]
async fn preferences_port_validation_and_persistence() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, _rt, _id) = setup_service(&dir).await;

    // Privileged port (< 1024) resets safely to default 3067
    let clamped = svc
        .update_preferences(UserPreferences {
            local_proxy_port: 80,
            ..Default::default()
        })
        .unwrap();
    assert_eq!(clamped.local_proxy_port, DEFAULT_LOCAL_PROXY_PORT);

    // Valid custom port persists across ProfileStore reload
    let updated = svc
        .update_preferences(UserPreferences {
            proxy_mode: ProxyMode::LocalProxy,
            local_proxy_routing_mode: LocalProxyRoutingMode::Global,
            local_proxy_port: 10809,
            auto_set_system_proxy: false,
            bypass_local_addresses: false,
            ..Default::default()
        })
        .unwrap();
    assert_eq!(updated.local_proxy_port, 10809);

    let reloaded = ProfileStore::new(dir.path().to_path_buf())
        .unwrap()
        .load_preferences();
    assert_eq!(reloaded.proxy_mode, ProxyMode::LocalProxy);
    assert_eq!(
        reloaded.local_proxy_routing_mode,
        LocalProxyRoutingMode::Global
    );
    assert_eq!(reloaded.local_proxy_port, 10809);
    assert!(!reloaded.auto_set_system_proxy);
    assert!(!reloaded.bypass_local_addresses);
}

#[tokio::test]
async fn cancel_during_tun_authorization_prevents_start() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, rt, id) = setup_service(&dir).await;
    svc.update_preferences(UserPreferences {
        proxy_mode: ProxyMode::Tun,
        ..Default::default()
    })
    .unwrap();
    *rt.start_delay_ms.lock().unwrap() = 150;
    let op = svc.connect(id, 1).await.unwrap();
    tokio::task::yield_now().await;
    assert_eq!(svc.get_snapshot().phase, ConnectionPhase::AwaitingElevation);
    let cancelled = svc.cancel_operation(op).await.unwrap();
    assert_eq!(cancelled.phase, ConnectionPhase::Disconnected);
    assert!(rt.running_session.lock().unwrap().is_none());
}
