use chengliu_contract::{
    ErrorCode, HelperRequest, HelperResponse, LocalProxyRoutingMode, ProxyMode,
    DEFAULT_LOCAL_PROXY_PORT,
};
use chengliu_core_dist::{
    download_official_zip, run_kernel_check, verify_and_extract_zip, CURRENT_WINDOWS_AMD64,
};
use chengliu_domain::{analyze_config_bytes, materialize_runtime_config, RuntimeMaterializePlan};
use chengliu_windows_helper::win_net::{capture_network_baseline, verify_network_restored};
use chengliu_windows_runtime::{launch_helper, HelperLaunchMode, ProfileStore};
use sha2::{Digest, Sha256};
use std::path::PathBuf;
use std::time::Duration;
use tokio::sync::OnceCell;

const VALID_MINIMAL: &str = include_str!("../../../tests/fixtures/valid_minimal.json");
const STRUCTURE_ONLY: &str = include_str!("../../../docs/examples/structure-only.json");

#[path = "../../../tests/helper_binary.rs"]
mod helper_binary;
use helper_binary::helper_binary_path;

static OFFICIAL_ZIP_CACHE: OnceCell<PathBuf> = OnceCell::const_new();

// The two integration tests run concurrently. Keep the first download and
// rename atomic from the other test instead of racing on the shared cache.
async fn ensure_cached_official_zip() -> PathBuf {
    OFFICIAL_ZIP_CACHE
        .get_or_init(|| async {
            let manifest = &CURRENT_WINDOWS_AMD64;
            let repo_cache = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
                .join("../../target/core-cache")
                .join(manifest.zip_name);
            if repo_cache.is_file() {
                return repo_cache;
            }
            let cache_dir = std::env::temp_dir().join("chengliu-m0-official-cache");
            std::fs::create_dir_all(&cache_dir).unwrap();
            let zip_path = cache_dir.join(manifest.zip_name);
            if !zip_path.is_file() {
                download_official_zip(manifest, &zip_path, |_, _| {})
                    .await
                    .unwrap_or_else(|e| {
                        panic!(
                            "failed to download official sing-box v{} x64 ZIP: {e}",
                            manifest.version
                        )
                    });
            }
            zip_path
        })
        .await
        .clone()
}

#[tokio::test]
async fn ip_routing_passes_real_kernel_check_without_starting_network() {
    use chengliu_contract::{IpRouting, IpRule, IpTarget};
    let official_zip = ensure_cached_official_zip().await;
    let tmp = tempfile::tempdir().unwrap();
    let verified = verify_and_extract_zip(
        &CURRENT_WINDOWS_AMD64,
        &official_zip,
        &tmp.path().join("cores"),
    )
    .unwrap();
    let config = analyze_config_bytes(VALID_MINIMAL.as_bytes(), false).unwrap();
    for proxy_mode in [ProxyMode::Tun, ProxyMode::LocalProxy] {
        for enable_tun_ipv6 in [true, false] {
            if proxy_mode == ProxyMode::LocalProxy && !enable_tun_ipv6 {
                continue;
            }
            for fallback in [None, Some(IpTarget::Direct), Some(IpTarget::Proxy)] {
                let runtime = materialize_runtime_config(
                    &config,
                    &RuntimeMaterializePlan {
                        rule_local_paths: Default::default(),
                        cache_db_path: tmp.path().join("check.db").to_string_lossy().into_owned(),
                        clash_api_port: 19099,
                        clash_api_secret: "check-only".into(),
                        preferred_node: None,
                        tun_interface_override: None,
                        proxy_mode,
                        routing_mode: LocalProxyRoutingMode::Rule,
                        ip_routing: IpRouting {
                            rules: vec![
                                IpRule {
                                    cidr: "203.0.113.10".into(),
                                    target: IpTarget::Direct,
                                },
                                IpRule {
                                    cidr: "2001:db8::/32".into(),
                                    target: IpTarget::Proxy,
                                },
                            ],
                            fallback,
                        },
                        app_routing: Default::default(),
                        local_proxy_port: DEFAULT_LOCAL_PROXY_PORT,
                        enable_tun_ipv6,
                        tun_route_excludes: vec![
                            "192.168.1.0/24".into(),
                            "192.168.239.0/24".into(),
                        ],
                        test_no_tun: false,
                    },
                )
                .unwrap();
                let doc: serde_json::Value = serde_json::from_str(&runtime.json_text).unwrap();
                let rules = &doc["route"]["rules"];
                let start = if proxy_mode == ProxyMode::LocalProxy {
                    assert_eq!(rules[2]["clash_mode"], "global");
                    assert_eq!(rules[3]["clash_mode"], "direct");
                    assert_eq!(rules[6]["outbound"], doc["route"]["final"]);
                    4
                } else {
                    2
                };
                assert_eq!(rules[start]["ip_cidr"][0], "203.0.113.10/32");
                assert_eq!(rules[start + 1]["outbound"], "节点 选择");
                let file = tmp.path().join("check.json");
                std::fs::write(&file, runtime.json_text).unwrap();
                run_kernel_check(&verified.exe_path, &file).unwrap();
            }
        }
    }
}

#[tokio::test]
async fn app_routing_passes_real_kernel_check_without_starting_network() {
    use chengliu_contract::{AppMatchKind, AppRouting, AppRule, AppRuleTarget, IpTarget};
    let official_zip = ensure_cached_official_zip().await;
    let tmp = tempfile::tempdir().unwrap();
    let verified = verify_and_extract_zip(
        &CURRENT_WINDOWS_AMD64,
        &official_zip,
        &tmp.path().join("cores"),
    )
    .unwrap();
    let config = analyze_config_bytes(VALID_MINIMAL.as_bytes(), false).unwrap();
    for proxy_mode in [ProxyMode::Tun, ProxyMode::LocalProxy] {
        for fallback in [None, Some(IpTarget::Direct), Some(IpTarget::Proxy)] {
            let runtime = materialize_runtime_config(
                &config,
                &RuntimeMaterializePlan {
                    rule_local_paths: Default::default(),
                    cache_db_path: tmp
                        .path()
                        .join("app-check.db")
                        .to_string_lossy()
                        .into_owned(),
                    clash_api_port: 19098,
                    clash_api_secret: "check-only".into(),
                    preferred_node: None,
                    tun_interface_override: None,
                    proxy_mode,
                    routing_mode: LocalProxyRoutingMode::Rule,
                    ip_routing: Default::default(),
                    app_routing: AppRouting {
                        rules: vec![
                            AppRule {
                                value: "WeChat.exe".into(),
                                match_kind: AppMatchKind::ProcessName,
                                target: AppRuleTarget::Direct,
                                label: Some("微信".into()),
                            },
                            AppRule {
                                value: "chrome.exe".into(),
                                match_kind: AppMatchKind::ProcessName,
                                target: AppRuleTarget::Proxy,
                                label: Some("Chrome".into()),
                            },
                            AppRule {
                                value: r"C:\Program Files\Tracker\telemetry.exe".into(),
                                match_kind: AppMatchKind::ProcessPath,
                                target: AppRuleTarget::Block,
                                label: None,
                            },
                        ],
                        fallback,
                    },
                    local_proxy_port: DEFAULT_LOCAL_PROXY_PORT,
                    enable_tun_ipv6: false,
                    tun_route_excludes: Vec::new(),
                    test_no_tun: false,
                },
            )
            .unwrap();
            let doc: serde_json::Value = serde_json::from_str(&runtime.json_text).unwrap();
            let rules = doc["route"]["rules"].as_array().unwrap();
            assert!(rules.iter().any(|r| {
                r["process_name"] == serde_json::json!(["WeChat.exe"])
                    && r["outbound"] == "direct"
            }));
            assert!(rules.iter().any(|r| {
                r["process_name"] == serde_json::json!(["chrome.exe"])
                    && r["outbound"] == "节点 选择"
            }));
            assert!(rules.iter().any(|r| {
                r["process_path"] == serde_json::json!([r"C:\Program Files\Tracker\telemetry.exe"])
                    && r["action"] == "reject"
            }));
            if fallback == Some(IpTarget::Direct) {
                assert_eq!(doc["route"]["final"], "direct");
            } else if fallback == Some(IpTarget::Proxy) {
                assert_eq!(doc["route"]["final"], "节点 选择");
            }
            let file = tmp.path().join("app-check.json");
            std::fs::write(&file, runtime.json_text).unwrap();
            run_kernel_check(&verified.exe_path, &file).unwrap();
        }
    }
}

#[tokio::test]
async fn m0_real_singbox_helper_ipc_job_clash_api_switch_and_crash_cleanup() {
    // 1. Download/reuse official sing-box v1.14.9 x64 ZIP, verify SHA-256, extract, verify version, and check structure-only.json.
    let official_zip = ensure_cached_official_zip().await;
    let tmp = tempfile::tempdir().unwrap();
    let local_cores = tmp.path().join("local-cores");
    let verified = verify_and_extract_zip(&CURRENT_WINDOWS_AMD64, &official_zip, &local_cores)
        .expect("official sing-box ZIP verification failed");
    assert_eq!(verified.version, CURRENT_WINDOWS_AMD64.version);
    assert_eq!(verified.arch, "amd64");
    assert!(verified.build_tags.iter().any(|t| t == "with_quic"));
    assert!(verified.build_tags.iter().any(|t| t == "with_clash_api"));

    let structure_path = tmp.path().join("structure-only.json");
    std::fs::write(&structure_path, STRUCTURE_ONLY).unwrap();
    run_kernel_check(&verified.exe_path, &structure_path)
        .expect("real sing-box.exe check failed on structure-only.json");

    // Check both generated variants with the real parser, without bringing up
    // a virtual adapter or changing the user's WinINet settings.
    let mut mixed: serde_json::Value = serde_json::from_str(VALID_MINIMAL).unwrap();
    mixed["inbounds"] =
        serde_json::json!([{"type":"mixed","tag":"in","listen":"127.0.0.1","listen_port":7890}]);
    mixed["outbounds"].as_array_mut().unwrap().rotate_right(1);
    mixed["route"] = serde_json::json!({"rules":[{"clash_mode":"global","domain":"one.example","outbound":"direct"}]});
    let config = analyze_config_bytes(mixed.to_string().as_bytes(), false).unwrap();
    for proxy_mode in [ProxyMode::Tun, ProxyMode::LocalProxy] {
        let runtime = materialize_runtime_config(
            &config,
            &RuntimeMaterializePlan {
                rule_local_paths: Default::default(),
                cache_db_path: tmp
                    .path()
                    .join("mode-check.db")
                    .to_string_lossy()
                    .into_owned(),
                clash_api_port: 19099,
                clash_api_secret: "check-only".into(),
                preferred_node: None,
                tun_interface_override: None,
                proxy_mode,
                routing_mode: LocalProxyRoutingMode::Rule,
                ip_routing: Default::default(),
            app_routing: Default::default(),
                local_proxy_port: DEFAULT_LOCAL_PROXY_PORT,
                enable_tun_ipv6: false,
                tun_route_excludes: vec!["192.168.1.0/24".into()],
                test_no_tun: false,
            },
        )
        .unwrap();
        let file = tmp.path().join("mode-check.json");
        std::fs::write(&file, runtime.json_text).unwrap();
        run_kernel_check(&verified.exe_path, &file).expect("generated runtime configuration");
    }

    let mut hy: serde_json::Value = serde_json::from_str(VALID_MINIMAL).unwrap();
    hy["outbounds"][1] = serde_json::json!({
        "type":"hysteria2", "tag":"香港 01", "server":"192.0.2.1","server_port":443,
        "password":"test-only","tls":{"enabled":true,"server_name":"example.invalid"},
        "obfs":{"type":"salamander","password":"test-obfs"}
    });
    let hy_path = tmp.path().join("hysteria2.json");
    std::fs::write(&hy_path, serde_json::to_vec(&hy).unwrap()).unwrap();
    run_kernel_check(&verified.exe_path, &hy_path).expect("Hysteria2 validation");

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
            expected_zip_sha256: CURRENT_WINDOWS_AMD64.zip_sha256.to_string(),
            expected_version: CURRENT_WINDOWS_AMD64.version.to_string(),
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
            assert_eq!(version, CURRENT_WINDOWS_AMD64.version);
            assert_eq!(arch, "amd64");
            assert_eq!(
                exe_sha256,
                CURRENT_WINDOWS_AMD64.exe_sha256.unwrap()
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
            core_version: CURRENT_WINDOWS_AMD64.version.to_string(),
            raw_config_path: raw_cfg_path.to_string_lossy().into_owned(),
            raw_config_sha256: "0000000000000000000000000000000000000000000000000000000000000000"
                .to_string(),
            staged_rules: Vec::new(),
            preferred_node: None,
            proxy_mode: ProxyMode::Tun,
            routing_mode: LocalProxyRoutingMode::Rule,
            ip_routing: Default::default(),
            app_routing: Default::default(),
            local_proxy_port: DEFAULT_LOCAL_PROXY_PORT,
            auto_set_system_proxy: false,
            bypass_local_addresses: true,
            trusted_rule_origin: None,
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
            core_version: CURRENT_WINDOWS_AMD64.version.to_string(),
            raw_config_path: raw_cfg_path.to_string_lossy().into_owned(),
            raw_config_sha256: raw_sha.clone(),
            staged_rules: Vec::new(),
            preferred_node: Some("香港 01".to_string()),
            proxy_mode: ProxyMode::Tun,
            routing_mode: LocalProxyRoutingMode::Rule,
            ip_routing: Default::default(),
            app_routing: Default::default(),
            local_proxy_port: DEFAULT_LOCAL_PROXY_PORT,
            auto_set_system_proxy: false,
            bypass_local_addresses: true,
            trusted_rule_origin: None,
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

    // Verify that a complete real /traffic frame crosses the helper IPC boundary.
    // An idle kernel reports valid zeros, whereas HTTP headers alone carry no sample.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    loop {
        tokio::time::sleep(Duration::from_millis(200)).await;
        let status = run_helper
            .client
            .send_request(&HelperRequest::QueryStatus {
                session_id: sid.to_string(),
            })
            .unwrap();
        match status {
            HelperResponse::StatusReport {
                alive,
                control_api_healthy,
                active_node,
                traffic_observed_at_ms,
                download_bps,
                upload_bps,
                ..
            } => {
                assert!(alive && control_api_healthy);
                assert_eq!(active_node.as_deref(), Some("香港 02"));
                assert_eq!(download_bps.is_some(), upload_bps.is_some());
                assert_eq!(download_bps.is_some(), traffic_observed_at_ms.is_some());
                if let Some(timestamp) = traffic_observed_at_ms {
                    assert!(timestamp > 0);
                    break;
                }
                assert!(tokio::time::Instant::now() < deadline, "no traffic frame");
            }
            other => panic!("unexpected QueryStatus response: {other:?}"),
        }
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
            assert!(
                graceful,
                "expected graceful Ctrl+Break shutdown of sing-box.exe!"
            );
            assert!(network_clean);
        }
        other => panic!("unexpected StopSession response: {other:?}"),
    }
    drop(run_helper);

    assert!(!protected_root.join("recovery.json").exists());
    assert!(!protected_root.join("sessions").join(sid).exists());
    assert!(
        !is_pid_running(kernel_pid),
        "orphan sing-box.exe left running!"
    );

    // 4. W04: Client crash / sudden pipe disconnect MUST automatically kill sing-box.exe & clean up!
    let sid_crash = "m0-crash-02";
    let mut crash_helper = launch_helper(&mode, &store, sid_crash).unwrap();
    let crash_start = crash_helper
        .client
        .send_request(&HelperRequest::StartSession {
            session_id: sid_crash.to_string(),
            profile_id: "prf-test".to_string(),
            revision: 1,
            core_version: CURRENT_WINDOWS_AMD64.version.to_string(),
            raw_config_path: raw_cfg_path.to_string_lossy().into_owned(),
            raw_config_sha256: raw_sha,
            staged_rules: Vec::new(),
            preferred_node: None,
            proxy_mode: ProxyMode::Tun,
            routing_mode: LocalProxyRoutingMode::Rule,
            ip_routing: Default::default(),
            app_routing: Default::default(),
            local_proxy_port: DEFAULT_LOCAL_PROXY_PORT,
            auto_set_system_proxy: false,
            bypass_local_addresses: true,
            trusted_rule_origin: None,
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
    assert!(
        cleaned,
        "helper failed to kill sing-box and clean up after pipe disconnect!"
    );

    // 5. LocalProxy mode on REAL sing-box.exe: loopback mixed port + live Rule <-> Global Clash API switching!
    let proxy_port = {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        l.local_addr().unwrap().port()
    };
    let sid_local = "m0-local-proxy-03";
    let mut local_helper = launch_helper(&mode, &store, sid_local).unwrap();
    let local_start = local_helper
        .client
        .send_request(&HelperRequest::StartSession {
            session_id: sid_local.to_string(),
            profile_id: "prf-test".to_string(),
            revision: 1,
            core_version: CURRENT_WINDOWS_AMD64.version.to_string(),
            raw_config_path: raw_cfg_path.to_string_lossy().into_owned(),
            raw_config_sha256: hex::encode(Sha256::digest(VALID_MINIMAL.as_bytes())),
            staged_rules: Vec::new(),
            preferred_node: Some("香港 01".to_string()),
            proxy_mode: ProxyMode::LocalProxy,
            routing_mode: LocalProxyRoutingMode::Rule,
            ip_routing: Default::default(),
            app_routing: Default::default(),
            local_proxy_port: proxy_port,
            auto_set_system_proxy: true,
            bypass_local_addresses: true,
            trusted_rule_origin: None,
            test_no_tun: true,
        })
        .unwrap();
    let local_pid = match local_start {
        HelperResponse::SessionStarted {
            kernel_pid,
            proxy_mode,
            routing_mode,
            local_proxy_port,
            system_proxy_active,
            ..
        } => {
            assert!(kernel_pid > 0);
            assert_eq!(proxy_mode, ProxyMode::LocalProxy);
            assert_eq!(routing_mode, Some(LocalProxyRoutingMode::Rule));
            assert_eq!(local_proxy_port, Some(proxy_port));
            assert!(system_proxy_active);
            kernel_pid
        }
        other => panic!("unexpected LocalProxy StartSession response: {other:?}"),
    };

    // Verify mixed inbound is actually accepting TCP connections on 127.0.0.1:<proxy_port>
    std::net::TcpStream::connect(("127.0.0.1", proxy_port))
        .expect("sing-box mixed inbound should accept loopback TCP");

    // Live switch Rule -> Global via Clash API PATCH /configs + readback
    match local_helper
        .client
        .send_request(&HelperRequest::SetRoutingMode {
            session_id: sid_local.to_string(),
            mode: LocalProxyRoutingMode::Global,
        })
        .unwrap()
    {
        HelperResponse::RoutingModeSet { mode, .. } => {
            assert_eq!(mode, LocalProxyRoutingMode::Global);
        }
        other => panic!("unexpected SetRoutingMode(Global) response: {other:?}"),
    }

    // Live switch Global -> Direct. The generated runtime config contains a
    // direct catch-all route and DNS rule, so this must remain a real core API
    // operation instead of a UI-only preference change.
    match local_helper
        .client
        .send_request(&HelperRequest::SetRoutingMode {
            session_id: sid_local.to_string(),
            mode: LocalProxyRoutingMode::Direct,
        })
        .unwrap()
    {
        HelperResponse::RoutingModeSet { mode, .. } => {
            assert_eq!(mode, LocalProxyRoutingMode::Direct);
        }
        other => panic!("unexpected SetRoutingMode(Direct) response: {other:?}"),
    }

    // Toggle simulated system proxy off, then check cached and forced status
    match local_helper
        .client
        .send_request(&HelperRequest::SetSystemProxy {
            session_id: sid_local.to_string(),
            enabled: false,
        })
        .unwrap()
    {
        HelperResponse::SystemProxyUpdated { enabled, .. } => assert!(!enabled),
        other => panic!("unexpected SetSystemProxy(false) response: {other:?}"),
    }

    // Background polling must see live control changes even during the cache TTL.
    assert!(matches!(
        local_helper
            .client
            .send_request(&HelperRequest::PollStatus {
                session_id: sid_local.to_owned(),
            })
            .unwrap(),
        HelperResponse::StatusReport {
            alive: true,
            control_api_healthy: true,
            routing_mode: Some(LocalProxyRoutingMode::Direct),
            system_proxy_active: false,
            ..
        }
    ));

    match local_helper
        .client
        .send_request(&HelperRequest::QueryStatus {
            session_id: sid_local.to_string(),
        })
        .unwrap()
    {
        HelperResponse::StatusReport {
            alive,
            control_api_healthy,
            routing_mode,
            system_proxy_active,
            ..
        } => {
            assert!(alive);
            assert!(control_api_healthy);
            assert_eq!(routing_mode, Some(LocalProxyRoutingMode::Direct));
            assert!(!system_proxy_active);
        }
        other => panic!("unexpected LocalProxy QueryStatus response: {other:?}"),
    }

    // Live switch back Direct -> Rule
    match local_helper
        .client
        .send_request(&HelperRequest::SetRoutingMode {
            session_id: sid_local.to_string(),
            mode: LocalProxyRoutingMode::Rule,
        })
        .unwrap()
    {
        HelperResponse::RoutingModeSet { mode, .. } => {
            assert_eq!(mode, LocalProxyRoutingMode::Rule);
        }
        other => panic!("unexpected SetRoutingMode(Rule) response: {other:?}"),
    }

    // Stop LocalProxy cleanly
    match local_helper
        .client
        .send_request(&HelperRequest::StopSession {
            session_id: sid_local.to_string(),
            reason: "m0_local_proxy_done".to_string(),
        })
        .unwrap()
    {
        HelperResponse::SessionStopped {
            graceful,
            network_clean,
            ..
        } => {
            assert!(graceful);
            assert!(network_clean);
        }
        other => panic!("unexpected LocalProxy StopSession response: {other:?}"),
    }
    drop(local_helper);
    assert!(!is_pid_running(local_pid));
    assert!(!protected_root.join("recovery.json").exists());
}

#[tokio::test]
#[ignore = "requires elevation; forcibly disconnects a real Wintun session"]
async fn real_wintun_crash_cleans_adapter_routes_dns_and_process() {
    let official_zip = ensure_cached_official_zip().await;
    let tmp = tempfile::tempdir().unwrap();
    let store = ProfileStore::new(tmp.path().join("user-store")).unwrap();
    let protected_root = tmp.path().join("protected-root");
    let mode = HelperLaunchMode::DirectForTests {
        helper_exe: helper_binary_path(),
        protected_root: protected_root.clone(),
    };
    let mut install_helper = launch_helper(&mode, &store, "m0-tun-install").unwrap();
    let installed = install_helper
        .client
        .send_request(&HelperRequest::InstallCore {
            zip_path: official_zip.to_string_lossy().into_owned(),
            expected_zip_sha256: CURRENT_WINDOWS_AMD64.zip_sha256.to_string(),
            expected_version: CURRENT_WINDOWS_AMD64.version.to_string(),
            expected_arch: "amd64".to_string(),
        })
        .unwrap();
    assert!(matches!(installed, HelperResponse::CoreInstalled { .. }));
    drop(install_helper);

    let mut config: serde_json::Value = serde_json::from_str(VALID_MINIMAL).unwrap();
    config["inbounds"] = serde_json::json!([{
        "type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 19097
    }]);
    let raw_config = serde_json::to_vec(&config).unwrap();
    let raw_cfg_path = tmp.path().join("valid_minimal.json");
    std::fs::write(&raw_cfg_path, &raw_config).unwrap();
    let baseline = capture_network_baseline().unwrap();
    let sid = "m0-real-tun-crash";
    let mut run_helper = launch_helper(&mode, &store, sid).unwrap();
    let started = run_helper
        .client
        .send_request(&HelperRequest::StartSession {
            session_id: sid.to_string(),
            profile_id: "prf-test".to_string(),
            revision: 1,
            core_version: CURRENT_WINDOWS_AMD64.version.to_string(),
            raw_config_path: raw_cfg_path.to_string_lossy().into_owned(),
            raw_config_sha256: hex::encode(Sha256::digest(&raw_config)),
            staged_rules: Vec::new(),
            preferred_node: None,
            proxy_mode: ProxyMode::Tun,
            routing_mode: LocalProxyRoutingMode::Rule,
            ip_routing: Default::default(),
            app_routing: Default::default(),
            local_proxy_port: DEFAULT_LOCAL_PROXY_PORT,
            auto_set_system_proxy: false,
            bypass_local_addresses: true,
            trusted_rule_origin: None,
            test_no_tun: false,
        })
        .unwrap();
    let (kernel_pid, adapter_name) = match started {
        HelperResponse::SessionStarted {
            kernel_pid,
            adapter_name,
            ..
        } => (kernel_pid, adapter_name),
        other => panic!("unexpected real TUN start response: {other:?}"),
    };
    assert_eq!(adapter_name.as_deref(), Some("ChengliuTun"));
    match run_helper
        .client
        .send_request(&HelperRequest::QueryStatus {
            session_id: sid.to_owned(),
        })
        .unwrap()
    {
        HelperResponse::StatusReport {
            alive: true,
            control_api_healthy: true,
            network_healthy: true,
            ..
        } => {}
        other => panic!("real TUN was not healthy: {other:?}"),
    }

    let ledger: serde_json::Value =
        serde_json::from_slice(&std::fs::read(protected_root.join("recovery.json")).unwrap())
            .unwrap();
    let luid = ledger["adapter_luid"].as_u64().expect("TUN interface LUID");
    let dns: Vec<String> = serde_json::from_value(ledger["tun_dns_servers"].clone()).unwrap();
    assert!(dns
        .iter()
        .any(|ip| ip.parse::<std::net::Ipv4Addr>().is_ok()));
    assert!(dns
        .iter()
        .any(|ip| ip.parse::<std::net::Ipv6Addr>().is_ok()));
    let session_dir = protected_root.join("sessions").join(sid);
    assert!(session_dir.is_dir());
    drop(run_helper);
    let mut residuals = Vec::new();
    for _ in 0..75 {
        residuals =
            verify_network_restored(&baseline, adapter_name.as_deref(), Some(luid), &dns).unwrap();
        if !is_pid_running(kernel_pid)
            && !protected_root.join("recovery.json").exists()
            && residuals.is_empty()
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    assert!(!is_pid_running(kernel_pid));
    assert!(!protected_root.join("recovery.json").exists());
    assert!(!session_dir.exists());
    assert!(residuals.is_empty(), "network residuals: {residuals:?}");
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
