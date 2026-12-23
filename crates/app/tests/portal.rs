use chengliu_app::{AppConfig, AppService, FakeKernelRuntime};
use chengliu_contract::{ErrorCode, ProfileSourceKind};
use chengliu_storage::ProfileStore;
use serde_json::json;
use std::sync::Arc;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;
use tokio::task::JoinHandle;

const VALID: &str = include_str!("../../../tests/fixtures/valid_minimal.json");
const TOKEN: &str = "sbm_ut_1234567890123456789012345678901234567890123";
const STATUS: &str =
    r#"{"enabled":true,"auth_modes":["cookie","bearer"],"config_formats":["mixed","windows-tun"]}"#;
const ME: &str = "GET /api/v1/portal/me HTTP/1.1";
const NODES: &str = "GET /api/v1/portal/nodes HTTP/1.1";
fn account_reply() -> String {
    json!({"user_name":"alice","display_name":"","limit_bytes":"0","used_bytes":"123","config_ready":true}).to_string()
}
fn node_reply() -> String {
    json!({"items":[{"server_id":"hk","server_name":"HK","inbound_tag":"in","protocol":"tuic","enabled":true,"status":"applied","outbound_tag":"hk1"}]}).to_string()
}
const CONFIG: &str =
    "GET /api/v1/portal/config?format=windows-tun&protocols=tuic,vless,hysteria2 HTTP/1.1";

fn service_with(dir: &tempfile::TempDir, allow_loopback: bool) -> Arc<AppService> {
    AppService::new(
        ProfileStore::new(dir.path().to_owned()).unwrap(),
        Arc::new(FakeKernelRuntime::new()),
        AppConfig {
            allow_loopback_urls_for_tests: allow_loopback,
            test_no_tun: true,
            assume_core_ready_for_tests: true,
            ..Default::default()
        },
    )
    .unwrap()
}

fn service(dir: &tempfile::TempDir) -> Arc<AppService> {
    service_with(dir, true)
}

fn login_reply() -> String {
    json!({"authenticated":true,"user_name":"alice","auth_mode":"bearer","access_token":TOKEN,"expires_ts":4102444800_i64}).to_string()
}

// Scripted local HTTP server. Verify every request, including absence of credentials on status.
async fn mock(script: Vec<(&'static str, u16, String)>) -> (String, JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let task = tokio::spawn(async move {
        let mut bearer = TOKEN.to_owned();
        for (expected, status, body) in script {
            let (socket, _) = listener.accept().await.unwrap();
            let mut stream = BufReader::new(socket);
            let mut line = String::new();
            stream.read_line(&mut line).await.unwrap();
            if expected.ends_with("/statistics") {
                assert!(
                    line.starts_with("GET /api/v1/portal/statistics?from=")
                        && line.contains("&to=")
                );
            } else if expected.ends_with("/traffic") {
                assert!(
                    line.starts_with("GET /api/v1/portal/traffic?from=")
                        && line.ends_with("&step=86400 HTTP/1.1\r\n")
                );
            } else {
                assert_eq!(line.trim(), expected);
            }
            let mut size = 0;
            let mut auth = None;
            let mut etag = None;
            let mut cache_control = None;
            loop {
                line.clear();
                assert_ne!(stream.read_line(&mut line).await.unwrap(), 0);
                if line.trim().is_empty() {
                    break;
                }
                let (name, value) = line.split_once(':').unwrap();
                match name.to_ascii_lowercase().as_str() {
                    "content-length" => size = value.trim().parse().unwrap(),
                    "if-none-match" => etag = Some(value.trim().to_owned()),
                    "authorization" => auth = Some(value.trim().to_owned()),
                    "cache-control" => cache_control = Some(value.trim().to_owned()),
                    "origin" | "cookie" => panic!("unexpected browser credentials"),
                    _ => (),
                }
            }
            if status == 304 {
                use sha2::{Digest, Sha256};
                assert_eq!(
                    etag,
                    Some(format!("\"{:x}\"", Sha256::digest(VALID.as_bytes())))
                );
            }
            let mut bytes = vec![0; size];
            stream.read_exact(&mut bytes).await.unwrap();
            if expected.starts_with("PUT ")
                || expected.starts_with("POST /api/v1/portal/config-link")
            {
                assert_eq!(auth.as_deref(), Some(format!("Bearer {bearer}").as_str()));
                let posted: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
                if expected.contains("/dns-whitelist ") {
                    assert_eq!(
                        posted,
                        json!({
                            "revision":"0", "domains":["office.example"], "ip_cidrs":["192.0.2.5/32"]
                        })
                    );
                } else if expected.contains("/profile ") {
                    assert_eq!(posted, json!({"display_name":"测试"}));
                } else if expected.contains("/password ") {
                    assert_eq!(
                        posted,
                        json!({"old_password":"old","new_password":"example.123"})
                    );
                } else {
                    assert_eq!(posted["ttl_seconds"], 604800);
                    assert_eq!(posted["max_access_count"], 5);
                    assert_eq!(posted["format"], "windows-tun");
                }
            } else if expected.contains("/login ") {
                assert!(auth.is_none());
                let posted: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
                assert_eq!(posted["name"], "alice");
                assert_eq!(posted["password"], " test ");
                assert_eq!(posted["auth_mode"], "bearer");
                assert!(!posted["device_name"].as_str().unwrap().is_empty());
            } else if expected.contains("/invitation ")
                || expected.contains("/announcements/public ")
            {
                assert!(auth.is_none());
                assert!(bytes.is_empty());
                assert_eq!(cache_control.as_deref(), Some("no-store"));
            } else if expected.contains("/register ") {
                assert!(auth.is_none());
                let posted: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
                assert_eq!(
                    posted,
                    json!({"name":"alice","password":" example9! ","display_name":"Alice","invite":"join-me"})
                );
            } else if expected.contains("/status ")
                || expected.starts_with("GET /api/v1/portal/sub/")
            {
                assert!(auth.is_none());
            } else {
                assert_eq!(auth.unwrap(), format!("Bearer {bearer}"));
                if expected.contains("/token/refresh ") && status == 200 {
                    bearer = serde_json::from_str::<serde_json::Value>(&body).unwrap()
                        ["access_token"]
                        .as_str()
                        .unwrap()
                        .to_string();
                }
                if expected.starts_with("POST /api/v1/portal/rotate ") {
                    assert_eq!(
                        serde_json::from_slice::<serde_json::Value>(&bytes).unwrap(),
                        json!({"password":" synthetic "})
                    );
                }
                if expected.starts_with("POST /api/v1/portal/devices ") {
                    assert_eq!(
                        serde_json::from_slice::<serde_json::Value>(&bytes).unwrap(),
                        json!({"id":"other"})
                    );
                }
            }
            let body = body.replace(
                "{CENTER}",
                &format!("http://{}", stream.get_ref().local_addr().unwrap()),
            );
            let mime = if body.starts_with("data:") {
                "text/event-stream; charset=utf-8"
            } else {
                "application/json"
            };
            let reply = format!("HTTP/1.1 {status} OK\r\nRetry-After: 300\r\nLocation: /redirected\r\nContent-Type: {mime}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",body.len());
            stream.write_all(reply.as_bytes()).await.unwrap();
        }
    });
    (origin, task)
}

#[tokio::test]
async fn sync_keeps_secrets_in_rust_and_only_saves_validated_outbounds_after_consent() {
    let account = json!({
        "user_name":"alice", "display_name":"Alice", "groups":["Work"], "limit_bytes":"0",
        "used_bytes":"18446744073709551616", "remaining_bytes":null,
        "expires_ts":null, "period_end_ts":2000000000, "access_token":TOKEN
    });
    let nodes = json!({"items":[{"server_name":"Hong Kong","server_id":"hk", "inbound_tag":"in",
        "protocol":"tuic","status":"applied","enabled":true,"endpoint":{"server":TOKEN}}]});
    let changed = VALID.replace("192.0.2.1", "192.0.2.55");
    let (base, server) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
        ("GET /api/v1/portal/me HTTP/1.1", 200, account.to_string()),
        ("GET /api/v1/portal/nodes HTTP/1.1", 200, nodes.to_string()),
        (CONFIG, 304, String::new()),
        (CONFIG, 200, changed.clone()),
        (CONFIG, 200, VALID.replace("ChengliuTest", "NewTun")),
        (CONFIG, 200, changed),
        (CONFIG, 401, "{}".into()),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    let preview = svc
        .preview_portal_login(base, "alice".into(), " test ".into(), None)
        .await
        .unwrap();
    let staged = svc
        .stage_rules(preview.preview_id, preview.raw_sha256, false)
        .await
        .unwrap();
    let profile = svc
        .commit_profile(staged.staged_id, "Desktop".into(), None, true)
        .unwrap();
    let id = &profile.id;
    let overview = svc.portal_overview(id).await.unwrap();
    assert_eq!(overview.account.groups, ["Work"]);
    assert_eq!(overview.nodes[0].server_id, "hk");
    assert!(!serde_json::to_string(&overview).unwrap().contains(TOKEN));
    let sync = async |rev| {
        serde_json::to_value(svc.sync_portal_config(id, rev).await.unwrap()).unwrap()["status"]
            .clone()
    };
    assert_eq!(sync(1).await, "unchanged");
    assert_eq!(sync(1).await, "review");
    svc.update_preferences(chengliu_contract::UserPreferences {
        portal_auto_save: true,
        ..Default::default()
    })
    .unwrap();
    assert_eq!(sync(1).await, "review");
    assert_eq!(svc.get_snapshot().profiles[0].revision, 1);
    assert_eq!(sync(1).await, "saved");
    assert_eq!(svc.get_snapshot().profiles[0].revision, 2);
    assert!(svc.sync_portal_config(id, 1).await.is_err());
    assert_eq!(
        svc.sync_portal_config(id, 2).await.unwrap_err().code,
        ErrorCode::PortalSessionExpired
    );
    assert_eq!(svc.get_snapshot().profiles[0].revision, 2);
    server.await.unwrap();
}

#[tokio::test]
async fn invitations_are_public_uncached_and_handle_empty_inventory_and_limits() {
    const GET: &str = "GET /api/v1/portal/invitation HTTP/1.1";
    let (base, task) = mock(vec![
        (GET, 200, json!({"invite":"first-code"}).to_string()),
        (GET, 200, json!({"invite":"x".repeat(128)}).to_string()),
        (GET, 403, "{}".into()),
        (GET, 404, "{}".into()),
        (GET, 429, "{}".into()),
        (GET, 200, json!({"invite":"  "}).to_string()),
        (GET, 200, json!({"invite":"x".repeat(129)}).to_string()),
        (GET, 200, "{}".into()),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    assert_eq!(
        svc.portal_invitation(&base).await.unwrap().invite,
        "first-code"
    );
    assert_eq!(
        svc.portal_invitation(&base).await.unwrap().invite.len(),
        128
    );
    for expected in [
        "尚未开启",
        "暂无可用邀请码",
        "300 秒",
        "格式异常",
        "格式异常",
        "格式异常",
    ] {
        let err = svc.portal_invitation(&base).await.err().unwrap();
        assert!(err.user_message.contains(expected), "{}", err.user_message);
    }
    task.await.unwrap();
}

#[tokio::test]
async fn invited_registration_and_pending_review() {
    const REGISTER: &str = "POST /api/v1/portal/register HTTP/1.1";
    let (base, task) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (REGISTER, 403, "{}".into()),
        (CHECK, 200, STATUS.into()),
        (REGISTER, 200, json!({"ok":true,"pending":true}).to_string()),
        (CHECK, 200, STATUS.into()),
        (REGISTER, 200, json!({"ok":true}).to_string()),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    let register = || svc.portal_register(&base, "alice", " example9! ", "Alice", " join-me ");
    let err = register().await.err().unwrap();
    assert_eq!(err.field_path.as_deref(), Some("invite"));
    assert!(err.user_message.contains("重新获取"));
    assert!(register().await.unwrap().pending);
    assert!(!register().await.unwrap().pending);
    task.await.unwrap();
}

#[tokio::test]
async fn quota_stops_only_on_explicit_denial_and_survives_restart_until_restored() {
    let metered = json!({"user_name":"alice","display_name":"","limit_bytes":"100",
        "used_bytes":"100","remaining_bytes":"0","config_ready":true});
    let mut denied = metered.clone();
    denied["effective_reason"] = json!("quota");
    let mut blocked = metered.clone();
    blocked["config_blocked_reason"] = json!("quota");
    let (base, task) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
        (ME, 200, metered.to_string()),
        (ME, 503, "{}".into()),
        (ME, 200, denied.to_string()),
        (NODES, 503, "{}".into()),
        (ME, 503, "{}".into()),
        (ME, 200, blocked.to_string()),
        (ME, 200, account_reply()),
        (
            NODES,
            200,
            json!({"config_blocked_reason":"quota","items":[]}).to_string(),
        ),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    let preview = svc
        .preview_portal_login(base, "alice".into(), " test ".into(), None)
        .await
        .unwrap();
    let staged = svc
        .stage_rules(preview.preview_id, preview.raw_sha256, false)
        .await
        .unwrap();
    let id = svc
        .commit_profile(staged.staged_id, "Portal".into(), None, true)
        .unwrap()
        .id;
    svc.connect(id.clone(), 1).await.unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(3), async {
        while !svc.get_snapshot().system_proxy_active {
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    assert!(svc.portal_readiness(&id).await.is_err());
    assert!(svc.get_snapshot().system_proxy_active);
    // /me takes effect even when /nodes fails.
    let account = svc.portal_readiness(&id).await.unwrap().account;
    assert_eq!(account.config_blocked_reason.as_deref(), Some("quota"));
    let snap = svc.get_snapshot();
    assert!(!snap.system_proxy_active && snap.session_id.is_none());
    assert_eq!(snap.portal_profile_id.as_ref(), Some(&id));
    drop(svc);
    let svc = service(&dir);
    for _ in 0..3 {
        let err = svc.connect(id.clone(), 1).await.unwrap_err();
        assert!(err.user_message.contains("流量已用完"));
        assert!(svc.get_snapshot().session_id.is_none());
    }
    svc.connect(id, 1).await.unwrap();
    svc.disconnect(None).await.unwrap();
    task.await.unwrap();
}

#[tokio::test]
async fn account_restrictions_survive_incomplete_recovery_and_signed_out_profiles_cannot_connect() {
    let mut denied: serde_json::Value = serde_json::from_str(&account_reply()).unwrap();
    denied["effective_reason"] = json!("expired");
    let (base, task) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
        (ME, 200, denied.to_string()),
        (ME, 200, account_reply()),
        (NODES, 200, json!({"items":[]}).to_string()),
        (ME, 200, account_reply()),
        (
            NODES,
            200,
            json!({"config_blocked_reason":"disabled","items":[]}).to_string(),
        ),
        (ME, 503, "{}".into()),
        (ME, 401, "{}".into()),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    let preview = svc
        .preview_portal_login(base, "alice".into(), " test ".into(), None)
        .await
        .unwrap();
    let staged = svc
        .stage_rules(preview.preview_id, preview.raw_sha256, false)
        .await
        .unwrap();
    let id = svc
        .commit_profile(staged.staged_id, "Portal".into(), None, true)
        .unwrap()
        .id;
    for reason in ["到期", "到期", "停用", "停用"] {
        let err = svc.connect(id.clone(), 1).await.unwrap_err();
        assert!(err.user_message.contains(reason), "{}", err.user_message);
        assert!(svc.get_snapshot().session_id.is_none());
    }
    assert!(svc.connect(id.clone(), 1).await.is_err());
    assert!(svc.get_snapshot().portal_profile_id.is_none());
    assert!(svc.connect(id, 1).await.is_err());
    task.await.unwrap();
}

#[tokio::test]
async fn renewal_devices_traffic_and_logout_survive_restart() {
    const DEVICES: &str = "GET /api/v1/portal/devices HTTP/1.1";
    let other = json!({"id":"other","current":false,"name":"Other","last":123,"expires":999});
    let current = json!({"id":"self","current":true,"name":"Windows","last":123,"expires":999});
    let list = json!([current, other]).to_string();
    let mut near: serde_json::Value = serde_json::from_str(&login_reply()).unwrap();
    near["expires_ts"] = json!(chrono::Utc::now().timestamp() + 3600);
    let history = json!({"effective_from":1,"effective_to":200000,"points":[{"t":1,"up":"3","down":"7"}],"summary":{"total":"10","up":"3","down":"7"},"by_server":[{"server_name":"HK","up":"3","down":"7"}]});
    let new_token = format!("sbm_ut_{}", "z".repeat(43));
    let (base, task) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, near.to_string()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
        (
            "POST /api/v1/portal/token/refresh HTTP/1.1",
            200,
            login_reply().replace(TOKEN, &new_token),
        ),
        (DEVICES, 200, list.clone()),
        (DEVICES, 200, list.clone()),
        (DEVICES, 200, list.clone()),
        (DEVICES, 200, list),
        (
            "POST /api/v1/portal/devices HTTP/1.1",
            200,
            json!({"ok":true}).to_string(),
        ),
        ("GET /api/v1/portal/traffic", 200, history.to_string()),
        (ME, 200, account_reply()),
        (
            "POST /api/v1/portal/logout HTTP/1.1",
            200,
            json!({"ok":true}).to_string(),
        ),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    let preview = svc
        .preview_portal_login(base, "alice".into(), " test ".into(), None)
        .await
        .unwrap();
    let staged = svc
        .stage_rules(preview.preview_id, preview.raw_sha256, false)
        .await
        .unwrap();
    let id = svc
        .commit_profile(staged.staged_id, "Portal".into(), None, true)
        .unwrap()
        .id;
    let (a, b) = tokio::join!(svc.portal_devices(&id), svc.portal_devices(&id));
    assert!(a.unwrap().items[0].current);
    assert_eq!(b.unwrap().items.len(), 2);
    drop(svc);
    let svc = service(&dir);
    assert!(svc.portal_revoke_device(&id, "self").await.is_err());
    assert!(svc.portal_revoke_device(&id, "other").await.unwrap().ok);
    assert_eq!(
        svc.portal_traffic(&id, 7).await.unwrap().summary.total,
        "10"
    );
    svc.connect(id.clone(), 1).await.unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(3), async {
        while !svc.get_snapshot().system_proxy_active {
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    assert!(svc.portal_logout(&id).await.unwrap().revoked);
    let snap = svc.get_snapshot();
    assert!(!snap.system_proxy_active);
    assert!(snap.session_id.is_none() && snap.active_profile_id.is_none());
    assert!(snap.traffic_history.is_empty());
    assert!(snap.portal_profile_id.is_none() && snap.profiles.is_empty());
    assert!(!dir.path().join("profiles").join(&id).exists());
    drop(svc);
    assert!(service(&dir).get_snapshot().profiles.is_empty());
    task.await.unwrap();
}

const CHECK: &str = "GET /api/v1/portal/status HTTP/1.1";
const LOGIN: &str = "POST /api/v1/portal/login HTTP/1.1";

#[tokio::test]
async fn logout_removes_private_cache_but_keeps_independent_profiles_when_center_is_down() {
    let (base, task) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
        ("POST /api/v1/portal/logout HTTP/1.1", 503, "{}".into()),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    let p = svc
        .preview_portal_login(base, "alice".into(), " test ".into(), None)
        .await
        .unwrap();
    let id = svc
        .save_preview_only(p.preview_id, "SBM".into())
        .unwrap()
        .id;
    let file = dir.path().join("local.json");
    std::fs::write(&file, VALID).unwrap();
    let p = svc
        .preview_import_file(file.to_string_lossy().into_owned(), None)
        .unwrap();
    let staged = svc
        .stage_rules(p.preview_id, p.raw_sha256, false)
        .await
        .unwrap();
    let local = svc
        .commit_profile(staged.staged_id, "local".into(), None, true)
        .unwrap();
    drop(svc);

    let store = ProfileStore::new(dir.path().to_owned()).unwrap();
    let rule = |bytes: &[u8]| {
        let (sha256, _) = store.store_staged_rule(bytes).unwrap();
        chengliu_contract::RuleHashEntry {
            tag: "rule".into(),
            sha256,
            size_bytes: bytes.len() as u64,
        }
    };
    let private = rule(b"private");
    let shared = rule(b"shared");
    let mut index = store.load_index().unwrap();
    for p in &mut index.profiles {
        p.revisions[0].rule_hashes.push(shared.clone());
        if p.id == id {
            p.revisions[0].rule_hashes.push(private.clone());
        }
    }
    store.save_index(&index).unwrap();
    let cache = |profile: &str| dir.path().join("caches").join(format!("{profile}-r7"));
    for profile in [&id, &local.id] {
        std::fs::create_dir_all(cache(profile)).unwrap();
        std::fs::write(cache(profile).join("cache.db"), b"cache").unwrap();
    }
    let svc = service(&dir);
    assert_eq!(
        svc.get_snapshot().active_profile_id.as_ref(),
        Some(&local.id)
    );
    svc.connect(local.id.clone(), 1).await.unwrap();
    assert!(!svc.portal_logout(&id).await.unwrap().revoked);
    let snap = svc.get_snapshot();
    assert!(snap.active_profile_id.is_none() && snap.session_id.is_none());
    assert!(snap.operation_id.is_none() && !snap.system_proxy_active);
    assert!(snap.portal_profile_id.is_none());
    assert!(!cache(&id).exists());
    assert!(!store.staged_rule_path(&private.sha256).exists());
    assert!(store.staged_rule_path(&shared.sha256).exists());
    assert!(cache(&local.id).join("cache.db").exists());
    assert_eq!(snap.profiles.len(), 1);
    assert_eq!(snap.profiles[0].id, local.id);
    assert_eq!(
        store.read_raw_config(&local.id, 1).unwrap(),
        VALID.as_bytes()
    );
    task.await.unwrap();
}

#[tokio::test]
async fn login_preview_commit_restart_refresh_and_reauthenticate() {
    let (base, server) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 401, "{}".into()),
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    let preview = svc
        .preview_portal_login(
            format!("{base}/portal"),
            "alice".into(),
            " test ".into(),
            None,
        )
        .await
        .unwrap();
    assert!(preview.can_stage_rules);
    assert_eq!(preview.summary.node_count, 2);
    assert_eq!(preview.source_kind, ProfileSourceKind::SbmPortal);
    assert!(!serde_json::to_string(&preview).unwrap().contains(TOKEN));
    assert!(svc.get_snapshot().profiles.is_empty());
    let staged = svc
        .stage_rules(preview.preview_id, preview.raw_sha256, false)
        .await
        .unwrap();
    let profile = svc
        .commit_profile(staged.staged_id, "Desktop".into(), None, true)
        .unwrap();
    drop(svc);
    #[cfg(windows)]
    {
        let blob = dir
            .path()
            .join("profiles")
            .join(&profile.id)
            .join("portal.dpapi");
        for path in [blob, dir.path().join("index.json")] {
            let bytes = std::fs::read(path).unwrap();
            assert!(!String::from_utf8_lossy(&bytes).contains(TOKEN));
            assert!(!String::from_utf8_lossy(&bytes).contains(" test "));
        }
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let portal_file = dir
            .path()
            .join("profiles")
            .join(&profile.id)
            .join("portal.secret");
        let mode = std::fs::metadata(&portal_file).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        let index_bytes = std::fs::read(dir.path().join("index.json")).unwrap();
        assert!(!String::from_utf8_lossy(&index_bytes).contains(TOKEN));
        assert!(!String::from_utf8_lossy(&index_bytes).contains(" test "));
    }
    let svc = service(&dir);
    let id = profile.id;
    let refresh = svc
        .refresh_profile_preview(id.clone(), false)
        .await
        .unwrap();
    assert_eq!(refresh.suggested_name, "Desktop");
    let err = svc
        .refresh_profile_preview(id.clone(), false)
        .await
        .unwrap_err();
    assert_eq!(err.code, ErrorCode::PortalSessionExpired);
    assert!(svc.get_snapshot().portal_profile_id.is_none());
    let store = ProfileStore::new(dir.path().to_owned()).unwrap();
    let saved: serde_json::Value = store.read_portal_session(&id).unwrap();
    assert_eq!(saved["access_token"], "");
    assert_eq!(svc.get_snapshot().profiles[0].revision, 1);
    let err = svc
        .preview_portal_login(
            base.clone(),
            "bob".into(),
            " test ".into(),
            Some(id.clone()),
        )
        .await
        .unwrap_err();
    assert!(err.user_message.contains("原来的服务器和账号"));
    let retry = svc
        .preview_portal_login(base, "alice".into(), " test ".into(), Some(id.clone()))
        .await
        .unwrap();
    let staged = svc
        .stage_rules(retry.preview_id, retry.raw_sha256, false)
        .await
        .unwrap();
    let updated = svc
        .commit_profile(staged.staged_id, "Desktop".into(), Some(1), true)
        .unwrap();
    assert_eq!(updated.id, id);
    assert_eq!(updated.revision, 2);
    assert_eq!(svc.get_snapshot().profiles.len(), 1);
    server.await.unwrap();
}

#[tokio::test]
async fn plain_http_center_is_accepted_and_flagged_as_http_source() {
    let (base, server) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
    ])
    .await;
    assert!(base.starts_with("http://"));
    let dir = tempfile::tempdir().unwrap();
    // Plain HTTP centers must work in production config, not only under the test loopback flag.
    let svc = service_with(&dir, false);
    let preview = svc
        .preview_portal_login(base.clone(), "alice".into(), " test ".into(), None)
        .await
        .unwrap();
    assert!(preview.source_is_http);
    assert!(!preview
        .risks
        .iter()
        .any(|r| r.contains("HTTP") || r.contains("明文")));
    assert!(!preview
        .summary
        .warnings
        .iter()
        .any(|w| w.contains("HTTP") || w.contains("明文")));
    assert_eq!(
        preview.summary.source_host.as_deref(),
        base.strip_prefix("http://")
    );
    server.await.unwrap();
}

#[tokio::test]
async fn reject_unsafe_urls_redirects_failed_login_and_unavailable_nodes() {
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    for base in [
        "ftp://example.test",
        "https://a:b@example.test",
        "https://example.test?a=b",
        "https://example.test/something",
    ] {
        let err = svc
            .preview_portal_login(base.into(), "alice".into(), " test ".into(), None)
            .await
            .unwrap_err();
        assert_eq!(err.code, ErrorCode::UrlInvalid);
    }
    for (script, msg) in [
        (vec![(CHECK, 302, "{}".into())], "跳转"),
        (
            vec![(CHECK, 200, STATUS.replace("true", "false"))],
            "尚未开启",
        ),
        (
            vec![(CHECK, 200, STATUS.into()), (LOGIN, 401, TOKEN.into())],
            "用户名或密码错误，请检查后重试",
        ),
        (
            vec![
                (CHECK, 200, STATUS.into()),
                (LOGIN, 200, login_reply()),
                (ME, 200, account_reply()),
                (NODES, 200, node_reply()),
                (CONFIG, 409, TOKEN.into()),
                (ME, 200, account_reply()),
                (NODES, 200, node_reply()),
                ("POST /api/v1/portal/logout HTTP/1.1", 200, "{}".into()),
            ],
            "权限",
        ),
    ] {
        let (origin, server) = mock(script).await;
        let err = svc
            .preview_portal_login(origin, "alice".into(), " test ".into(), None)
            .await
            .unwrap_err();
        assert!(err.user_message.contains(msg), "{err}");
        assert!(!err.user_message.contains(TOKEN));
        server.await.unwrap();
    }
    assert!(svc.get_snapshot().profiles.is_empty());
}

#[tokio::test]
async fn registration_requires_an_invite_before_network_and_respects_retry_after() {
    let (base, task) = mock(vec![
        (CHECK, 200, r#"{"enabled":false}"#.into()),
        (CHECK, 200, STATUS.into()),
        ("POST /api/v1/portal/register HTTP/1.1", 429, "{}".into()),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    for invite in ["", "   ", &"a".repeat(129)] {
        let err = svc
            .portal_register(&base, "alice", " example9! ", "Alice", invite)
            .await
            .err()
            .unwrap();
        assert_eq!(err.field_path.as_deref(), Some("invite"));
    }
    for msg in ["尚未开启", "300 秒"] {
        let err = svc
            .portal_register(&base, "alice", " example9! ", "Alice", " join-me ")
            .await
            .err()
            .unwrap();
        assert!(err.user_message.contains(msg));
    }
    task.await.unwrap();
}

#[tokio::test]
async fn waiting_login_reuses_one_bearer_and_only_exports_an_applied_server() {
    const HK: &str = "GET /api/v1/portal/config?format=windows-tun&protocols=tuic,vless,hysteria2&server=hk HTTP/1.1";
    let nodes = json!({"config_ready":false, "config_blocked_reason":"node_pending","items":[
        {"server_id":"hk","server_name":"Hong Kong","inbound_tag":"a","protocol":"tuic","enabled":true,"status":"applied"},
        {"server_id":"jp","server_name":"Japan","inbound_tag":"b","protocol":"vless","enabled":true,"status":"pending"},
        {"server_id":"off","server_name":"Off","inbound_tag":"c","protocol":"vless","enabled":false,"status":"applied"}
    ]}).to_string();
    let (base, task) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, nodes.clone()),
        (ME, 200, account_reply()),
        (NODES, 200, nodes.clone()),
        (ME, 200, account_reply()),
        (NODES, 200, nodes),
        (HK, 200, VALID.into()),
        ("POST /api/v1/portal/logout HTTP/1.1", 200, "{}".into()),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    let first = svc
        .begin_portal_login(base, "alice".into(), " test ".into(), None, None, None)
        .await
        .unwrap();
    let json = serde_json::to_value(first).unwrap();
    assert!(!json.to_string().contains(TOKEN));
    assert_eq!(json["servers"], json!({"hk":"Hong Kong"}));
    assert_eq!(json["applied"], 1);
    assert_eq!(json["enabled"], 2);
    let id = json["waiting_id"].as_str().unwrap().to_owned();
    assert!(svc
        .resume_portal_login(id.clone(), Some("jp".into()))
        .await
        .is_err());
    let next = svc.resume_portal_login(id.clone(), None).await.unwrap();
    assert_eq!(serde_json::to_value(next).unwrap(), json);
    let ready = svc
        .resume_portal_login(id.clone(), Some("hk".into()))
        .await
        .unwrap();
    let ready = serde_json::to_value(ready).unwrap();
    assert!(svc.resume_portal_login(id, None).await.is_err());
    svc.discard_portal_login(ready["preview_id"].as_str().unwrap())
        .await;
    task.await.unwrap();
}

#[tokio::test]
async fn failed_waiting_logout_is_retained_for_next_cleanup() {
    let nodes = json!({"config_ready":false,"config_blocked_reason":"node_pending","items":[
        {"server_id":"hk","server_name":"HK","inbound_tag":"in","protocol":"tuic","enabled":true,"status":"pending"}
    ]}).to_string();
    let (base, task) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, nodes),
        ("POST /api/v1/portal/logout HTTP/1.1", 500, "{}".into()),
        (
            "POST /api/v1/portal/logout HTTP/1.1",
            200,
            "{\"ok\":true}".into(),
        ),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    let step = svc
        .begin_portal_login(base, "alice".into(), " test ".into(), None, None, None)
        .await
        .unwrap();
    let step = serde_json::to_value(step).unwrap();
    let id = step["waiting_id"].as_str().unwrap();
    svc.discard_portal_login(id).await;
    svc.discard_portal_login(id).await;
    tokio::time::timeout(std::time::Duration::from_secs(1), task)
        .await
        .expect("failed logout must retain its session for a second cleanup")
        .unwrap();
}

#[tokio::test]
async fn exit_cleanup_revokes_waiting_login_exactly_once() {
    let nodes = json!({"config_ready":false,"config_blocked_reason":"node_pending","items":[
        {"server_id":"hk","server_name":"HK","inbound_tag":"in","protocol":"tuic","enabled":true,"status":"pending"}
    ]}).to_string();
    let (base, task) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, nodes),
        (
            "POST /api/v1/portal/logout HTTP/1.1",
            200,
            "{\"ok\":true}".into(),
        ),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    svc.begin_portal_login(base, "alice".into(), " test ".into(), None, None, None)
        .await
        .unwrap();
    assert!(svc.cleanup_unused_portal_logins().await);
    assert!(svc.cleanup_unused_portal_logins().await);
    tokio::time::timeout(std::time::Duration::from_secs(1), task)
        .await
        .expect("waiting login must be revoked exactly once during exit cleanup")
        .unwrap();
}

#[tokio::test]
async fn rollback_failure_is_not_treated_as_provisioning() {
    let nodes = json!({"config_ready":false,"config_blocked_reason":"node_pending","items":[
        {"server_id":"hk","server_name":"HK","inbound_tag":"in","protocol":"tuic","enabled":true,"status":"rollback_failed"}
    ]});
    let (base, task) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, nodes.to_string()),
        ("POST /api/v1/portal/logout HTTP/1.1", 200, "{}".into()),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let err = service(&dir)
        .begin_portal_login(base, "alice".into(), " test ".into(), None, None, None)
        .await
        .err()
        .unwrap();
    assert!(err.user_message.contains("回滚失败"));
    task.await.unwrap();
}

#[tokio::test]
async fn login_rejects_unpublished_before_config() {
    let (base, task) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (
            NODES,
            200,
            json!({"config_ready":false,"config_blocked_reason":"node_pending","items":[]})
                .to_string(),
        ),
        ("POST /api/v1/portal/logout HTTP/1.1", 200, "{}".into()),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let err = service(&dir)
        .preview_portal_login(base, "alice".into(), " test ".into(), None)
        .await
        .unwrap_err();
    assert!(err.user_message.contains("下发配置"));
    task.await.unwrap();
}

#[tokio::test]
async fn scoped_sync_account_management_and_deactivation() {
    const SCOPED:&str="GET /api/v1/portal/config?format=windows-tun&protocols=tuic,vless,hysteria2&server=hk HTTP/1.1";
    const LINK: &str = "GET /api/v1/portal/config-link HTTP/1.1";
    const PASSWORD: &str = "PUT /api/v1/portal/password HTTP/1.1";
    let link=json!({"active":true,"access_count":0,"sub_url":"{CENTER}/api/v1/portal/sub/0123456789012345678901234567890123456789012"}).to_string();
    let (base,task)=mock(vec![
        (CHECK,200,STATUS.into()),(LOGIN,200,login_reply()),(ME,200,account_reply()),(NODES,200,node_reply()),
        (SCOPED,200,VALID.into()),(SCOPED,304,String::new()),
        ("PUT /api/v1/portal/profile HTTP/1.1",200,json!({"ok":true}).to_string()),
        ("GET /api/v1/portal/statistics",200,json!({"summary":{"up":"100","down":"2","conns":"3","secret":TOKEN}}).to_string()),
        ("GET /api/v1/portal/statistics",404,"{}".into()),
        ("GET /api/v1/portal/traffic",200,json!({"effective_from":1,"effective_to":2,"points":[],"summary":{"up":"2","down":"3","total":"5"},"by_server":[]}).to_string()),
        ("GET /api/v1/portal/devices HTTP/1.1",200,json!({"items":[]}).to_string()),
        ("POST /api/v1/portal/config-link HTTP/1.1",200,link.clone()),
        (LINK,200,link.clone()),(LINK,200,link.clone()),(LINK,200,link.replace("{CENTER}","https://other.invalid")),
        ("DELETE /api/v1/portal/config-link HTTP/1.1",200,json!({"active":false}).to_string()),
        (PASSWORD,401,"{}".into()),(ME,200,account_reply()),(PASSWORD,200,json!({"ok":true}).to_string()),
    ]).await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    let p = svc
        .preview_scoped_login(
            base,
            "alice".into(),
            " test ".into(),
            None,
            Some("hk".into()),
        )
        .await
        .unwrap();
    let st = svc
        .stage_rules(p.preview_id, p.raw_sha256, false)
        .await
        .unwrap();
    let id = svc
        .commit_profile(st.staged_id, "HK".into(), None, true)
        .unwrap()
        .id;
    drop(svc);
    let svc = service(&dir);
    svc.sync_portal_config(&id, 1).await.unwrap();
    assert!(svc.portal_profile(&id, " 测试 ").await.unwrap().ok);
    let stats = svc.portal_statistics(&id, 7).await.unwrap();
    assert_eq!(stats["current"]["conns"], "3");
    assert!(!stats.to_string().contains(TOKEN));
    assert_eq!(
        svc.portal_statistics(&id, 30).await.unwrap()["source"],
        "traffic"
    );
    assert!(svc.portal_devices(&id).await.unwrap().items.is_empty());
    for op in ["create", "status"] {
        let result = svc.portal_link(&id, op, 7, Some(5), None).await.unwrap();
        assert!(result.get("sub_url").is_none());
    }
    assert!(
        svc.portal_link(&id, "copy", 7, None, None).await.unwrap()["sub_url"]
            .as_str()
            .is_some()
    );
    assert!(svc.portal_link(&id, "copy", 7, None, None).await.is_err());
    assert_eq!(
        svc.portal_link(&id, "revoke", 7, None, None).await.unwrap()["active"],
        false
    );
    assert!(svc
        .portal_password(&id, "old", "example.123")
        .await
        .is_err());
    assert!(
        svc.portal_password(&id, "old", "example.123")
            .await
            .unwrap()
            .ok
    );
    assert!(svc.portal_devices(&id).await.is_err());
    assert!(svc.get_snapshot().portal_profile_id.is_none());
    assert!(svc.get_snapshot().profiles.is_empty());
    assert!(!dir.path().join("profiles").join(&id).exists());
    task.await.unwrap();
}

#[tokio::test]
async fn portal_routing_rules_manifest_switch_and_trusted_origin() {
    use sha2::{Digest, Sha256};

    let srs_geo_v1 = b"SRS\x01geosite-cn-v1".to_vec();
    let srs_ip_v1 = b"SRS\x01geoip-cn-v1".to_vec();
    let srs_ads_v1 = b"SRS\x01ads-v1".to_vec();
    let sha_geo_v1 = hex::encode(Sha256::digest(&srs_geo_v1));
    let sha_ip_v1 = hex::encode(Sha256::digest(&srs_ip_v1));
    let sha_ads_v1 = hex::encode(Sha256::digest(&srs_ads_v1));
    let sha_geo_v2 = hex::encode(Sha256::digest(b"SRS\x01geosite-cn-v2"));

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let origin_for_srv = origin.clone();

    let cn_config = serde_json::json!({
        "log": {"level": "info", "timestamp": true},
        "http_clients": [{"tag": "rules-http", "domain_resolver": "dns-direct"}],
        "dns": {
            "servers": [
                {"type": "udp", "tag": "dns-direct", "server": "223.5.5.5"},
                {"type": "https", "tag": "dns-remote", "server": "1.1.1.1", "detour": "proxy"},
                {"type": "local", "tag": "dns-local"}
            ],
            "rules": [
                {"domain_suffix": ["localhost", "local", "lan", "home.arpa"], "server": "dns-local"},
                {"rule_set": "ads", "action": "reject"},
                {"rule_set": "geosite-cn", "server": "dns-direct"}
            ],
            "final": "dns-remote",
            "strategy": "ipv4_only"
        },
        "inbounds": [{
            "type": "tun", "tag": "tun-in", "interface_name": "singbox-tun",
            "address": ["172.19.0.1/30"], "auto_route": true, "strict_route": true
        }],
        "outbounds": [
            {"type": "selector", "tag": "proxy", "outbounds": ["hk1-tuic-alice"], "default": "hk1-tuic-alice", "interrupt_exist_connections": true},
            {"type": "tuic", "tag": "hk1-tuic-alice", "server": "192.0.2.1", "server_port": 443, "uuid": "00000000-0000-4000-8000-000000000001", "password": "pw", "tls": {"enabled": true, "server_name": "hk.example.invalid"}},
            {"type": "direct", "tag": "direct"}
        ],
        "route": {
            "default_domain_resolver": "dns-direct",
            "rule_set": [
                {"tag": "geosite-cn", "type": "remote", "format": "binary", "url": format!("{origin}/api/v1/rules/geosite-cn.srs"), "http_client": "rules-http", "update_interval": "1d"},
                {"tag": "geoip-cn", "type": "remote", "format": "binary", "url": format!("{origin}/api/v1/rules/geoip-cn.srs"), "http_client": "rules-http", "update_interval": "1d"},
                {"tag": "ads", "type": "remote", "format": "binary", "url": format!("{origin}/api/v1/rules/ads.srs"), "http_client": "rules-http", "update_interval": "1d"}
            ],
            "rules": [
                {"action": "sniff"},
                {"protocol": "dns", "action": "hijack-dns"},
                {"ip_is_private": true, "outbound": "direct"},
                {"rule_set": "ads", "action": "reject"},
                {"rule_set": "geosite-cn", "outbound": "direct"},
                {"rule_set": "geoip-cn", "outbound": "direct"}
            ],
            "final": "proxy",
            "auto_detect_interface": true
        },
        "experimental": {"cache_file": {"enabled": true}}
    })
    .to_string();

    let direct_config = serde_json::json!({
        "log": {"level": "info", "timestamp": true},
        "dns": {
            "servers": [{"type": "udp", "tag": "dns-direct", "server": "223.5.5.5"}],
            "final": "dns-direct",
            "strategy": "ipv4_only"
        },
        "inbounds": [{
            "type": "tun", "tag": "tun-in", "interface_name": "singbox-tun",
            "address": ["172.19.0.1/30"], "auto_route": true, "strict_route": true
        }],
        "outbounds": [
            {"type": "selector", "tag": "proxy", "outbounds": ["hk1-tuic-alice"], "default": "hk1-tuic-alice", "interrupt_exist_connections": true},
            {"type": "tuic", "tag": "hk1-tuic-alice", "server": "192.0.2.1", "server_port": 443, "uuid": "00000000-0000-4000-8000-000000000001", "password": "pw", "tls": {"enabled": true, "server_name": "hk.example.invalid"}},
            {"type": "direct", "tag": "direct"}
        ],
        "route": {
            "default_domain_resolver": "dns-direct",
            "rules": [{"action": "sniff"}, {"protocol": "dns", "action": "hijack-dns"}, {"ip_is_private": true, "outbound": "direct"}],
            "final": "direct",
            "auto_detect_interface": true
        },
        "experimental": {"cache_file": {"enabled": true}}
    })
    .to_string();

    let manifest_v1 = json!({
        "success_ts": 1797300000,
        "files": [
            {"tag": "geosite-cn", "path": "/api/v1/rules/geosite-cn.srs", "sha256": sha_geo_v1, "bytes": srs_geo_v1.len(), "updated_ts": 1797300000},
            {"tag": "geoip-cn", "path": "/api/v1/rules/geoip-cn.srs", "sha256": sha_ip_v1, "bytes": srs_ip_v1.len(), "updated_ts": 1797300000},
            {"tag": "ads", "path": "/api/v1/rules/ads.srs", "sha256": sha_ads_v1, "bytes": srs_ads_v1.len(), "updated_ts": 1797300000}
        ]
    })
    .to_string();
    let manifest_v2 = json!({
        "success_ts": 1797386400,
        "files": [
            {"tag": "geosite-cn", "path": "/api/v1/rules/geosite-cn.srs", "sha256": sha_geo_v2, "bytes": 20, "updated_ts": 1797386400},
            {"tag": "geoip-cn", "path": "/api/v1/rules/geoip-cn.srs", "sha256": sha_ip_v1, "bytes": srs_ip_v1.len(), "updated_ts": 1797300000},
            {"tag": "ads", "path": "/api/v1/rules/ads.srs", "sha256": sha_ads_v1, "bytes": srs_ads_v1.len(), "updated_ts": 1797300000}
        ]
    })
    .to_string();

    let me_ready = json!({
        "user_name": "alice", "display_name": "Alice", "groups": ["Office"],
        "limit_bytes": "0", "used_bytes": "0", "remaining_bytes": null,
        "expires_ts": null, "period_end_ts": 2000000000,
        "config_ready": true, "config_blocked_reason": null,
        "routing": "cn", "rules_ready": true, "routing_revision": "rev-cn-1"
    })
    .to_string();
    let me_not_ready = json!({
        "user_name": "alice", "display_name": "Alice", "groups": ["Office"],
        "limit_bytes": "0", "used_bytes": "0", "remaining_bytes": null,
        "expires_ts": null, "period_end_ts": 2000000000,
        "config_ready": true, "config_blocked_reason": null,
        "routing": "global", "rules_ready": false, "routing_revision": "rev-cn-0"
    })
    .to_string();

    let manifest_calls = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let me_calls = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let link_routing_seen = std::sync::Arc::new(std::sync::Mutex::new(None::<String>));
    let manifest_calls_srv = manifest_calls.clone();
    let me_calls_srv = me_calls.clone();
    let link_routing_srv = link_routing_seen.clone();

    let server = tokio::spawn(async move {
        loop {
            let Ok((socket, _)) = listener.accept().await else {
                break;
            };
            let mut stream = BufReader::new(socket);
            let mut line = String::new();
            if stream.read_line(&mut line).await.unwrap_or(0) == 0 {
                continue;
            }
            let req_line = line.trim().to_string();
            let mut size = 0usize;
            let mut has_etag = false;
            loop {
                line.clear();
                if stream.read_line(&mut line).await.unwrap_or(0) == 0 || line.trim().is_empty() {
                    break;
                }
                if let Some((k, v)) = line.split_once(':') {
                    match k.to_ascii_lowercase().as_str() {
                        "content-length" => size = v.trim().parse().unwrap_or(0),
                        "if-none-match" => has_etag = true,
                        _ => (),
                    }
                }
            }
            let mut body_in = vec![0u8; size];
            if size > 0 {
                stream.read_exact(&mut body_in).await.unwrap();
            }

            let (status, ct, body): (u16, &str, Vec<u8>) = match req_line.as_str() {
                CHECK => (200, "application/json", STATUS.as_bytes().to_vec()),
                LOGIN => (200, "application/json", login_reply().into_bytes()),
                ME => {
                    let n = me_calls_srv.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                    let payload = if n == 3 { &me_not_ready } else { &me_ready };
                    (200, "application/json", payload.as_bytes().to_vec())
                }
                NODES => (200, "application/json", node_reply().into_bytes()),
                "GET /api/v1/rules/manifest HTTP/1.1" => {
                    let n = manifest_calls_srv.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                    let payload = if n >= 2 { &manifest_v2 } else { &manifest_v1 };
                    (200, "application/json", payload.as_bytes().to_vec())
                }
                "GET /api/v1/rules/geosite-cn.srs HTTP/1.1" => {
                    (200, "application/octet-stream", srs_geo_v1.clone())
                }
                "GET /api/v1/rules/geoip-cn.srs HTTP/1.1" => {
                    (200, "application/octet-stream", srs_ip_v1.clone())
                }
                "GET /api/v1/rules/ads.srs HTTP/1.1" => {
                    (200, "application/octet-stream", srs_ads_v1.clone())
                }
                CONFIG if has_etag => (304, "application/json", Vec::new()),
                CONFIG => (200, "application/json", cn_config.as_bytes().to_vec()),
                "GET /api/v1/portal/config?format=windows-tun&protocols=tuic,vless,hysteria2&routing=direct HTTP/1.1" => {
                    (200, "application/json", direct_config.as_bytes().to_vec())
                }
                "POST /api/v1/portal/config-link HTTP/1.1" => {
                    let posted: serde_json::Value = serde_json::from_slice(&body_in).unwrap();
                    *link_routing_srv.lock().unwrap() =
                        posted.get("routing").and_then(|v| v.as_str()).map(str::to_owned);
                    let reply = json!({
                        "active": true, "access_count": 0,
                        "sub_url": format!("{origin_for_srv}/api/v1/portal/sub/0123456789012345678901234567890123456789012")
                    })
                    .to_string();
                    (200, "application/json", reply.into_bytes())
                }
                other => panic!("unexpected request: {other}"),
            };
            let head = format!(
                "HTTP/1.1 {status} OK\r\nContent-Type: {ct}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            stream.write_all(head.as_bytes()).await.unwrap();
            stream.write_all(&body).await.unwrap();
        }
    });

    // Production security config (allow_loopback_urls_for_tests = false):
    // trusted same-origin SBM rule files on 127.0.0.1 MUST still download & reload cleanly!
    let dir = tempfile::tempdir().unwrap();
    let svc = service_with(&dir, false);
    let preview = svc
        .preview_portal_login(origin.clone(), "alice".into(), " test ".into(), None)
        .await
        .unwrap();
    assert!(preview.can_stage_rules);
    assert_eq!(preview.summary.rule_set_count, 3);
    assert!(preview.risks.iter().all(|r| !r.contains("HTTP")));

    let staged = svc
        .stage_rules(preview.preview_id, preview.raw_sha256, false)
        .await
        .unwrap();
    assert_eq!(staged.staged_count, 3);
    let saved = svc
        .commit_profile(staged.staged_id, "SBM · CN".into(), None, true)
        .unwrap();
    assert_eq!(saved.rule_set_count, 3);

    // Reload from disk with allow_loopback=false to verify snapshot load uses trusted origin.
    drop(svc);
    let svc = service_with(&dir, false);
    assert_eq!(svc.get_snapshot().profiles.len(), 1);

    // Sync #1: config 304 + manifest v1 matches staged SHA -> Unchanged!
    assert_eq!(
        serde_json::to_value(svc.sync_portal_config(&saved.id, 1).await.unwrap()).unwrap()
            ["status"],
        "unchanged"
    );
    // Sync #2: config 304 + manifest v2 SHA changed -> Review!
    assert_eq!(
        serde_json::to_value(svc.sync_portal_config(&saved.id, 1).await.unwrap()).unwrap()
            ["status"],
        "review"
    );

    // Switch routing mode to "direct" via preview_portal_routing -> commit persists Session.routing!
    let direct_prev = svc
        .preview_portal_routing(saved.id.clone(), Some("direct".into()))
        .await
        .unwrap();
    assert_eq!(direct_prev.summary.rule_set_count, 0);
    let direct_staged = svc
        .stage_rules(direct_prev.preview_id, direct_prev.raw_sha256, false)
        .await
        .unwrap();
    let updated = svc
        .commit_profile(direct_staged.staged_id, "SBM · CN".into(), Some(1), false)
        .unwrap();
    assert_eq!(updated.revision, 2);

    // Overview now reports selected routing = "direct" AND manifest files.
    let overview = svc.portal_overview(&saved.id).await.unwrap();
    assert_eq!(overview.routing.as_deref(), Some("direct"));
    assert_eq!(overview.account.routing.as_deref(), Some("cn"));
    assert_eq!(overview.account.rules_ready, Some(true));
    assert_eq!(overview.rules_manifest.as_ref().unwrap().files.len(), 3);

    // Attempting to switch to "cn" when rules_ready=false returns a clear error.
    let err = svc
        .preview_portal_routing(saved.id.clone(), Some("cn".into()))
        .await
        .unwrap_err();
    assert!(err.user_message.contains("分流规则尚未准备好"));

    // Creating a subscription link with explicit routing passes `"routing": "cn"`.
    let link_res = svc
        .portal_link(&saved.id, "create", 7, Some(5), Some("cn".into()))
        .await
        .unwrap();
    assert_eq!(link_res["active"], true);
    assert_eq!(link_routing_seen.lock().unwrap().as_deref(), Some("cn"));

    server.abort();
}

#[tokio::test]
async fn scoped_routing_respects_account_denials_and_excludes_unrelated_receipts() {
    const HK: &str = "GET /api/v1/portal/config?format=windows-tun&protocols=tuic,vless,hysteria2&server=hk&routing=global HTTP/1.1";
    let me = json!({
        "user_name":"alice","display_name":"","limit_bytes":"0","used_bytes":"0",
        "routing":"cn","rules_ready":false,"config_ready":false,"config_blocked_reason":"node_pending"
    });
    let nodes = json!({"config_ready":false,"config_blocked_reason":"node_pending","items":[
        {"server_id":"hk","server_name":"HK","inbound_tag":"a","protocol":"tuic","enabled":true,"status":"applied"},
        {"server_id":"jp","server_name":"JP","inbound_tag":"b","protocol":"vless","enabled":true,"status":"pending"},
        {"server_id":"hk","server_name":"HK","inbound_tag":"c","protocol":"hysteria","enabled":true,"status":"stale"}
    ]});
    let mut quota = me.clone();
    quota["config_blocked_reason"] = json!("quota");
    let (base, task) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, me.to_string()),
        (NODES, 200, nodes.to_string()),
        (HK, 200, VALID.into()),
        (ME, 200, me.to_string()),
        (NODES, 200, nodes.to_string()),
        (HK, 304, String::new()),
        (ME, 200, quota.to_string()),
        (NODES, 200, nodes.to_string()),
        (
            "POST /api/v1/portal/logout HTTP/1.1",
            200,
            r#"{"ok":true}"#.into(),
        ),
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, me.to_string()),
        (NODES, 200, nodes.to_string()),
        ("POST /api/v1/portal/logout HTTP/1.1", 200, "{}".into()),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    let p = svc
        .preview_login_with_routing(
            base.clone(),
            "alice".into(),
            " test ".into(),
            None,
            Some("hk".into()),
            Some("global".into()),
        )
        .await
        .unwrap();
    let s = svc
        .stage_rules(p.preview_id, p.raw_sha256, false)
        .await
        .unwrap();
    let id = svc
        .commit_profile(s.staged_id, "HK".into(), None, true)
        .unwrap()
        .id;
    let o = svc.portal_overview(&id).await.unwrap();
    assert_eq!(o.account.config_ready, Some(true));
    assert!(o.account.config_blocked_reason.is_none());
    assert_eq!(o.routing.as_deref(), Some("global"));
    svc.sync_portal_config(&id, 1).await.unwrap();
    let err = svc
        .preview_portal_routing(id.clone(), Some("direct".into()))
        .await
        .unwrap_err();
    assert!(err.user_message.contains("流量"));
    assert!(svc.portal_logout(&id).await.unwrap().revoked);
    let err = svc
        .preview_login_with_routing(
            base,
            "alice".into(),
            " test ".into(),
            None,
            None,
            Some("global".into()),
        )
        .await
        .unwrap_err();
    assert!(err.user_message.contains("下发配置"));
    assert!(err.user_message.contains("hk"));
    assert!(!err.user_message.contains("jp"));
    task.await.unwrap();
}

#[tokio::test]
async fn hourly_stats_activity_and_rotation_match_center() {
    const EVENTS: &str = "GET /api/v1/portal/events HTTP/1.1";
    const ROTATE: &str = "POST /api/v1/portal/rotate HTTP/1.1";
    let events = json!([{"ts":1700000000,"action":"user_login","detail":TOKEN}]);
    let (base, task) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
        (
            "GET /api/v1/portal/statistics",
            200,
            json!({"hours":[
            {"up":"18446744073709551616","down":"20","conns":"4"},
            {"up":"3","down":"5","conns":"2"}
        ],"previous":"25","truncated":true,"delayed":true,"servers":[TOKEN]})
            .to_string(),
        ),
        (
            "GET /api/v1/portal/statistics",
            200,
            json!({"hours":[],"previous":null}).to_string(),
        ),
        (EVENTS, 200, events.to_string()),
        (
            EVENTS,
            200,
            format!("data: {events}\r\n\r\n: ping\n\ndata: []\n\n"),
        ),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
        (ROTATE, 403, TOKEN.into()),
        (ROTATE, 409, TOKEN.into()),
        (ROTATE, 200, json!({"ok":true}).to_string()),
        (EVENTS, 401, TOKEN.into()),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    let p = svc
        .preview_portal_login(base, "alice".into(), " test ".into(), None)
        .await
        .unwrap();
    let s = svc
        .stage_rules(p.preview_id, p.raw_sha256, false)
        .await
        .unwrap();
    let id = svc
        .commit_profile(s.staged_id, "Test".into(), None, true)
        .unwrap()
        .id;
    let stats = svc.portal_statistics(&id, 7).await.unwrap();
    assert_eq!(
        stats["current"],
        json!({"up":"18446744073709551619","down":"25","conns":"6"})
    );
    assert_eq!(stats["previous"]["total"], "25");
    assert_eq!(stats["source"], "statistics");
    assert_eq!(stats["delayed"], true);
    assert_eq!(stats["partial"], true);
    assert!(!stats.to_string().contains(TOKEN));
    let empty = svc.portal_statistics(&id, 30).await.unwrap();
    assert_eq!(empty["current"]["up"], "0");
    assert!(empty["previous"].is_null());
    let mut frames = Vec::new();
    for _ in 0..2 {
        svc.portal_activity(&id, |frame| {
            frames.push(frame);
            true
        })
        .await
        .unwrap();
    }
    assert_eq!(frames.len(), 4);
    assert!(!frames.join("").contains(TOKEN));
    assert!(frames[0].contains("\"live\":false"));
    assert!(frames[1].contains("\"live\":true"));
    assert!(frames[2].is_empty());
    assert!(frames[3].contains("\"items\":[]"));
    let p = svc
        .refresh_profile_preview(id.clone(), false)
        .await
        .unwrap();
    for msg in ["密码", "节点"] {
        let err = svc.portal_rotate(&id, " synthetic ").await.err().unwrap();
        assert!(err.user_message.contains(msg));
        assert!(!err.user_message.contains(TOKEN));
    }
    assert!(svc.portal_rotate(&id, " synthetic ").await.unwrap().ok);
    assert!(svc
        .stage_rules(p.preview_id, p.raw_sha256, false)
        .await
        .is_err());
    let err = svc.portal_activity(&id, |_| true).await.unwrap_err();
    assert_eq!(err.code, ErrorCode::PortalSessionExpired);
    task.await.unwrap();
}

#[tokio::test]
async fn one_local_login_survives_import_paths_and_legacy_restart() {
    const LOGOUT: &str = "POST /api/v1/portal/logout HTTP/1.1";
    let mut script = Vec::new();
    for _ in 0..3 {
        script.extend([
            (CHECK, 200, STATUS.into()),
            (LOGIN, 200, login_reply()),
            (ME, 200, account_reply()),
            (NODES, 200, node_reply()),
            (CONFIG, 200, VALID.into()),
            (LOGOUT, 200, json!({"ok":true}).to_string()),
        ]);
    }
    let (base, server) = mock(script).await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    let preview = || svc.preview_portal_login(base.clone(), "alice".into(), " test ".into(), None);
    let p = preview().await.unwrap();
    let abandoned = svc
        .stage_rules(p.preview_id, p.raw_sha256, false)
        .await
        .unwrap();
    let p = preview().await.unwrap();
    assert!(svc
        .commit_profile(abandoned.staged_id, "old".into(), None, true)
        .is_err());
    let staged = svc
        .stage_rules(p.preview_id, p.raw_sha256, false)
        .await
        .unwrap();
    let first = svc
        .commit_profile(staged.staged_id, "first".into(), None, true)
        .unwrap()
        .id;
    let store = ProfileStore::new(dir.path().to_owned()).unwrap();
    let mut legacy: serde_json::Value = store.read_portal_session(&first).unwrap();
    let first_record = store.load_index().unwrap().profiles.remove(0);
    let raw = store.read_raw_config(&first, 1).unwrap();
    let err = svc
        .preview_scoped_login(
            base.clone(),
            "bob".into(),
            "other".into(),
            None,
            Some("hk".into()),
        )
        .await
        .unwrap_err();
    assert!(err.user_message.contains("先退出"));
    assert!(svc.portal_logout(&first).await.unwrap().revoked);
    assert!(svc.get_snapshot().portal_profile_id.is_none());
    assert!(svc.get_snapshot().profiles.is_empty());

    let p = preview().await.unwrap();
    let second = svc
        .save_preview_only(p.preview_id, "second".into())
        .unwrap()
        .id;
    assert_eq!(svc.get_snapshot().portal_profile_id.as_ref(), Some(&second));
    assert!(preview().await.unwrap_err().user_message.contains("先退出"));
    drop(svc);

    // Simulate an older release with two different valid accounts.
    let mut index = store.load_index().unwrap();
    index.active_profile_id = Some(first.clone());
    index.profiles.push(first_record);
    store.write_raw_config(&first, 1, &raw).unwrap();
    store.save_index(&index).unwrap();
    legacy["user_name"] = json!("bob");
    store.write_portal_session(&first, &legacy).unwrap();
    let svc = service(&dir);
    assert_eq!(svc.get_snapshot().profiles.len(), 2);
    assert_eq!(svc.get_snapshot().portal_profile_id.as_ref(), Some(&first));
    let removed: serde_json::Value = store.read_portal_session(&second).unwrap();
    assert_eq!(removed["access_token"], "");
    assert_eq!(
        svc.portal_overview(&second).await.err().unwrap().code,
        ErrorCode::PortalSignedOut
    );
    assert!(svc.portal_logout(&first).await.unwrap().revoked);
    assert_eq!(svc.get_snapshot().profiles[0].id, second);
    server.await.unwrap();
}

#[tokio::test]
async fn changing_scope_reuses_saved_login_and_cancel_revokes_only_pending_login() {
    const HK: &str = "GET /api/v1/portal/config?format=windows-tun&protocols=tuic,vless,hysteria2&server=hk HTTP/1.1";
    let (base, task) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
        ("POST /api/v1/portal/logout HTTP/1.1", 200, "{}".into()),
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (HK, 200, VALID.into()),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    let preview = || svc.preview_portal_login(base.clone(), "alice".into(), " test ".into(), None);
    let cancelled = preview().await.unwrap();
    svc.discard_portal_login(&cancelled.preview_id).await;
    assert!(svc
        .save_preview_only(cancelled.preview_id, "old".into())
        .is_err());
    let p = preview().await.unwrap();
    let s = svc
        .stage_rules(p.preview_id, p.raw_sha256, false)
        .await
        .unwrap();
    let id = svc
        .commit_profile(s.staged_id, "a".into(), None, true)
        .unwrap()
        .id;
    let p = svc
        .preview_portal_scope(id.clone(), Some("hk".into()))
        .await
        .unwrap();
    assert!(svc
        .save_preview_only(p.preview_id.clone(), "b".into())
        .is_err());
    let s = svc
        .stage_rules(p.preview_id, p.raw_sha256, false)
        .await
        .unwrap();
    let updated = svc
        .commit_profile(s.staged_id, "a".into(), Some(1), false)
        .unwrap();
    assert_eq!(updated.id, id);
    assert_eq!(updated.revision, 2);
    assert_eq!(svc.get_snapshot().profiles.len(), 1);
    let store = ProfileStore::new(dir.path().to_owned()).unwrap();
    let saved: serde_json::Value = store.read_portal_session(&id).unwrap();
    assert_eq!(saved["server"], "hk");
    assert_eq!(saved["access_token"], TOKEN);
    task.await.unwrap();
}

#[tokio::test]
async fn portal_announcements_public_authenticated_read_and_legacy_fallback() {
    const PUBLIC_ANN: &str = "GET /api/v1/portal/announcements/public HTTP/1.1";
    const PORTAL_ANN: &str = "GET /api/v1/portal/announcements HTTP/1.1";
    const READ_ANN: &str = "POST /api/v1/portal/announcements/read HTTP/1.1";
    let public_reply = json!({
        "items": [{
            "id": "pub-1",
            "title": "维护通知",
            "content": "今晚维护",
            "level": "maintenance",
            "audience": "public",
            "pinned": true,
            "popup": true,
            "starts_ts": null,
            "ends_ts": null,
            "created_ts": 1800000000,
            "updated_ts": 1800000100
        }]
    })
    .to_string();
    let portal_reply = json!({
        "items": [
            {
                "id": "pub-1",
                "title": "维护通知",
                "content": "今晚维护",
                "level": "maintenance",
                "audience": "public",
                "pinned": true,
                "popup": true,
                "starts_ts": null,
                "ends_ts": null,
                "created_ts": 1800000000,
                "updated_ts": 1800000100,
                "read": false,
                "read_ts": null
            },
            {
                "id": "grp-1",
                "title": "专线通知",
                "content": "香港专线已上线",
                "level": "urgent",
                "audience": "groups",
                "pinned": false,
                "popup": false,
                "starts_ts": null,
                "ends_ts": null,
                "created_ts": 1800000200,
                "updated_ts": 1800000200,
                "read": true,
                "read_ts": 1800000300
            }
        ],
        "unread_count": 1
    })
    .to_string();

    let (base, task) = mock(vec![
        (PUBLIC_ANN, 200, public_reply),
        (PUBLIC_ANN, 404, "{}".into()),
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
        (PORTAL_ANN, 200, portal_reply),
        (READ_ANN, 200, json!({"ok": true, "unread_count": 0}).to_string()),
        (READ_ANN, 200, json!({"ok": true, "unread_count": 0}).to_string()),
        (PORTAL_ANN, 404, "{}".into()),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);

    let pub_list = svc.portal_public_announcements(&base).await.unwrap();
    assert!(pub_list.supported);
    assert_eq!(pub_list.items.len(), 1);
    assert_eq!(pub_list.items[0].id, "pub-1");
    assert_eq!(pub_list.items[0].level, "maintenance");
    assert!(pub_list.items[0].popup);

    // 404 on older center degrades gracefully.
    let legacy_pub = svc.portal_public_announcements(&base).await.unwrap();
    assert!(!legacy_pub.supported);
    assert!(legacy_pub.items.is_empty());

    let p = svc
        .preview_portal_login(base.clone(), "alice".into(), " test ".into(), None)
        .await
        .unwrap();
    let s = svc
        .stage_rules(p.preview_id, p.raw_sha256, false)
        .await
        .unwrap();
    let id = svc
        .commit_profile(s.staged_id, "a".into(), None, true)
        .unwrap()
        .id;

    let ann_list = svc.portal_announcements(&id).await.unwrap();
    assert!(ann_list.supported);
    assert_eq!(ann_list.items.len(), 2);
    assert_eq!(ann_list.unread_count, 1);

    // Invalid read payloads are rejected locally before network.
    assert!(svc
        .portal_mark_announcements_read(&id, vec![], false)
        .await
        .is_err());
    assert!(svc
        .portal_mark_announcements_read(&id, vec!["pub-1".into()], true)
        .await
        .is_err());

    let read_one = svc
        .portal_mark_announcements_read(&id, vec!["pub-1".into()], false)
        .await
        .unwrap();
    assert!(read_one.ok);
    assert_eq!(read_one.unread_count, 0);

    let read_all = svc
        .portal_mark_announcements_read(&id, vec![], true)
        .await
        .unwrap();
    assert!(read_all.ok);

    // 404 on older center degrades gracefully without error.
    let legacy_ann = svc.portal_announcements(&id).await.unwrap();
    assert!(!legacy_ann.supported);
    assert!(legacy_ann.items.is_empty());

    // Dismissed public announcement tokens are deduplicated and capped.
    let mut prefs = svc.get_snapshot().preferences;
    prefs.dismissed_public_announcements = vec![
        "pub-1:100".into(),
        "pub-1:100".into(),
        "  ".into(),
        "pub-2:200".into(),
    ];
    let updated = svc.update_preferences(prefs).unwrap();
    assert_eq!(
        updated.dismissed_public_announcements,
        vec!["pub-1:100".to_string(), "pub-2:200".to_string()]
    );

    task.await.unwrap();
}

fn named_nodes(first: &str, second: &str, second_id: &str, remark: &str) -> String {
    json!({"config_ready":true, "items":[
        {"profile_id":"hk-a","server_id":"hk","server_name":"香港一号","inbound_tag":"tuic-in","protocol":"tuic","enabled":true,"status":"applied","client_name":first,"outbound_tag":first},
        {"profile_id":second_id,"server_id":"hk","server_name":"香港一号","inbound_tag":"vl-in","protocol":"vless","enabled":true,"status":"applied","client_name":remark,"outbound_tag":second,"note":TOKEN}
    ]}).to_string()
}

#[tokio::test]
async fn public_remarks_follow_profile_ids_after_restart_renumber_clear_and_reuse() {
    let name = "香港 · 日常";
    let numbered = "香港 · 日常 (2)";
    let old = VALID.replace("香港 01", name).replace("香港 02", numbered);
    let cleared = VALID
        .replace("香港 01", numbered)
        .replace("香港 02", "hk-vless-alice");
    let (base, server) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, named_nodes(name, numbered, "hk-b", name)),
        (CONFIG, 200, old),
        (ME, 200, account_reply()), // pre-connect quota check
        (ME, 200, account_reply()),
        (
            NODES,
            200,
            named_nodes(numbered, "hk-vless-alice", "hk-b", ""),
        ),
        (CONFIG, 200, cleared.clone()),
        (ME, 200, account_reply()),
        (
            NODES,
            200,
            named_nodes(numbered, "hk-vless-alice", "hk-c", ""),
        ),
        (CONFIG, 200, cleared),
        (ME, 200, account_reply()),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    let preview = svc
        .preview_portal_login(base, "alice".into(), " test ".into(), None)
        .await
        .unwrap();
    assert_eq!(
        preview.summary.nodes[1]
            .portal
            .as_ref()
            .unwrap()
            .display_name,
        numbered
    );
    let staged = svc
        .stage_rules(preview.preview_id, preview.raw_sha256, false)
        .await
        .unwrap();
    let profile = svc
        .commit_profile(staged.staged_id, "work".into(), None, true)
        .unwrap();
    svc.select_node(None, "节点 选择".into(), numbered.into())
        .await
        .unwrap();
    svc.update_preferences(chengliu_contract::UserPreferences {
        portal_auto_save: true,
        ..Default::default()
    })
    .unwrap();
    drop(svc);
    let svc = service(&dir);
    let id = &profile.id;
    svc.connect(id.clone(), 1).await.unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(3), async {
        while !svc.get_snapshot().system_proxy_active {
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(svc.get_snapshot().active_node.as_deref(), Some(numbered));
    let overview = serde_json::to_value(svc.portal_overview(id).await.unwrap()).unwrap();
    assert_eq!(overview["nodes"][1]["profile_id"], "hk-b");
    assert_eq!(overview["nodes"][1]["client_name"], "");
    assert!(!overview.to_string().contains(TOKEN));
    svc.sync_portal_config(id, 1).await.unwrap();
    // Until reconnect the active selector still uses the old names.
    let sid = svc.get_snapshot().session_id;
    let switched = svc
        .select_node(sid.clone(), "节点 选择".into(), name.into())
        .await
        .unwrap();
    assert_eq!(switched.active_node.as_deref(), Some(name));
    assert_eq!(
        switched.profiles[0].preferred_node.as_deref(),
        Some(numbered)
    );
    svc.select_node(sid.clone(), "节点 选择".into(), numbered.into())
        .await
        .unwrap();
    let snap = svc.disconnect(sid).await.unwrap();
    assert_eq!(snap.profiles[0].revision, 2);
    assert_eq!(snap.preferred_node.as_deref(), Some("hk-vless-alice"));
    assert_eq!(
        snap.profiles[0].nodes[1]
            .portal
            .as_ref()
            .unwrap()
            .display_name,
        "香港一号 · vl-in"
    );
    svc.portal_overview(id).await.unwrap();
    svc.sync_portal_config(id, 2).await.unwrap();
    let snap = svc.get_snapshot();
    assert!(snap.profiles[0].requires_node_selection);
    assert_eq!(snap.preferred_node, None);
    assert_eq!(
        svc.connect(id.clone(), 2).await.unwrap_err().code,
        ErrorCode::SelectorMemberMissing
    );
    let selected = svc
        .select_node(None, "节点 选择".into(), numbered.into())
        .await
        .unwrap();
    assert_eq!(selected.preferred_node.as_deref(), Some(numbered));
    assert!(!selected.profiles[0].requires_node_selection);
    server.await.unwrap();
}

#[tokio::test]
async fn cached_config_learns_remarks_and_retries_inconsistent_exports_only_once() {
    let (base, server) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
        (ME, 200, account_reply()),
        (NODES, 200, named_nodes("香港 01", "香港 02", "hk-b", "")),
        (CONFIG, 304, String::new()),
        (ME, 200, account_reply()),
        (NODES, 200, named_nodes("香港 01", "new", "hk-b", "new")),
        (CONFIG, 304, String::new()),
        (ME, 200, account_reply()),
        (NODES, 200, named_nodes("香港 01", "new", "hk-b", "new")),
        (CONFIG, 200, VALID.into()),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    let preview = svc
        .preview_portal_login(base, "alice".into(), " test ".into(), None)
        .await
        .unwrap();
    let staged = svc
        .stage_rules(preview.preview_id, preview.raw_sha256, false)
        .await
        .unwrap();
    let id = svc
        .commit_profile(staged.staged_id, "work".into(), None, true)
        .unwrap()
        .id;
    svc.portal_overview(&id).await.unwrap();
    svc.sync_portal_config(&id, 1).await.unwrap();
    let saved = service(&dir).get_snapshot();
    assert_eq!(
        saved.profiles[0].nodes[1]
            .portal
            .as_ref()
            .unwrap()
            .display_name,
        "香港一号 · vl-in"
    );
    svc.portal_overview(&id).await.unwrap();
    let err = svc.sync_portal_config(&id, 1).await.unwrap_err();
    assert!(err.user_message.contains("重新选择"));
    assert_eq!(svc.get_snapshot().profiles[0].revision, 1);
    server.await.unwrap();
}

#[tokio::test]
async fn subscription_replacement_only_updates_the_exact_old_source_after_confirmation() {
    const OLD: &str = "/api/v1/portal/sub/0123456789012345678901234567890123456789012";
    const NEW: &str = "/api/v1/portal/sub/abcdefghijklmnopqrstuvwxyz12345678901234567";
    const OLD_REQUEST: &str =
        "GET /api/v1/portal/sub/0123456789012345678901234567890123456789012 HTTP/1.1";
    let link =
        |path: &str| json!({"active":true, "sub_url":format!("{{CENTER}}{path}")}).to_string();
    let (base, server) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
        (OLD_REQUEST, 200, VALID.into()),
        (OLD_REQUEST, 403, TOKEN.into()),
        ("GET /api/v1/portal/config-link HTTP/1.1", 200, link(OLD)),
        ("POST /api/v1/portal/config-link HTTP/1.1", 200, link(NEW)),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    let preview = svc
        .preview_portal_login(base.clone(), "alice".into(), " test ".into(), None)
        .await
        .unwrap();
    let staged = svc
        .stage_rules(preview.preview_id, preview.raw_sha256, false)
        .await
        .unwrap();
    let id = svc
        .commit_profile(staged.staged_id, "work".into(), None, true)
        .unwrap()
        .id;
    let p = svc
        .preview_import_url(format!("{base}{OLD}"), true, None)
        .await
        .unwrap();
    let st = svc
        .stage_rules(p.preview_id, p.raw_sha256, false)
        .await
        .unwrap();
    let remote = svc
        .commit_profile(st.staged_id, "remote".into(), None, false)
        .unwrap();
    let err = svc
        .refresh_profile_preview(remote.id.clone(), true)
        .await
        .unwrap_err();
    assert_eq!(err.user_message, "授权或配置已改变，请重新生成订阅");
    let result = svc
        .portal_link(&id, "create", 7, Some(5), None)
        .await
        .unwrap();
    assert_eq!(result["updated_subscriptions"], 1);
    assert!(!result.to_string().contains(NEW));
    let store = ProfileStore::new(dir.path().to_owned()).unwrap();
    assert_eq!(
        store.read_source_url(&remote.id).unwrap(),
        Some(format!("{base}{NEW}"))
    );
    server.await.unwrap();
}

#[tokio::test]
async fn dns_whitelist_uses_bearer_identity_and_rejects_stale_writes() {
    const GET: &str = "GET /api/v1/portal/dns-whitelist HTTP/1.1";
    const PUT: &str = "PUT /api/v1/portal/dns-whitelist HTTP/1.1";
    let saved = json!({"revision":"1","domains":["office.example"],"ip_cidrs":["192.0.2.5/32"]});
    let (base, server) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
        (
            GET,
            200,
            json!({"revision":"0","domains":[],"ip_cidrs":[]}).to_string(),
        ),
        (PUT, 200, saved.to_string()),
        (PUT, 409, TOKEN.into()),
        (GET, 404, TOKEN.into()),
        (GET, 401, TOKEN.into()),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    let preview = svc
        .preview_portal_login(base, "alice".into(), " test ".into(), None)
        .await
        .unwrap();
    let staged = svc
        .stage_rules(preview.preview_id, preview.raw_sha256, false)
        .await
        .unwrap();
    let id = svc
        .commit_profile(staged.staged_id, "work".into(), None, true)
        .unwrap()
        .id;
    let read = || svc.portal_dns_whitelist(&id, None, vec![], vec![]);
    let write = || {
        svc.portal_dns_whitelist(
            &id,
            Some("0".into()),
            vec!["office.example".into()],
            vec!["192.0.2.5/32".into()],
        )
    };
    assert_eq!(read().await.unwrap().revision, "0");
    assert_eq!(serde_json::to_value(write().await.unwrap()).unwrap(), saved);
    let conflict = write().await.err().unwrap();
    assert_eq!(conflict.code, ErrorCode::RevisionConflict);
    assert!(!conflict.user_message.contains(TOKEN));
    assert!(read()
        .await
        .err()
        .unwrap()
        .user_message
        .contains("升级后台"));
    assert_eq!(
        read().await.err().unwrap().code,
        ErrorCode::PortalSessionExpired
    );
    assert!(svc.get_snapshot().portal_profile_id.is_none());
    server.await.unwrap();
}

#[tokio::test]
async fn connect_does_not_stall_behind_slow_portal_overview() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let (me_reached_tx, me_reached_rx) = tokio::sync::oneshot::channel::<()>();
    let (release_tx, release_rx) = tokio::sync::oneshot::channel::<()>();
    let server = tokio::spawn(async move {
        let setup = [
            (CHECK, STATUS.to_owned()),
            (LOGIN, login_reply()),
            (ME, account_reply()),
            (NODES, node_reply()),
            (CONFIG, VALID.to_owned()),
        ];
        for (expected, body) in setup {
            let (socket, _) = listener.accept().await.unwrap();
            let mut stream = BufReader::new(socket);
            let mut line = String::new();
            stream.read_line(&mut line).await.unwrap();
            assert_eq!(line.trim(), expected);
            let mut size = 0usize;
            loop {
                line.clear();
                stream.read_line(&mut line).await.unwrap();
                if line.trim().is_empty() {
                    break;
                }
                if let Some((k, v)) = line.split_once(':') {
                    if k.eq_ignore_ascii_case("content-length") {
                        size = v.trim().parse().unwrap();
                    }
                }
            }
            let mut req_body = vec![0; size];
            stream.read_exact(&mut req_body).await.unwrap();
            let reply = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            stream.write_all(reply.as_bytes()).await.unwrap();
        }
        // Hold the overview /me request open (simulating a TCP stall across TUN teardown).
        let (socket, _) = listener.accept().await.unwrap();
        let mut stream = BufReader::new(socket);
        let mut line = String::new();
        stream.read_line(&mut line).await.unwrap();
        assert_eq!(line.trim(), ME);
        loop {
            line.clear();
            stream.read_line(&mut line).await.unwrap();
            if line.trim().is_empty() {
                break;
            }
        }
        let _ = me_reached_tx.send(());
        let _ = release_rx.await;
        let body = account_reply();
        let reply = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        let _ = stream.write_all(reply.as_bytes()).await;
    });

    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    let preview = svc
        .preview_portal_login(base, "alice".into(), " test ".into(), None)
        .await
        .unwrap();
    let staged = svc
        .stage_rules(preview.preview_id, preview.raw_sha256, false)
        .await
        .unwrap();
    let id = svc
        .commit_profile(staged.staged_id, "Portal".into(), None, true)
        .unwrap()
        .id;

    let svc_bg = Arc::clone(&svc);
    let id_bg = id.clone();
    let overview_task = tokio::spawn(async move { svc_bg.portal_overview(&id_bg).await });
    me_reached_rx.await.unwrap();

    // connect() must bound its wait on portal_quota and proceed instead of hanging for 15–30s.
    let started = std::time::Instant::now();
    svc.connect(id, 1).await.unwrap();
    assert!(
        started.elapsed() < std::time::Duration::from_secs(2),
        "connect() stalled behind slow portal_overview for {:?}",
        started.elapsed()
    );
    svc.disconnect(None).await.unwrap();
    let _ = release_tx.send(());
    overview_task.abort();
    server.abort();
}
