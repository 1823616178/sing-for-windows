use chengliu_app::{AppConfig, AppService, FakeKernelRuntime};
use chengliu_contract::{ErrorCode, ProfileSourceKind};
use chengliu_windows_runtime::ProfileStore;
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
                if expected.contains("/profile ") {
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
            } else if expected.contains("/register ") {
                assert!(auth.is_none());
                let posted: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
                if status == 429 {
                    assert_eq!(
                        posted,
                        json!({"name":"alice","password":" example9! ","display_name":"Alice"})
                    );
                } else {
                    assert_eq!(
                        posted,
                        json!({"name":"alice","password":" example9! ","display_name":"Alice","invite":"join-me"})
                    );
                }
            } else if expected.contains("/status ") {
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
            let reply = format!("HTTP/1.1 {status} OK\r\nRetry-After: 300\r\nLocation: /redirected\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",body.len());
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
    assert!(register()
        .await
        .err()
        .unwrap()
        .user_message
        .contains("邀请码"));
    assert!(register().await.unwrap().pending);
    assert!(!register().await.unwrap().pending);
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
    assert!(svc.portal_logout(&id).await.unwrap().revoked);
    drop(svc);
    let svc = service(&dir);
    assert_eq!(
        svc.portal_devices(&id).await.err().unwrap().code,
        ErrorCode::PortalSignedOut
    );
    assert_eq!(svc.get_snapshot().profiles[0].revision, 1);
    let store = ProfileStore::new(dir.path().to_owned()).unwrap();
    let stored: serde_json::Value = store.read_portal_session(&id).unwrap();
    assert_eq!(stored["access_token"], "");
    task.await.unwrap();
}

const CHECK: &str = "GET /api/v1/portal/status HTTP/1.1";
const LOGIN: &str = "POST /api/v1/portal/login HTTP/1.1";

#[tokio::test]
async fn login_preview_commit_restart_refresh_and_reauthenticate() {
    let (base, server) = mock(vec![
        (CHECK, 200, STATUS.into()),
        (LOGIN, 200, login_reply()),
        (ME, 200, account_reply()),
        (NODES, 200, node_reply()),
        (CONFIG, 200, VALID.into()),
        (CONFIG, 200, VALID.into()),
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
    assert!(err.user_message.contains("原中心"));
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
    assert!(preview.risks.iter().any(|r| r.contains("明文 HTTP")));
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
            "未启用",
        ),
        (
            vec![(CHECK, 200, STATUS.into()), (LOGIN, 401, TOKEN.into())],
            "密码错误",
        ),
        (
            vec![
                (CHECK, 200, STATUS.into()),
                (LOGIN, 200, login_reply()),
                (ME, 200, account_reply()),
                (NODES, 200, node_reply()),
                (CONFIG, 409, TOKEN.into()),
                ("POST /api/v1/portal/logout HTTP/1.1", 200, "{}".into()),
            ],
            "用户组",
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
async fn registration_omits_empty_invite_and_respects_retry_after() {
    let (base, task) = mock(vec![
        (CHECK, 200, r#"{"enabled":false}"#.into()),
        (CHECK, 200, STATUS.into()),
        ("POST /api/v1/portal/register HTTP/1.1", 429, "{}".into()),
    ])
    .await;
    let dir = tempfile::tempdir().unwrap();
    let svc = service(&dir);
    for msg in ["未启用", "300 秒"] {
        let err = svc
            .portal_register(&base, "alice", " example9! ", "Alice", " ")
            .await
            .err()
            .unwrap();
        assert!(err.user_message.contains(msg));
    }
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
    assert!(err.user_message.contains("发布"));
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
        let result = svc.portal_link(&id, op, 7, Some(5)).await.unwrap();
        assert!(result.get("sub_url").is_none());
    }
    assert!(
        svc.portal_link(&id, "copy", 7, None).await.unwrap()["sub_url"]
            .as_str()
            .is_some()
    );
    assert!(svc.portal_link(&id, "copy", 7, None).await.is_err());
    assert_eq!(
        svc.portal_link(&id, "revoke", 7, None).await.unwrap()["active"],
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
    assert_eq!(
        svc.portal_devices(&id).await.err().unwrap().code,
        ErrorCode::PortalSignedOut
    );
    assert!(svc.deactivate_profile("wrong").await.is_err());
    assert!(svc
        .deactivate_profile(&id)
        .await
        .unwrap()
        .active_profile_id
        .is_none());
    assert!(svc.delete_profile(id).unwrap().profiles.is_empty());
    task.await.unwrap();
}
