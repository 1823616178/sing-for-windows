use super::*;
use crate::cli::Cli;
use chengliu_app::{AppService, FakeKernelRuntime};
use chengliu_contract::{AppEvent, ErrorCode, ErrorStage};
#[cfg(unix)]
use chengliu_linux_runtime::InstanceLock;
use chengliu_storage::ProfileStore;
use clap::Parser;
use std::sync::Arc;

fn fixture() -> (TuiApp, tempfile::TempDir) {
    let dir = tempfile::tempdir().unwrap();
    let store = ProfileStore::new(dir.path().to_owned()).unwrap();
    let svc = AppService::new(
        store,
        Arc::new(FakeKernelRuntime::new()),
        crate::terminal_config(),
    )
    .unwrap();
    let (tx, _) = mpsc::unbounded_channel();
    (
        TuiApp::new(
            ServiceClient::Local(svc),
            dir.path().to_owned(),
            LinuxEnvironmentReport::probe(),
            tx,
        ),
        dir,
    )
}

fn press(app: &mut TuiApp, code: KeyCode) {
    app.handle_key(KeyEvent::new(code, KeyModifiers::NONE));
}

#[test]
fn import_can_preserve_the_active_profile() {
    for (args, expected) in [
        (vec![], true),
        (vec!["--activate"], true),
        (vec!["--activate", "false"], false),
    ] {
        let command = Cli::try_parse_from(
            ["chengliu-tui", "import", "--file", "test.json"]
                .into_iter()
                .chain(args),
        )
        .unwrap()
        .command;
        assert!(
            matches!(command, Some(crate::cli::Commands::Import {activate, ..}) if activate == expected)
        );
    }
}

#[test]
fn rejects_out_of_range_port() {
    for port in ["0", "1", "1023", "65536"] {
        assert!(Cli::try_parse_from(["chengliu-tui", "--port", port]).is_err());
    }
    for port in ["1024", "65535"] {
        assert!(Cli::try_parse_from(["chengliu-tui", "--port", port]).is_ok());
    }
}

#[tokio::test]
async fn status_does_not_provision_or_recover() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("unused");
    let status = || {
        Cli::try_parse_from([
            "chengliu-tui",
            "--data-dir",
            root.to_str().unwrap(),
            "status",
        ])
        .unwrap()
    };
    crate::run(status()).await.unwrap();
    assert!(!root.exists());
    std::fs::create_dir(&root).unwrap();
    let ledger = root.join("recovery.json");
    std::fs::write(&ledger, b"test ledger").unwrap();
    #[cfg(unix)]
    {
        let lock = InstanceLock::acquire(&root).unwrap();
        assert!(crate::run(status()).await.is_err());
        drop(lock);
    }
    crate::run(status()).await.unwrap();
    assert_eq!(std::fs::read(ledger).unwrap(), b"test ledger");
    assert!(!root.join("preferences.json").exists());
}

#[test]
fn portal_results_and_quota_are_typed() {
    use serde_json::json;
    let review = serde_json::from_value::<SyncResult>(json!({"status":"review"})).unwrap();
    assert!(matches!(review, SyncResult::Review));
    assert!(serde_json::from_value::<SyncResult>(json!({"changed":true})).is_err());
    let mut ov = serde_json::from_value::<PortalOverview>(json!({"account":{
        "user_name":"user","display_name":"","groups":["Lab"],"used_bytes":"500","limit_bytes":"1000"
    }})).unwrap();
    assert!(ov.account.usage().contains("50.0%"));
    ov.account.limit_bytes = "0".into();
    assert!(ov.account.usage().contains("不限"));
    ov.account.limit_bytes = "".into();
    assert_eq!(ov.account.usage(), "未知");
}

#[tokio::test]
async fn activating_running_profile_preserves_session_and_new_revision_requires_confirmation() {
    let (mut app, dir) = fixture();
    let path = dir.path().join("local.json");
    std::fs::write(
        &path,
        include_bytes!("../../../../tests/fixtures/valid_minimal.json"),
    )
    .unwrap();
    let mut profile = app
        .service
        .preview_import_file(path.to_string_lossy().into_owned(), None)
        .await
        .unwrap()
        .summary;
    profile.is_active = true;
    app.snapshot.active_profile_id = Some(profile.id.clone());
    app.snapshot.session_id = Some("session".into());
    app.snapshot.profiles.push(profile.clone());
    app.tab = Tab::Profiles;
    press(&mut app, KeyCode::Enter);
    assert!(app.modal.is_none() && app.busy_message.is_none());
    app.snapshot.running_profile = Some(profile);
    app.snapshot.profiles[0].revision += 1;
    press(&mut app, KeyCode::Char('a'));
    assert!(matches!(
        app.modal,
        Some(ModalState::Confirm {
            action: Action::SwitchProfile(_),
            ..
        })
    ));
    press(&mut app, KeyCode::Char('n'));
    assert!(app.modal.is_none() && app.busy_message.is_none());
}

#[tokio::test]
async fn failed_preview_can_retry_and_plaintext_needs_consent() {
    let (mut app, dir) = fixture();
    let svc = app.service.clone();
    let err = svc
        .preview_import_url("http://example.com/config".into(), false, None)
        .await
        .unwrap_err();
    assert_eq!(err.code, ErrorCode::ValidationFailed);
    let path = dir.path().join("local.json");
    let mut data: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../tests/fixtures/valid_minimal.json"
    ))
    .unwrap();
    data["route"]["rule_set"] = serde_json::json!([{
        "type":"remote","format":"source","tag":"x","url":"http://example.com/x.json"
    }]);
    std::fs::write(&path, data.to_string()).unwrap();
    let preview = svc
        .preview_import_file(path.to_string_lossy().into_owned(), None)
        .await
        .unwrap();
    let id = preview.preview_id.clone();
    let err = svc
        .stage_rules(id.clone(), preview.raw_sha256.clone(), false)
        .await
        .unwrap_err();
    assert_eq!(err.code, ErrorCode::ValidationFailed);
    app.apply_bg_message(BgMessage::PreviewReady {
        preview: Box::new(preview),
    });
    press(&mut app, KeyCode::Char('s'));
    assert!(
        matches!(&app.modal,Some(ModalState::PreviewConfirm{profile_name,..}) if profile_name.ends_with('s'))
    );
    press(&mut app, KeyCode::Enter);
    assert!(matches!(
        app.modal,
        Some(ModalState::PreviewConfirm { staging: false, .. })
    ));
    if let Some(ModalState::PreviewConfirm { staging, .. }) = &mut app.modal {
        *staging = true;
    }
    let failed = |id| {
        BgMessage::StageFailed(
            id,
            AppError::new(ErrorCode::ValidationFailed, ErrorStage::RuleStage, "failed"),
        )
    };
    app.apply_bg_message(failed("old-preview".into()));
    assert!(matches!(
        app.modal,
        Some(ModalState::PreviewConfirm { staging: true, .. })
    ));
    app.apply_bg_message(failed(id));
    assert!(matches!(
        app.modal,
        Some(ModalState::PreviewConfirm { staging: false, .. })
    ));
    press(&mut app, KeyCode::F(2));
    assert!(app.http_rules_confirmed);
}

#[test]
fn paused_logs_survive_full_snapshot_and_resume_at_latest() {
    let (mut app, _dir) = fixture();
    app.tab = Tab::Logs;
    let count = app.snapshot.logs.len();
    press(&mut app, KeyCode::Char(' '));
    let mut next = app.snapshot.clone();
    next.logs.clear();
    app.apply_event(AppEvent::Snapshot {
        snapshot: Box::new(next),
        seq: 123,
        observed_at_ms: 0,
    });
    assert_eq!(app.frozen_logs.as_ref().unwrap().logs.len(), count);
    assert!(app.snapshot.logs.is_empty());
    press(&mut app, KeyCode::Char(' '));
    assert!(app.frozen_logs.is_none());
    press(&mut app, KeyCode::Char('/'));
    press(&mut app, KeyCode::Char('q'));
    assert_eq!(app.log_query, "q");
    assert!(!app.should_quit);
}

#[tokio::test]
async fn cancelling_a_probe_stops_the_worker_and_ignores_late_replies() {
    let (mut app, _dir) = fixture();
    app.tab = Tab::Nodes;
    app.probing = true;
    let generation = app.probe_generation;
    let (tx, rx) = tokio::sync::oneshot::channel::<()>();
    app.probe_task = Some(tokio::spawn(async move {
        let _tx = tx;
        std::future::pending::<()>().await;
    }));
    press(&mut app, KeyCode::Esc);
    assert!(tokio::time::timeout(Duration::from_secs(1), rx)
        .await
        .unwrap()
        .is_err());
    app.apply_bg_message(BgMessage::ProbeBatchResult {
        generation,
        entries: vec![("old".into(), Some(1), None)],
        finished: true,
        auto_best: true,
    });
    assert!(!app.probing);
    assert!(app.probe_delays.is_empty());
    assert_eq!(app.probe_summary.as_deref(), Some("已取消测速"));
}

#[test]
fn reducing_rules_requires_confirmation() {
    let (mut app, _dir) = fixture();
    app.tab = Tab::Settings;
    app.settings_selected = 4;
    app.snapshot.preferences.ip_routing.rules.push(IpRule {
        cidr: "10.0.0.0/8".into(),
        target: IpTarget::Direct,
    });
    press(&mut app, KeyCode::Char('X'));
    assert!(matches!(app.modal, Some(ModalState::Confirm { .. })));
    press(&mut app, KeyCode::Esc);
    assert_eq!(app.rule_count(), 1);
    press(&mut app, KeyCode::Char('e'));
    assert!(matches!(app.modal,Some(ModalState::AddIpRule {cidr,..}) if cidr=="10.0.0.0/8"));
}

#[test]
fn single_probe_summary_ignores_earlier_fast_nodes() {
    let (mut app, _dir) = fixture();
    app.probe_delays.insert("previous".into(), Some(1));
    app.probe_total = 1;
    app.apply_bg_message(BgMessage::ProbeBatchResult {
        generation: app.probe_generation,
        entries: vec![("current".into(), Some(80), None)],
        finished: true,
        auto_best: false,
    });
    let summary = app.probe_summary.as_deref().unwrap();
    assert!(summary.contains("current") && summary.contains("80 ms"));
}

#[test]
fn traffic_deduplicates_samples_and_ignores_previous_session() {
    let (mut app, _dir) = fixture();
    app.snapshot.session_id = Some("live".into());
    let tick = |session: &str| AppEvent::TrafficTick {
        seq: 5,
        session_id: session.to_string(),
        observed_at_ms: 1000,
        download_bps: 4096,
        upload_bps: 200,
        earlier_traffic: vec![],
        elapsed_secs: 1,
    };
    for session in ["stale", "live", "live"] {
        app.apply_event(tick(session));
    }
    assert_eq!(app.snapshot.traffic_totals.down, 4096);
    assert_eq!(app.snapshot.traffic_totals.up, 200);
}
