use chengliu_app::{AppConfig, AppService, FakeKernelRuntime};
use chengliu_contract::{
    ConnectionPhase, ProxyMode, RecoveryItem, UpdateCheckStatus, UserPreferences,
};
use chengliu_windows_runtime::ProfileStore;
use serde_json::json;
use std::sync::Arc;
use tempfile::TempDir;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;

const TOKEN: &str = "sbm_ut_0123456789abcdefghijklmnopqrstuvwxyzABCDEFG";
const CHECK: &str = "GET /api/v1/portal/status HTTP/1.1";
const LOGIN: &str = "POST /api/v1/portal/login HTTP/1.1";
const ME: &str = "GET /api/v1/portal/me HTTP/1.1";
const NODES: &str = "GET /api/v1/portal/nodes HTTP/1.1";
const CONFIG: &str = "GET /api/v1/portal/config?format=windows-tun&protocols=tuic,vless,hysteria2 HTTP/1.1";
const LOGOUT: &str = "POST /api/v1/portal/logout HTTP/1.1";
const STATUS: &str = r#"{"enabled":true,"auth_modes":["bearer"],"config_formats":["windows-tun"]}"#;
const VALID: &str = include_str!("../../../tests/fixtures/valid_minimal.json");

fn login_reply() -> String {
    json!({
        "authenticated": true,
        "auth_mode": "bearer",
        "user_name": "alice",
        "access_token": TOKEN,
        "expires_ts": chrono::Utc::now().timestamp() + 3600
    })
    .to_string()
}

fn account_reply() -> String {
    json!({
        "user_name": "alice",
        "display_name": "Alice",
        "limit_bytes": "100",
        "used_bytes": "10",
        "remaining_bytes": "90",
        "expires_ts": null,
        "period_end_ts": null,
        "config_ready": true,
        "config_blocked_reason": null
    })
    .to_string()
}

fn node_reply() -> String {
    json!({
        "config_ready": true,
        "config_blocked_reason": null,
        "items": [{
            "server_id": "hk",
            "server_name": "HK",
            "inbound_tag": "i",
            "protocol": "tuic",
            "enabled": true,
            "status": "applied"
        }]
    })
    .to_string()
}

async fn mock(script: Vec<(&'static str, u16, String)>) -> (String, tokio::task::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let task = tokio::spawn(async move {
        for (expected, status, body) in script {
            let (socket, _) = listener.accept().await.unwrap();
            let mut stream = BufReader::new(socket);
            let mut line = String::new();
            stream.read_line(&mut line).await.unwrap();
            assert!(
                line.starts_with(expected),
                "unexpected request: {line:?} (expected {expected:?})"
            );
            let mut size = 0usize;
            loop {
                line.clear();
                stream.read_line(&mut line).await.unwrap();
                if line.trim().is_empty() {
                    break;
                }
                if let Some((k, v)) = line.split_once(':') {
                    if k.eq_ignore_ascii_case("content-length") {
                        size = v.trim().parse().unwrap_or(0);
                    }
                }
            }
            if size > 0 {
                let mut payload = vec![0u8; size];
                stream.read_exact(&mut payload).await.unwrap();
            }
            let head = format!(
                "HTTP/1.1 {status} OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            stream.write_all(head.as_bytes()).await.unwrap();
            stream.write_all(body.as_bytes()).await.unwrap();
        }
    });
    (origin, task)
}

fn make_service(dir: &TempDir, runtime: Arc<FakeKernelRuntime>) -> Arc<AppService> {
    AppService::new(
        ProfileStore::new(dir.path().to_path_buf()).unwrap(),
        runtime,
        AppConfig {
            allow_loopback_urls_for_tests: true,
            test_no_tun: true,
            assume_core_ready_for_tests: true,
            ..AppConfig::default()
        },
    )
    .unwrap()
}

#[tokio::test]
async fn clear_all_data_disconnects_revokes_portal_wipes_all_storage_and_resets_prefs() {
    let (base, server) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
        ("POST /api/v1/portal/token/refresh HTTP/1.1", 200, login_reply()),
        (ME, 200, account_reply()),
        (LOGOUT, 200, r#"{"ok":true}"#.into()),
    ])
    .await;

    let dir = tempfile::tempdir().unwrap();
    let runtime = Arc::new(FakeKernelRuntime::new());
    let svc = make_service(&dir, Arc::clone(&runtime));

    // 1. Login to SBM portal and commit profile.
    let preview = svc
        .preview_portal_login(base, "alice".into(), " test ".into(), None)
        .await
        .unwrap();
    let staged = svc
        .stage_rules(preview.preview_id, preview.raw_sha256, false)
        .await
        .unwrap();
    let portal_prof = svc
        .commit_profile(staged.staged_id, "SBM 账号".into(), None, true)
        .unwrap();

    // 2. Also import a local JSON profile.
    let local_src = dir.path().join("external-source.json");
    std::fs::write(&local_src, VALID).unwrap();
    let local_prev = svc
        .preview_import_file(local_src.to_string_lossy().into_owned(), Some("本地配置".into()))
        .unwrap();
    let local_staged = svc
        .stage_rules(local_prev.preview_id, local_prev.raw_sha256, false)
        .await
        .unwrap();
    let local_prof = svc
        .commit_profile(local_staged.staged_id, "本地配置".into(), None, false)
        .unwrap();

    // 3. Customize preferences, create caches, staged rules, update cache, core files, startup failure.
    svc.update_preferences(UserPreferences {
        high_contrast: true,
        sidebar_width: 320.0,
        close_to_tray: false,
        proxy_mode: ProxyMode::Tun,
        local_proxy_port: 7890,
        ..UserPreferences::default()
    })
    .unwrap();
    let store = ProfileStore::new(dir.path().to_path_buf()).unwrap();
    let (_, rule_file) = store.store_staged_rule(b"fake-rule").unwrap();
    let update_msi = store.updates_dir().join("Chengliu-0.3.8-x64.msi");
    std::fs::create_dir_all(update_msi.parent().unwrap()).unwrap();
    std::fs::write(&update_msi, b"msi").unwrap();
    let cache_db = dir
        .path()
        .join("caches")
        .join(format!("{}-r1", local_prof.id))
        .join("cache.db");
    std::fs::create_dir_all(cache_db.parent().unwrap()).unwrap();
    std::fs::write(&cache_db, b"cache").unwrap();
    std::fs::write(dir.path().join("startup-failures.json"), b"[]").unwrap();
    let core_exe = store
        .cores_dir()
        .join("sing-box-1.14.9-windows-amd64")
        .join("sing-box.exe");
    std::fs::create_dir_all(core_exe.parent().unwrap()).unwrap();
    std::fs::write(&core_exe, b"exe").unwrap();
    let core_zip = store.core_zip_staging_path("sing-box-1.14.9-windows-amd64.zip");
    std::fs::create_dir_all(core_zip.parent().unwrap()).unwrap();
    std::fs::write(&core_zip, b"zip").unwrap();

    // 4. Connect active session so clear_all_data must stop it first.
    svc.connect(portal_prof.id.clone(), 1).await.unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(60)).await;
    assert_eq!(svc.get_snapshot().phase, ConnectionPhase::Connected);
    let seq_before = svc.get_snapshot().seq;

    // 5. Clear all data (keeping verified core).
    let res = svc.clear_all_data(false).await.unwrap();
    assert!(res.had_portal_session);
    assert!(res.portal_revoked);
    assert!(res.snapshot.seq > seq_before);
    assert_eq!(res.snapshot.phase, ConnectionPhase::MissingProfile);
    assert!(res.snapshot.session_id.is_none());
    assert!(res.snapshot.operation_id.is_none());
    assert!(res.snapshot.profiles.is_empty());
    assert!(res.snapshot.active_profile_id.is_none());
    assert!(res.snapshot.portal_profile_id.is_none());
    assert!(res.snapshot.logs.is_empty());
    assert!(res.snapshot.startup_diagnostics.is_empty());
    assert!(res.snapshot.last_error.is_none());
    assert_eq!(res.snapshot.preferences, UserPreferences::default());
    assert_eq!(res.snapshot.app_update.status, UpdateCheckStatus::Idle);
    assert!(runtime.running_session.lock().unwrap().is_none());

    // 6. Verify disk state: all user data/caches gone, core & external file intact.
    assert!(!dir.path().join("index.json").exists());
    assert!(!dir.path().join("preferences.json").exists());
    assert!(!dir.path().join("startup-failures.json").exists());
    assert!(!dir.path().join("profiles").exists());
    assert!(!dir.path().join("caches").exists());
    assert!(!rule_file.exists());
    assert!(!update_msi.exists());
    assert!(core_exe.exists());
    assert!(core_zip.exists());
    assert!(local_src.exists());

    // 7. Re-initializing from disk produces clean default state.
    drop(svc);
    let reloaded = make_service(&dir, Arc::new(FakeKernelRuntime::new()));
    let snap = reloaded.get_snapshot();
    assert!(snap.profiles.is_empty());
    assert!(snap.portal_profile_id.is_none());
    assert_eq!(snap.preferences, UserPreferences::default());
    assert!(snap.startup_diagnostics.is_empty());

    server.await.unwrap();
}

#[tokio::test]
async fn clear_all_data_with_clear_core_removes_core_and_enters_missing_core() {
    let dir = tempfile::tempdir().unwrap();
    let store = ProfileStore::new(dir.path().to_path_buf()).unwrap();
    let core_exe = store
        .cores_dir()
        .join("sing-box-1.14.9-windows-amd64")
        .join("sing-box.exe");
    std::fs::create_dir_all(core_exe.parent().unwrap()).unwrap();
    std::fs::write(&core_exe, b"exe").unwrap();
    let core_zip = store.core_zip_staging_path("sing-box-1.14.9-windows-amd64.zip");
    std::fs::create_dir_all(core_zip.parent().unwrap()).unwrap();
    std::fs::write(&core_zip, b"zip").unwrap();

    let svc = make_service(&dir, Arc::new(FakeKernelRuntime::new()));
    let res = svc.clear_all_data(true).await.unwrap();

    assert!(!res.had_portal_session);
    assert!(res.portal_revoked);
    assert!(!res.snapshot.core.installed);
    assert!(!res.snapshot.core.verified);
    assert_eq!(res.snapshot.phase, ConnectionPhase::MissingCore);
    assert!(!store.cores_dir().exists());
    assert!(!store.staging_dir().exists());
}

#[tokio::test]
async fn clear_all_data_reports_unrevoked_portal_and_preserves_recovery_ledger() {
    let (base, server) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
        ("POST /api/v1/portal/token/refresh HTTP/1.1", 200, login_reply()),
        (ME, 200, account_reply()),
        (LOGOUT, 503, "{}".into()),
    ])
    .await;

    let dir = tempfile::tempdir().unwrap();
    let runtime = Arc::new(FakeKernelRuntime::new());
    *runtime.residual_on_stop.lock().unwrap() = vec![RecoveryItem {
        category: "system_proxy".into(),
        identifier: "127.0.0.1:3067".into(),
        description: "残留代理".into(),
        owned_by_session: true,
        modified_externally: false,
    }];
    let svc = make_service(&dir, Arc::clone(&runtime));

    let preview = svc
        .preview_portal_login(base, "alice".into(), " test ".into(), None)
        .await
        .unwrap();
    let staged = svc
        .stage_rules(preview.preview_id, preview.raw_sha256, false)
        .await
        .unwrap();
    let prof = svc
        .commit_profile(staged.staged_id, "SBM".into(), None, true)
        .unwrap();
    svc.connect(prof.id, 1).await.unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(60)).await;

    let ledger = dir.path().join("recovery.json");
    let session_dir = dir.path().join("sessions").join("ses-active");
    std::fs::create_dir_all(&session_dir).unwrap();
    std::fs::write(&ledger, b"{}").unwrap();

    let res = svc.clear_all_data(false).await.unwrap();
    assert!(res.had_portal_session);
    assert!(!res.portal_revoked);
    assert!(res.snapshot.profiles.is_empty());
    assert!(res.snapshot.portal_profile_id.is_none());
    assert_eq!(res.snapshot.phase, ConnectionPhase::RecoveryPending);
    assert_eq!(res.snapshot.recovery_items.len(), 1);
    assert!(ledger.exists());
    assert!(session_dir.exists());

    server.await.unwrap();
}
