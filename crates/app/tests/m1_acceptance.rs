use chengliu_app::{AppConfig, AppService, FakeKernelRuntime};
use chengliu_contract::{AppError, ConnectionPhase, ErrorCode, ErrorStage};
use chengliu_storage::ProfileStore;
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

const STRUCTURE_ONLY: &str = include_str!("../../../docs/examples/structure-only.json");
const VALID_MINIMAL: &str = include_str!("../../../tests/fixtures/valid_minimal.json");
const MALICIOUS_DUP: &str = include_str!("../../../tests/fixtures/malicious_dup_key.json");
const MALICIOUS_WHITELIST: &str = include_str!("../../../tests/fixtures/malicious_whitelist.json");

type Routes = Arc<Mutex<HashMap<String, (u16, String, Vec<u8>, Option<String>)>>>;

struct MockHttp {
    addr: String,
    routes: Routes,
}

impl MockHttp {
    async fn start() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let routes: Routes = Arc::new(Mutex::new(HashMap::new()));
        let routes_bg = Arc::clone(&routes);

        tokio::spawn(async move {
            while let Ok((mut sock, _)) = listener.accept().await {
                let routes_req = Arc::clone(&routes_bg);
                tokio::spawn(async move {
                    let mut buf = [0u8; 4096];
                    let n = match sock.read(&mut buf).await {
                        Ok(n) if n > 0 => n,
                        _ => return,
                    };
                    let req = String::from_utf8_lossy(&buf[..n]);
                    let path = req
                        .lines()
                        .next()
                        .and_then(|l| l.split_whitespace().nth(1))
                        .unwrap_or("/")
                        .to_string();

                    let entry = routes_req.lock().unwrap().get(&path).cloned();
                    let (status, ct, body, loc) = entry.unwrap_or((
                        404,
                        "text/plain".to_string(),
                        b"not found".to_vec(),
                        None,
                    ));
                    let mut header = format!(
                        "HTTP/1.1 {status} OK\r\nContent-Type: {ct}\r\nContent-Length: {}\r\nConnection: close\r\n",
                        body.len()
                    );
                    if let Some(l) = loc {
                        header.push_str(&format!("Location: {l}\r\n"));
                    }
                    header.push_str("\r\n");
                    let _ = sock.write_all(header.as_bytes()).await;
                    let _ = sock.write_all(&body).await;
                });
            }
        });

        Self {
            addr: format!("http://127.0.0.1:{port}"),
            routes,
        }
    }

    fn set(&self, path: &str, status: u16, ct: &str, body: Vec<u8>, loc: Option<&str>) {
        self.routes.lock().unwrap().insert(
            path.to_string(),
            (status, ct.to_string(), body, loc.map(ToString::to_string)),
        );
    }
}

fn make_service(
    dir: &tempfile::TempDir,
    allow_loopback: bool,
) -> (Arc<AppService>, Arc<FakeKernelRuntime>) {
    let store = ProfileStore::new(dir.path().to_path_buf()).unwrap();
    let rt = Arc::new(FakeKernelRuntime::new());
    let svc = AppService::new(
        store,
        Arc::clone(&rt) as _,
        AppConfig {
            allow_loopback_urls_for_tests: allow_loopback,
            test_no_tun: true,
            assume_core_ready_for_tests: true,
            ..Default::default()
        },
    )
    .unwrap();
    (svc, rt)
}

#[tokio::test]
async fn c01_and_c02_preview_and_reject_malicious_configs() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, _) = make_service(&dir, false);

    // C01: structure-only.json preview
    let f1 = dir.path().join("structure-only.json");
    std::fs::write(&f1, STRUCTURE_ONLY).unwrap();
    let preview = svc
        .preview_import_file(f1.to_string_lossy().into_owned(), Some("日常分流".into()))
        .unwrap();
    assert!(preview.can_stage_rules);
    assert_eq!(preview.summary.node_count, 4);
    assert_eq!(preview.summary.http_client_count, 2);
    assert_eq!(preview.summary.dns_server_count, 3);
    assert_eq!(preview.summary.route_rule_count, 7);
    assert_eq!(preview.summary.rule_set_count, 12);
    assert!(preview.summary.nodes.iter().all(|n| n.tag != "local"));

    // C02: duplicate key rejected with field_path
    let f2 = dir.path().join("dup.json");
    std::fs::write(&f2, MALICIOUS_DUP).unwrap();
    let err = svc
        .preview_import_file(f2.to_string_lossy().into_owned(), None)
        .unwrap_err();
    assert_eq!(err.code, ErrorCode::JsonDuplicateKey);
    assert_eq!(err.field_path.as_deref(), Some("outbounds[0].tag"));

    // C02: whitelist blocked config cannot activate or stage, but can be saved-only
    let f3 = dir.path().join("wl.json");
    std::fs::write(&f3, MALICIOUS_WHITELIST).unwrap();
    let wl_preview = svc
        .preview_import_file(f3.to_string_lossy().into_owned(), Some("受限样例".into()))
        .unwrap();
    assert!(!wl_preview.can_stage_rules);
    assert!(!wl_preview.summary.blocking_issues.is_empty());
    let stage_err = svc
        .stage_rules(
            wl_preview.preview_id.clone(),
            wl_preview.raw_sha256.clone(),
            true,
        )
        .await
        .unwrap_err();
    assert_eq!(stage_err.code, ErrorCode::WhitelistBlocked);
    let saved = svc
        .save_preview_only(wl_preview.preview_id, "受限样例".into())
        .unwrap();
    assert!(!saved.can_activate);
    assert!(!saved.is_active);
}

#[tokio::test]
async fn c03_and_c04_http_guards_ssrf_and_partial_ruleset_atomicity() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, _) = make_service(&dir, true);
    let server = MockHttp::start().await;

    // C03-1: Plain HTTP URL is accepted directly without plaintext consent or HTTP risk warnings
    server.set(
        "/cfg.json",
        200,
        "application/json",
        VALID_MINIMAL.as_bytes().to_vec(),
        None,
    );
    let http_prev = svc
        .preview_import_url(format!("{}/cfg.json", server.addr), false, None)
        .await
        .unwrap();
    assert!(http_prev.source_is_http);
    assert!(!http_prev.risks.iter().any(|r| r.contains("HTTP") || r.contains("明文")));
    assert!(
        !http_prev
            .summary
            .warnings
            .iter()
            .any(|w| w.contains("HTTP") || w.contains("明文"))
    );

    // C03-2: HTML login page blocked
    server.set(
        "/login",
        200,
        "text/html",
        b"<!DOCTYPE html><html><body>Sign in</body></html>".to_vec(),
        None,
    );
    let err = svc
        .preview_import_url(format!("{}/login", server.addr), true, None)
        .await
        .unwrap_err();
    assert_eq!(err.code, ErrorCode::InputHtmlResponse);

    // C03-3: Redirect to cloud metadata / private IP blocked (SSRF)
    server.set(
        "/ssrf",
        302,
        "text/plain",
        Vec::new(),
        Some("http://169.254.169.254/latest/meta-data/"),
    );
    let err = svc
        .preview_import_url(format!("{}/ssrf", server.addr), true, None)
        .await
        .unwrap_err();
    assert_eq!(err.code, ErrorCode::UrlSsrfBlocked);

    // C04: 12 rules where 12th fails -> staging aborts and does not commit partial snapshot
    let mut cfg_with_12 = STRUCTURE_ONLY.replace("http://rules.example.invalid", &server.addr);
    for i in 1..=11 {
        let mut srs = b"SRS\x01".to_vec();
        srs.extend_from_slice(format!("rule-{i}").as_bytes());
        server.set(
            &format!("/r{i:02}.srs"),
            200,
            "application/octet-stream",
            srs,
            None,
        );
    }
    server.set(
        "/r12.srs",
        500,
        "text/plain",
        b"server error".to_vec(),
        None,
    );
    server.set(
        "/full.json",
        200,
        "application/json",
        cfg_with_12.as_bytes().to_vec(),
        None,
    );

    let prev = svc
        .preview_import_url(
            format!("{}/full.json", server.addr),
            false,
            Some("规则集配置".into()),
        )
        .await
        .unwrap();
    assert!(!prev.risks.iter().any(|r| r.contains("HTTP") || r.contains("明文")));
    assert!(
        !prev
            .summary
            .warnings
            .iter()
            .any(|w| w.contains("HTTP") || w.contains("明文"))
    );

    // Stale consent digest rejected
    let err = svc
        .stage_rules(prev.preview_id.clone(), "wrong-sha".into(), false)
        .await
        .unwrap_err();
    assert_eq!(err.code, ErrorCode::RuleSetConsentStale);

    // 12th rule fails -> partial failure, nothing committed (no HTTP rule consent error)
    let err = svc
        .stage_rules(prev.preview_id.clone(), prev.raw_sha256.clone(), false)
        .await
        .unwrap_err();
    assert_eq!(err.code, ErrorCode::RuleSetPartialFailure);
    assert!(svc.get_snapshot().profiles.is_empty());

    // Now fix 12th rule -> staging succeeds & commits rev 1 without requiring HTTP consent
    server.set(
        "/r12.srs",
        200,
        "application/octet-stream",
        b"SRS\x01rule-12-v1".to_vec(),
        None,
    );
    let staged = svc
        .stage_rules(prev.preview_id.clone(), prev.raw_sha256.clone(), false)
        .await
        .unwrap();
    assert_eq!(staged.staged_count, 12);
    assert!(staged.kernel_check_passed);
    let committed = svc
        .commit_profile(staged.staged_id, "规则集配置".into(), None, true)
        .unwrap();
    assert_eq!(committed.revision, 1);

    // Now change ONLY rule 12 content -> refresh detects changed_rules == ["r12"]!
    server.set(
        "/r12.srs",
        200,
        "application/octet-stream",
        b"SRS\x01rule-12-v2-changed".to_vec(),
        None,
    );
    let refresh_prev = svc
        .refresh_profile_preview(committed.id.clone(), false)
        .await
        .unwrap();
    assert!(!refresh_prev.risks.iter().any(|r| r.contains("HTTP") || r.contains("明文")));
    let refresh_staged = svc
        .stage_rules(refresh_prev.preview_id, refresh_prev.raw_sha256, false)
        .await
        .unwrap();
    assert_eq!(refresh_staged.changed_rules, vec!["r12".to_string()]);
    cfg_with_12.clear();
    let _ = cfg_with_12;
}

#[tokio::test]
async fn w01_w02_r01_p01_connect_cancel_switch_rollback_and_secret_redaction() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, rt) = make_service(&dir, true);

    // P01: Inject secret markers into config and URL
    let secret_marker_pw = "ULTRA_SECRET_PW_99182";
    let secret_marker_uuid = "550e8400-e29b-41d4-a716-446655440000";
    let config_with_secrets = VALID_MINIMAL
        .replace("dummy-not-a-secret", secret_marker_pw)
        .replace("00000000-0000-4000-8000-000000000001", secret_marker_uuid);
    let f = dir.path().join("p01.json");
    std::fs::write(&f, &config_with_secrets).unwrap();

    let prev = svc
        .preview_import_file(f.to_string_lossy().into_owned(), Some("日常分流".into()))
        .unwrap();
    let staged = svc
        .stage_rules(prev.preview_id, prev.raw_sha256, true)
        .await
        .unwrap();
    let p = svc
        .commit_profile(staged.staged_id, "日常分流".into(), None, true)
        .unwrap();

    // W01: Cancel in-flight delayed start -> late start must not leave connected
    *rt.start_delay_ms.lock().unwrap() = 250;
    let op_cancel = svc.connect(p.id.clone(), 1).await.unwrap();
    // Duplicate connect reuses same operation id
    let op_dup = svc.connect(p.id.clone(), 1).await.unwrap();
    assert_eq!(op_cancel, op_dup);
    svc.cancel_operation(op_cancel).await.unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(350)).await;
    assert_eq!(svc.get_snapshot().phase, ConnectionPhase::Disconnected);
    assert!(rt.running_session.lock().unwrap().is_none());

    // W01: UAC denial returns cleanly to Disconnected
    *rt.start_delay_ms.lock().unwrap() = 0;
    *rt.fail_start.lock().unwrap() = Some(AppError::new(
        ErrorCode::ElevationDenied,
        ErrorStage::Privilege,
        "未获得创建虚拟网卡的权限。网络设置未更改。",
    ));
    svc.connect(p.id.clone(), 1).await.unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(80)).await;
    assert_eq!(svc.get_snapshot().phase, ConnectionPhase::Disconnected);

    // Normal connect -> rev 1 becomes last_good_revision
    *rt.fail_start.lock().unwrap() = None;
    svc.connect(p.id.clone(), 1).await.unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(80)).await;
    let snap = svc.get_snapshot();
    assert_eq!(snap.phase, ConnectionPhase::Connected);
    assert_eq!(snap.active_node.as_deref(), Some("香港 01"));
    assert_eq!(snap.profiles[0].last_good_revision, Some(1));

    // W02: Live switch to Chinese + space node name ("香港 02")
    let after_switch = svc
        .select_node(
            snap.session_id.clone(),
            "节点 选择".into(),
            "香港 02".into(),
        )
        .await
        .unwrap();
    assert_eq!(after_switch.active_node.as_deref(), Some("香港 02"));

    // W02: Simulate ControlApiLost -> rates become None (never 0!)
    *rt.force_api_lost.lock().unwrap() = true;
    tokio::time::sleep(std::time::Duration::from_millis(1200)).await;
    let lost_snap = svc.get_snapshot();
    assert_eq!(lost_snap.phase, ConnectionPhase::ControlApiLost);
    assert!(lost_snap.download_bps.is_none());
    assert!(lost_snap.upload_bps.is_none());

    // Recover API via resync
    *rt.force_api_lost.lock().unwrap() = false;
    let resynced = svc.resync_session().await.unwrap();
    assert_eq!(resynced.phase, ConnectionPhase::Connected);

    // Disconnect cleanly
    let disc = svc.disconnect(resynced.session_id).await.unwrap();
    assert_eq!(disc.phase, ConnectionPhase::Disconnected);

    // R01: Commit rev 2, fail start on rev 2, then rollback to rev 1
    let p2_prev = svc
        .refresh_profile_preview(p.id.clone(), true)
        .await
        .unwrap();
    let p2_stg = svc
        .stage_rules(p2_prev.preview_id, p2_prev.raw_sha256, true)
        .await
        .unwrap();
    let rev2 = svc
        .commit_profile(p2_stg.staged_id, "日常分流".into(), Some(1), true)
        .unwrap();
    assert_eq!(rev2.revision, 2);
    assert!(rev2.has_rollback);
    *rt.fail_start.lock().unwrap() = Some(AppError::new(
        ErrorCode::ReadinessTimeout,
        ErrorStage::Readiness,
        "模拟新配置启动失败",
    ));
    svc.connect(p.id.clone(), 2).await.unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(3), async {
        loop {
            let status = svc.get_snapshot();
            if status.phase == ConnectionPhase::Failed && !status.cleanup_required {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(
        svc.rollback_profile_checked(p.id.clone(), Some(3), None)
            .unwrap_err()
            .code,
        ErrorCode::RevisionConflict
    );
    let rolled = svc
        .rollback_profile_checked(p.id.clone(), Some(2), Some("香港 02".into()))
        .unwrap();
    assert_eq!(rolled.preferred_node.as_deref(), Some("香港 02"));
    assert_eq!(rolled.revision, 1);

    // P01: Assert ZERO occurrences of secret markers in logs, exported summary, or index.json!
    let exported = svc.export_sanitized_logs();
    let index_on_disk = std::fs::read_to_string(dir.path().join("index.json")).unwrap();
    let snap_json = serde_json::to_string(&svc.get_snapshot()).unwrap();
    for haystack in [&exported, &index_on_disk, &snap_json] {
        assert!(!haystack.contains(secret_marker_pw), "password leaked!");
        assert!(!haystack.contains(secret_marker_uuid), "uuid leaked!");
    }
    #[cfg(windows)]
    {
        // Even the stored DPAPI blob on disk must not contain plaintext markers
        let dpapi_blob = std::fs::read(
            dir.path()
                .join("profiles")
                .join(&p.id)
                .join("rev-1.raw.dpapi"),
        )
        .unwrap();
        assert!(!String::from_utf8_lossy(&dpapi_blob).contains(secret_marker_pw));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let raw_path = dir
            .path()
            .join("profiles")
            .join(&p.id)
            .join("rev-1.raw.secret");
        let mode = std::fs::metadata(&raw_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }
}

#[tokio::test]
async fn refresh_with_replaced_nodes_obeys_running_membership() {
    let dir = tempfile::tempdir().unwrap();
    let (svc, _) = make_service(&dir, true);
    let server = MockHttp::start().await;
    server.set(
        "/live",
        200,
        "application/json",
        VALID_MINIMAL.as_bytes().to_vec(),
        None,
    );
    let preview = svc
        .preview_import_url(format!("{}/live", server.addr), true, None)
        .await
        .unwrap();
    let staged = svc
        .stage_rules(preview.preview_id, preview.raw_sha256, true)
        .await
        .unwrap();
    let profile = svc
        .commit_profile(staged.staged_id, "test".into(), None, true)
        .unwrap();
    svc.connect(profile.id.clone(), 1).await.unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(3), async {
        while svc.get_snapshot().phase != ConnectionPhase::Connected {
            tokio::task::yield_now().await
        }
    })
    .await
    .unwrap();
    server.set(
        "/live",
        200,
        "application/json",
        VALID_MINIMAL.replace("香港 02", "新节点").into_bytes(),
        None,
    );
    let preview = svc.refresh_profile_preview(profile.id, true).await.unwrap();
    let staged = svc
        .stage_rules(preview.preview_id, preview.raw_sha256, true)
        .await
        .unwrap();
    svc.commit_profile(staged.staged_id, "test".into(), Some(1), false)
        .unwrap();
    let sid = svc.get_snapshot().session_id;
    assert_eq!(
        svc.select_node(sid.clone(), "节点 选择".into(), "新节点".into())
            .await
            .unwrap_err()
            .code,
        ErrorCode::SelectorMemberMissing
    );
    let selected = svc
        .select_node(sid.clone(), "节点 选择".into(), "香港 02".into())
        .await
        .unwrap();
    assert_eq!(selected.active_node.as_deref(), Some("香港 02"));
    let snap = svc.disconnect(sid).await.unwrap();
    assert_ne!(snap.preferred_node.as_deref(), Some("香港 02"));
    svc.select_node(None, "节点 选择".into(), "新节点".into())
        .await
        .unwrap();
}
