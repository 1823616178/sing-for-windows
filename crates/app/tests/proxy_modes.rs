use chengliu_app::{AppConfig, AppService, FakeKernelRuntime};
use chengliu_contract::{
    ConnectionPhase, ErrorCode, LocalProxyRoutingMode, ProxyMode, UserPreferences,
    DEFAULT_LOCAL_PROXY_PORT,
};
use chengliu_storage::ProfileStore;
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
async fn ip_routing_snapshot_tracks_the_session_independently_of_saved_edits() {
    use chengliu_contract::{IpRule, IpTarget};
    let dir = tempfile::tempdir().unwrap();
    let (svc, _, id) = setup_service(&dir).await;
    let mut prefs = svc.get_snapshot().preferences;
    prefs.proxy_mode = ProxyMode::Tun;
    prefs.ip_routing.rules.push(IpRule {
        cidr: "203.0.113.10".into(),
        target: IpTarget::Proxy,
    });
    prefs.ip_routing.fallback = Some(IpTarget::Direct);
    let saved = svc.update_preferences(prefs).unwrap();
    assert_eq!(saved.ip_routing.rules[0].cidr, "203.0.113.10/32");
    svc.connect(id, 1).await.unwrap();
    wait_connected(&svc).await;
    let mut changed = saved.clone();
    changed.ip_routing.rules[0].cidr = "invalid".into();
    assert!(svc.update_preferences(changed.clone()).is_err());
    assert_eq!(svc.get_snapshot().preferences, saved);
    changed.ip_routing = Default::default();
    svc.update_preferences(changed).unwrap();
    let snap = svc.get_snapshot();
    assert_eq!(snap.active_ip_routing, Some(saved.ip_routing));
    assert!(snap.preferences.ip_routing.rules.is_empty());
    assert!(svc
        .disconnect(None)
        .await
        .unwrap()
        .active_ip_routing
        .is_none());
}

#[tokio::test]
async fn app_routing_snapshot_tracks_the_session_independently_of_saved_edits() {
    use chengliu_contract::{AppMatchKind, AppRule, AppRuleTarget, IpTarget};
    let dir = tempfile::tempdir().unwrap();
    let (svc, _, id) = setup_service(&dir).await;
    let mut prefs = svc.get_snapshot().preferences;
    prefs.proxy_mode = ProxyMode::Tun;
    prefs.app_routing.rules.push(AppRule {
        value: "chrome".into(),
        match_kind: AppMatchKind::ProcessName,
        target: AppRuleTarget::Proxy,
        label: Some("Google Chrome".into()),
    });
    prefs.app_routing.fallback = Some(IpTarget::Direct);
    let saved = svc.update_preferences(prefs).unwrap();
    let expected_name = if cfg!(windows) { "chrome.exe" } else { "chrome" };
    assert_eq!(saved.app_routing.rules[0].value, expected_name);

    svc.connect(id, 1).await.unwrap();
    wait_connected(&svc).await;

    let mut bad = saved.clone();
    bad.app_routing.rules[0].value = "sing-box.exe".into();
    assert!(svc.update_preferences(bad).is_err());

    let mut cleared = saved.clone();
    cleared.app_routing = Default::default();
    svc.update_preferences(cleared).unwrap();
    let snap = svc.get_snapshot();
    assert_eq!(snap.active_app_routing, Some(saved.app_routing));
    assert!(snap.preferences.app_routing.rules.is_empty());

    assert!(svc
        .disconnect(None)
        .await
        .unwrap()
        .active_app_routing
        .is_none());

    let discovered = svc.list_windows_apps().await.unwrap();
    assert!(!discovered.is_empty());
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
    let mut legacy = serde_json::to_value(&initial.preferences).unwrap();
    legacy.as_object_mut().unwrap().remove("auto_apply_config");
    let migrated: UserPreferences = serde_json::from_value(legacy).unwrap();
    assert!(migrated.auto_apply_config);
    assert!(!migrated.auto_reconnect);
    assert!(initial.capabilities.supports_local_proxy);

    svc.connect(id, 1).await.unwrap();
    wait_connected(&svc).await;

    let snap = svc.get_snapshot();
    assert_eq!(snap.active_proxy_mode, Some(ProxyMode::LocalProxy));
    assert_eq!(snap.active_routing_mode, Some(LocalProxyRoutingMode::Rule));
    assert_eq!(snap.active_local_proxy_port, Some(DEFAULT_LOCAL_PROXY_PORT));
    assert_eq!(snap.active_bypass_local_addresses, Some(true));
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

    // Live switch Global -> Direct
    let snap = svc
        .set_routing_mode(LocalProxyRoutingMode::Direct)
        .await
        .unwrap();
    assert_eq!(
        snap.active_routing_mode,
        Some(LocalProxyRoutingMode::Direct)
    );
    assert_eq!(
        snap.preferences.local_proxy_routing_mode,
        LocalProxyRoutingMode::Direct
    );
    assert_eq!(
        *rt.current_routing_mode.lock().unwrap(),
        Some(LocalProxyRoutingMode::Direct)
    );

    // Live switch Direct -> Rule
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
    assert_eq!(stopped.active_bypass_local_addresses, None);
    assert!(!stopped.system_proxy_active);
    assert!(stopped.preferences.auto_set_system_proxy);
}

#[tokio::test]
async fn tun_network_change_degrades_and_recovers_live_session() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, rt, id) = setup_service(&dir).await;
    svc.update_preferences(UserPreferences {
        proxy_mode: ProxyMode::Tun,
        ..Default::default()
    })
    .unwrap();
    svc.connect(id, 1).await.unwrap();
    wait_connected(&svc).await;
    *rt.force_network_unhealthy.lock().unwrap() = true;
    timeout(Duration::from_secs(3), async {
        while svc.get_snapshot().phase != ConnectionPhase::ControlApiLost {
            sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    assert!(svc
        .get_snapshot()
        .logs
        .iter()
        .any(|entry| entry.message.contains("全局网卡（TUN）、路由或 DNS")));
    *rt.force_network_unhealthy.lock().unwrap() = false;
    wait_connected(&svc).await;
    svc.disconnect(None).await.unwrap();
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
async fn portal_gateway_preferences_preserve_only_valid_origins() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, _rt, _id) = setup_service(&dir).await;
    let store = ProfileStore::new(dir.path().to_path_buf()).unwrap();
    let save = |base: &str| {
        svc.update_preferences(UserPreferences {
            portal_base_url: Some(base.into()),
            ..Default::default()
        })
    };
    save("https://Panel.example.test:8443/portal/").unwrap();
    for invalid in [
        "https://user:pass@example.test",
        "https://example.test/?token=secret",
        "http://example.test:0",
        "file:///portal",
    ] {
        assert!(save(invalid).is_err());
    }
    assert_eq!(
        store.load_preferences().portal_base_url.as_deref(),
        Some("https://panel.example.test:8443")
    );
    svc.update_preferences(UserPreferences::default()).unwrap();
    assert_eq!(store.load_preferences().portal_base_url, None);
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
            auto_apply_config: false,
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
    assert!(!reloaded.auto_apply_config);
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
    if cfg!(windows) {
        assert_eq!(svc.get_snapshot().phase, ConnectionPhase::AwaitingElevation);
    } else {
        assert!(matches!(
            svc.get_snapshot().phase,
            ConnectionPhase::Preparing | ConnectionPhase::Starting
        ));
    }
    let cancelled = svc.cancel_operation(op).await.unwrap();
    assert_eq!(cancelled.phase, ConnectionPhase::Disconnected);
    assert!(cancelled.startup_diagnostics.is_empty());
    assert!(rt.running_session.lock().unwrap().is_none());
}

#[tokio::test]
async fn missing_config_records_preflight_failure_before_helper_start() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, rt, id) = setup_service(&dir).await;
    let store = ProfileStore::new(dir.path().into()).unwrap();
    store.delete_profile_files(&id);
    let err = svc.connect(id.clone(), 1).await.unwrap_err();
    assert_eq!(err.code, ErrorCode::ProfileNotFound);
    assert!(rt.running_session.lock().unwrap().is_none());
    let snap = svc.get_snapshot();
    assert_eq!(snap.phase, ConnectionPhase::Failed);
    assert_eq!(snap.last_error, Some(err));
    assert!(snap.operation_id.is_none());
    assert_eq!(snap.startup_diagnostics, &snap.logs[..1]);
    let msg = &snap.logs[0].message;
    assert!(msg.contains("本地代理启动失败"));
    assert!(msg.contains("重新导入或同步配置"));
    assert!(!msg.contains(&id));
    assert_eq!(store.load_startup_failures().len(), 1);
}

#[tokio::test]
async fn failed_start_restores_only_typed_diagnostics_and_clears_history() {
    use chengliu_contract::{
        AppError, ErrorStage, HelperResponse, ProbeIssue, ReadinessReport, ReadinessStep,
    };
    let dir = tempfile::tempdir().unwrap();
    let (svc, rt, id) = setup_service(&dir).await;
    svc.update_preferences(UserPreferences {
        proxy_mode: ProxyMode::Tun,
        ..Default::default()
    })
    .unwrap();
    let error = AppError::new(
        ErrorCode::ReadinessTimeout,
        ErrorStage::Readiness,
        "sensitive-node https://private.invalid/?token=test-secret",
    )
    .with_readiness(ReadinessReport {
        step: ReadinessStep::Selector(ProbeIssue::Http(403)),
        slow_task: Some(chengliu_contract::SlowStartupTask::TunOpen),
        elapsed_ms: 20150,
        attempts: 9,
        port_ready_ms: Some(240),
        api_ready_ms: None,
        exited: false,
        exit_code: None,
        warnings: 1,
        errors: 2,
        error_kinds: vec![chengliu_contract::KernelErrorKind::TunDriverOrAdapter],
        recent_log_lines: Vec::new(),
        dropped_log_lines: 0,
    });
    let wire = serde_json::to_vec(&HelperResponse::Error { error }).unwrap();
    let HelperResponse::Error { error } = serde_json::from_slice(&wire).unwrap() else {
        unreachable!()
    };
    *rt.fail_start.lock().unwrap() = Some(error);
    svc.connect(id, 1).await.unwrap();
    let path = dir.path().join("startup-failures.json");
    timeout(Duration::from_secs(3), async {
        while !path.exists() {
            sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let stored = std::fs::read_to_string(&path).unwrap();
    let live = svc.export_sanitized_logs();
    let reopen = || {
        AppService::new(
            ProfileStore::new(dir.path().to_path_buf()).unwrap(),
            Arc::new(FakeKernelRuntime::new()),
            AppConfig::default(),
        )
        .unwrap()
    };
    let restored = reopen();
    let diagnostics = restored.get_snapshot().startup_diagnostics;
    assert_eq!(diagnostics.len(), 1);
    assert_eq!(
        diagnostics[0].message,
        svc.get_snapshot().startup_diagnostics[0].message
    );
    let history = restored.export_sanitized_logs();
    for text in [&stored, &live, &history] {
        for secret in ["sensitive-node", "private.invalid", "test-secret"] {
            assert!(!text.contains(secret));
        }
    }
    for text in [&live, &history] {
        for part in [
            "TUN 启动失败",
            "/proxies HTTP 403",
            "打开或配置 TUN 虚拟网卡",
            "20150 ms",
            "9 次",
            "240 ms",
            "Wintun 虚拟网卡初始化失败",
            "2 条错误",
        ] {
            assert!(text.contains(part), "{part} missing from {text}");
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        let locked = std::fs::OpenOptions::new()
            .read(true)
            .share_mode(1)
            .open(&path)
            .unwrap();
        let before = restored.get_snapshot();
        assert_eq!(restored.clear_logs().unwrap_err().code, ErrorCode::Storage);
        assert_eq!(restored.get_snapshot(), before);
        drop(locked);
    }
    let cleared = restored.clear_logs().unwrap();
    assert!(cleared.logs.is_empty() && cleared.startup_diagnostics.is_empty());
    assert!(!path.exists());
    assert!(!reopen()
        .export_sanitized_logs()
        .contains("ReadinessTimeout"));
}

#[test]
fn diagnostic_history_is_bounded_and_tolerates_invalid_data() {
    use chengliu_contract::{ErrorStage, StartupFailure, MAX_STARTUP_FAILURES};
    let dir = tempfile::tempdir().unwrap();
    let store = ProfileStore::new(dir.path().to_path_buf()).unwrap();
    let rows: Vec<_> = (1..=30)
        .rev()
        .map(|timestamp_ms| StartupFailure {
            timestamp_ms,
            mode: ProxyMode::Tun,
            stage: ErrorStage::Readiness,
            code: ErrorCode::ReadinessTimeout,
            report: None,
        })
        .collect();
    store.save_startup_failures(&rows).unwrap();
    assert_eq!(store.load_startup_failures(), &rows[..MAX_STARTUP_FAILURES]);
    std::fs::write(dir.path().join("startup-failures.json"), b"broken").unwrap();
    assert!(store.load_startup_failures().is_empty());
}

#[tokio::test]
async fn failed_tun_start_preserves_residual_categories_and_cancelled_recovery_emits_snapshot() {
    use chengliu_contract::{AppError, AppEvent, ErrorStage, RecoveryItem};
    let dir = tempfile::tempdir().unwrap();
    let (svc, rt, id) = setup_service(&dir).await;
    svc.update_preferences(UserPreferences {
        proxy_mode: ProxyMode::Tun,
        ..Default::default()
    })
    .unwrap();

    // 1. Startup failure carrying real TUN residual items must surface them directly.
    *rt.fail_start.lock().unwrap() = Some(
        AppError::new(ErrorCode::RecoveryPending, ErrorStage::Recovery, "残留未清理")
            .with_residuals(vec![RecoveryItem {
                category: "dns".into(),
                identifier: "nrpt:sing-box-1".into(),
                description: "检测到残留的 Windows NRPT 隧道 DNS 策略规则".into(),
                owned_by_session: true,
                modified_externally: false,
            }]),
    );
    svc.connect(id.clone(), 1).await.unwrap();
    timeout(Duration::from_secs(3), async {
        while svc.get_snapshot().phase != ConnectionPhase::RecoveryPending {
            sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    let snap = svc.get_snapshot();
    assert_eq!(snap.recovery_items.len(), 1);
    assert_eq!(snap.recovery_items[0].category, "dns");
    assert_eq!(snap.recovery_items[0].identifier, "nrpt:sing-box-1");

    // Clear recovery to test cancelled-start late error snapshot notification.
    svc.recheck_recovery().await.unwrap();
    assert_eq!(svc.get_snapshot().phase, ConnectionPhase::Disconnected);

    // 2. Cancelled TUN start whose late error indicates RecoveryPending MUST emit Snapshot event.
    let mut rx = svc.subscribe_events();
    *rt.start_delay_ms.lock().unwrap() = 120;
    *rt.fail_start.lock().unwrap() = Some(AppError::new(
        ErrorCode::IpcDisconnected,
        ErrorStage::Privilege,
        "helper dropped",
    ));
    let op = svc.connect(id, 1).await.unwrap();
    tokio::task::yield_now().await;
    svc.cancel_operation(op).await.unwrap();

    let saw_recovery_event = timeout(Duration::from_secs(3), async {
        loop {
            if let Ok(AppEvent::Snapshot { snapshot, .. }) = rx.recv().await {
                if snapshot.phase == ConnectionPhase::RecoveryPending {
                    return snapshot;
                }
            }
        }
    })
    .await
    .expect("cancelled failed start must emit RecoveryPending snapshot");
    assert_eq!(saw_recovery_event.recovery_items[0].category, "tun_ledger");
}
