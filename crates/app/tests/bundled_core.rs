use chengliu_app::{AppConfig, AppService, FakeKernelRuntime};
use chengliu_contract::ConnectionPhase;
use chengliu_core_dist::{current_manifest, version_install_dir};
use chengliu_windows_runtime::ProfileStore;
use std::path::PathBuf;
use std::sync::Arc;

const VALID_MINIMAL: &str = include_str!("../../../tests/fixtures/valid_minimal.json");

fn cached_official_core_zip() -> Option<PathBuf> {
    let manifest = current_manifest();
    let repo_cache = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../target/core-cache")
        .join(manifest.zip_name);
    if repo_cache.is_file() {
        return Some(repo_cache);
    }
    None
}

#[tokio::test]
async fn tampered_bundled_core_is_rejected_without_blocking_startup() {
    let manifest = current_manifest();
    let dir = tempfile::tempdir().unwrap();
    let bundled = dir.path().join("bundled");
    std::fs::create_dir_all(&bundled).unwrap();
    // Create a file with matching expected size (so discovery finds it) but bogus bytes (bad SHA-256).
    let fake_zip = bundled.join(manifest.zip_name);
    let f = std::fs::File::create(&fake_zip).unwrap();
    f.set_len(manifest.zip_size_bytes).unwrap();

    let store = ProfileStore::new(dir.path().join("data")).unwrap();
    let svc = AppService::new(
        store,
        Arc::new(FakeKernelRuntime::new()),
        AppConfig {
            bundled_core_dir: Some(bundled),
            ..Default::default()
        },
    )
    .unwrap();

    let snap = svc.get_snapshot();
    assert!(snap.core.bundled);
    assert!(!snap.core.verified);
    assert_eq!(snap.phase, ConnectionPhase::MissingCore);
    assert!(
        snap.logs.iter().any(|l| l.message.contains("代理核心校验未通过")),
        "expected tampered bundled core warning in startup logs"
    );
}

#[tokio::test]
async fn connect_upgrades_legacy_profile_core_version_and_uses_bundled_zip_fallback() {
    let manifest = current_manifest();
    let dir = tempfile::tempdir().unwrap();
    let bundled = dir.path().join("bundled");
    std::fs::create_dir_all(&bundled).unwrap();
    let bundled_zip = bundled.join(manifest.zip_name);
    let f = std::fs::File::create(&bundled_zip).unwrap();
    f.set_len(manifest.zip_size_bytes).unwrap();

    let data_dir = dir.path().join("data");
    let store = ProfileStore::new(data_dir.clone()).unwrap();
    let runtime = Arc::new(FakeKernelRuntime::new());
    let svc = AppService::new(
        store,
        runtime.clone(),
        AppConfig {
            allow_loopback_urls_for_tests: true,
            test_no_tun: true,
            assume_core_ready_for_tests: true,
            bundled_core_dir: Some(bundled.clone()),
            ..Default::default()
        },
    )
    .unwrap();

    let local_cfg = dir.path().join("minimal.json");
    std::fs::write(&local_cfg, VALID_MINIMAL).unwrap();
    let preview = svc
        .preview_import_file(local_cfg.to_string_lossy().into_owned(), Some("测试配置".into()))
        .unwrap();
    let staged = svc
        .stage_rules(preview.preview_id, preview.raw_sha256, true)
        .await
        .unwrap();
    let prof = svc
        .commit_profile(staged.staged_id, "测试配置".into(), None, true)
        .unwrap();
    drop(svc);

    // Simulate a profile saved by an older Chengliu version pinned to an older sing-box release.
    let index_path = data_dir.join("index.json");
    let mut index: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&index_path).unwrap()).unwrap();
    index["profiles"][0]["revisions"][0]["core_version"] = serde_json::json!("1.14.0");
    std::fs::write(&index_path, serde_json::to_vec_pretty(&index).unwrap()).unwrap();

    let reloaded_runtime = Arc::new(FakeKernelRuntime::new());
    let reloaded = AppService::new(
        ProfileStore::new(data_dir).unwrap(),
        reloaded_runtime.clone(),
        AppConfig {
            allow_loopback_urls_for_tests: true,
            test_no_tun: true,
            assume_core_ready_for_tests: true,
            bundled_core_dir: Some(bundled),
            ..Default::default()
        },
    )
    .unwrap();

    reloaded.connect(prof.id, 1).await.unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(80)).await;
    assert_eq!(reloaded.get_snapshot().phase, ConnectionPhase::Connected);
    assert_eq!(
        reloaded_runtime.last_start_core_version.lock().unwrap().as_deref(),
        Some(manifest.version)
    );
    assert_eq!(
        reloaded_runtime.last_staged_core_zip.lock().unwrap().as_deref(),
        Some(bundled_zip.as_path())
    );
}

#[tokio::test]
async fn real_bundled_core_auto_provisions_cleans_old_versions_and_restores_offline() {
    let Some(real_zip) = cached_official_core_zip() else {
        // When target/core-cache hasn't been populated yet, skip real binary extraction.
        return;
    };
    let manifest = current_manifest();
    let dir = tempfile::tempdir().unwrap();
    let bundled = dir.path().join("bundled");
    std::fs::create_dir_all(&bundled).unwrap();
    let bundled_zip = bundled.join(manifest.zip_name);
    std::fs::copy(&real_zip, &bundled_zip).unwrap();

    let data_dir = dir.path().join("data");
    let store = ProfileStore::new(data_dir.clone()).unwrap();
    // Seed a superseded older sing-box version to verify automatic cleanup.
    let old_core_dir = store.cores_dir().join("sing-box-1.14.0-windows-amd64");
    std::fs::create_dir_all(&old_core_dir).unwrap();
    std::fs::write(old_core_dir.join("sing-box.exe"), b"old").unwrap();
    let old_staged_zip = store.core_zip_staging_path("sing-box-1.14.0-windows-amd64.zip");
    std::fs::create_dir_all(old_staged_zip.parent().unwrap()).unwrap();
    std::fs::write(&old_staged_zip, b"old-zip").unwrap();

    let svc = AppService::new(
        store,
        Arc::new(FakeKernelRuntime::new()),
        AppConfig {
            bundled_core_dir: Some(bundled),
            ..Default::default()
        },
    )
    .unwrap();

    let snap = svc.get_snapshot();
    assert!(snap.core.bundled);
    assert!(snap.core.installed);
    assert!(snap.core.verified);
    assert_eq!(snap.core.installed_version.as_deref(), Some(manifest.version));
    assert_eq!(snap.phase, ConnectionPhase::MissingProfile);
    assert!(version_install_dir(&data_dir.join("cores"), manifest)
        .join("sing-box.exe")
        .is_file());
    assert!(!old_core_dir.exists());
    assert!(!old_staged_zip.exists());
    // Bundled ZIP should not be duplicated into staging/cores/.
    assert!(!data_dir
        .join("staging")
        .join("cores")
        .join(manifest.zip_name)
        .exists());

    // After explicit data+core clear, bundled remains true and prepare_core_online restores offline.
    let cleared = svc.clear_all_data(true).await.unwrap();
    assert!(cleared.snapshot.core.bundled);
    assert!(!cleared.snapshot.core.verified);
    assert_eq!(cleared.snapshot.phase, ConnectionPhase::MissingCore);

    let restored = svc.prepare_core_online().await.unwrap();
    assert!(restored.bundled);
    assert!(restored.verified);
    assert_eq!(restored.installed_version.as_deref(), Some(manifest.version));
}
