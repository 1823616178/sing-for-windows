use chengliu_app::{AppConfig, AppService, FakeKernelRuntime};
use chengliu_contract::{ErrorCode, UpdateCheckStatus};
use chengliu_storage::ProfileStore;
#[cfg(windows)]
use sha2::{Digest, Sha256};
use std::sync::Arc;
use tempfile::tempdir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

async fn spawn_mock_github_server(
    routes: Vec<(String, u16, &'static str, Vec<u8>)>,
) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let routes = Arc::new(routes);
    tokio::spawn(async move {
        loop {
            let Ok((mut socket, _)) = listener.accept().await else {
                break;
            };
            let routes = Arc::clone(&routes);
            tokio::spawn(async move {
                let mut req_buf = [0u8; 4096];
                let Ok(n) = socket.read(&mut req_buf).await else {
                    return;
                };
                let req = String::from_utf8_lossy(&req_buf[..n]);
                let path = req
                    .lines()
                    .next()
                    .and_then(|l| l.split_whitespace().nth(1))
                    .unwrap_or("/");

                let (status, ct, body) = routes
                    .iter()
                    .find(|(p, _, _, _)| p == path)
                    .map(|(_, s, c, b)| (*s, *c, b.clone()))
                    .unwrap_or((404, "application/json", b"{\"errcode\":404}".to_vec()));

                let reason = match status {
                    200 => "OK",
                    404 => "Not Found",
                    _ => "Error",
                };
                let header = format!(
                    "HTTP/1.1 {status} {reason}\r\nContent-Type: {ct}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                let _ = socket.write_all(header.as_bytes()).await;
                let _ = socket.write_all(&body).await;
            });
        }
    });
    format!("http://{addr}/repos/1823616178/sing-for-windows")
}

#[cfg(windows)]
fn synthetic_msi_bytes() -> Vec<u8> {
    let mut bytes = vec![0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1];
    bytes.extend_from_slice(&[0x42; 16 * 1024]);
    bytes
}

#[cfg(windows)]
#[tokio::test]
#[ignore = "post-release check: downloads the public GitHub MSI without running it"]
async fn github_latest_matches_local_release() {
    let dir = tempdir().unwrap();
    let svc = AppService::new(
        ProfileStore::new(dir.path().to_path_buf()).unwrap(),
        Arc::new(FakeKernelRuntime::default()),
        AppConfig {
            current_app_version_override: Some("0.0.0".into()),
            ..Default::default()
        },
    )
    .unwrap();
    let version = env!("CARGO_PKG_VERSION");
    let checked = svc.check_app_update().await.unwrap();
    assert_eq!(checked.status, UpdateCheckStatus::UpdateAvailable);
    assert_eq!(checked.latest_version.as_deref(), Some(version));
    let filename = format!("Chengliu-{version}-x64.msi");
    let local = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../dist")
        .join(&filename);
    let expected = hex::encode(Sha256::digest(std::fs::read(local).unwrap()));
    assert_eq!(checked.asset_sha256.as_deref(), Some(expected.as_str()));
    let downloaded = svc.download_app_update().await.unwrap();
    assert_eq!(downloaded.status, UpdateCheckStatus::Downloaded);
    let bytes = std::fs::read(downloaded.downloaded_path.unwrap()).unwrap();
    assert_eq!(hex::encode(Sha256::digest(bytes)), expected);
}

#[tokio::test]
async fn empty_github_releases_reports_up_to_date() {
    let base = spawn_mock_github_server(vec![(
        "/repos/1823616178/sing-for-windows/releases".into(),
        200,
        "application/json",
        b"[]".to_vec(),
    )])
    .await;

    let dir = tempdir().unwrap();
    let store = ProfileStore::new(dir.path().to_path_buf()).unwrap();
    let svc = AppService::new(
        store,
        Arc::new(FakeKernelRuntime::default()),
        AppConfig {
            allow_loopback_urls_for_tests: true,
            update_repo_url: Some(base),
            current_app_version_override: Some("0.2.0".into()),
            ..Default::default()
        },
    )
    .unwrap();

    let info = svc.check_app_update().await.unwrap();
    assert_eq!(info.status, UpdateCheckStatus::UpToDate);
    assert_eq!(info.current_version, "0.2.0");
    assert!(info.latest_version.is_none());
}

#[cfg(windows)]
#[tokio::test]
async fn detects_new_github_release_downloads_and_verifies_msi() {
    let msi_bytes = synthetic_msi_bytes();
    let msi_sha = hex::encode(Sha256::digest(&msi_bytes));
    let msi_len = msi_bytes.len();
    let arch_suffix = match std::env::consts::ARCH {
        "aarch64" => "arm64",
        "x86" => "x86",
        _ => "x64",
    };
    let asset_name = format!("Chengliu-0.3.0-{arch_suffix}.msi");
    let asset_path = format!(
        "/repos/1823616178/sing-for-windows/releases/download/v0.3.0/{asset_name}"
    );

    let release_json = serde_json::json!({
        "id": "1001",
        "tag_name": "v0.3.0",
        "name": "澄流 v0.3.0",
        "body": "### 更新内容\n- 新增自动更新检测\n- 优化 MSI 安装包升级体验",
        "draft": false,
        "prerelease": false,
        "is_latest": true,
        "published_at": "2026-12-16T08:00:00Z",
        "assets": [
            {
                "name": asset_name,
                "path": asset_path,
                "size": msi_len,
                "digest": format!("sha256:{}", msi_sha)
            }
        ]
    });

    let base = spawn_mock_github_server(vec![
        (
            "/repos/1823616178/sing-for-windows/releases/latest".into(),
            200,
            "application/json",
            serde_json::to_vec(&release_json).unwrap(),
        ),
        (
            asset_path,
            200,
            "application/x-msi",
            msi_bytes.clone(),
        ),
    ])
    .await;

    let dir = tempdir().unwrap();
    let store = ProfileStore::new(dir.path().to_path_buf()).unwrap();
    let svc = AppService::new(
        store,
        Arc::new(FakeKernelRuntime::default()),
        AppConfig {
            allow_loopback_urls_for_tests: true,
            update_repo_url: Some(base),
            current_app_version_override: Some("0.2.0".into()),
            ..Default::default()
        },
    )
    .unwrap();

    let checked = svc.check_app_update().await.unwrap();
    assert_eq!(checked.status, UpdateCheckStatus::UpdateAvailable);
    assert_eq!(checked.latest_version.as_deref(), Some("0.3.0"));
    assert_eq!(checked.release_tag.as_deref(), Some("v0.3.0"));
    assert_eq!(checked.asset_sha256.as_deref(), Some(msi_sha.as_str()));

    let downloaded = svc.download_app_update().await.unwrap();
    assert_eq!(downloaded.status, UpdateCheckStatus::Downloaded);
    let saved_path = downloaded.downloaded_path.as_deref().unwrap();
    assert!(std::path::Path::new(saved_path).is_file());
    assert_eq!(std::fs::read(saved_path).unwrap(), msi_bytes);

    // Re-checking recognizes the already-verified cached MSI.
    let rechecked = svc.check_app_update().await.unwrap();
    assert_eq!(rechecked.status, UpdateCheckStatus::Downloaded);
    assert_eq!(rechecked.downloaded_path.as_deref(), Some(saved_path));
}

#[cfg(windows)]
#[tokio::test]
async fn missing_release_sha256_blocks_cached_and_fresh_downloads() {
    let msi_bytes = synthetic_msi_bytes();
    let asset_name = "Chengliu-0.5.0-x64.msi";
    let release_json = serde_json::json!({
        "tag_name": "v0.5.0", "name": "v0.5.0", "body": "notes",
        "draft": false, "prerelease": false,
        "assets": [{"name": asset_name, "path": "/unused", "size": msi_bytes.len()}]
    });
    let base = spawn_mock_github_server(vec![(
        "/repos/1823616178/sing-for-windows/releases/latest".into(),
        200,
        "application/json",
        serde_json::to_vec(&release_json).unwrap(),
    )])
    .await;
    let dir = tempdir().unwrap();
    let store = ProfileStore::new(dir.path().to_path_buf()).unwrap();
    std::fs::create_dir_all(store.updates_dir()).unwrap();
    std::fs::write(store.updates_dir().join(asset_name), &msi_bytes).unwrap();
    let svc = AppService::new(
        store,
        Arc::new(FakeKernelRuntime::default()),
        AppConfig {
            allow_loopback_urls_for_tests: true,
            update_repo_url: Some(base),
            current_app_version_override: Some("0.2.0".into()),
            ..Default::default()
        },
    )
    .unwrap();
    let checked = svc.check_app_update().await.unwrap();
    assert_eq!(checked.status, UpdateCheckStatus::UpdateAvailable);
    assert!(checked
        .message
        .as_deref()
        .unwrap_or_default()
        .contains("SHA-256"));
    let err = svc.download_app_update().await.unwrap_err();
    assert_eq!(err.code, ErrorCode::UpdateIntegrityFailed);
}

#[cfg(windows)]
#[tokio::test]
async fn rejects_tampered_sha256_and_non_msi_payload() {
    let bad_payload = b"<html>login page</html>".to_vec();
    let fake_sha = "f".repeat(64);
    let arch_suffix = match std::env::consts::ARCH {
        "aarch64" => "arm64",
        "x86" => "x86",
        _ => "x64",
    };
    let asset_name = format!("Chengliu-0.4.0-{arch_suffix}.msi");
    let asset_path = format!(
        "/repos/1823616178/sing-for-windows/releases/download/v0.4.0/{asset_name}"
    );

    let release_json = serde_json::json!({
        "tag_name": "v0.4.0",
        "name": "v0.4.0",
        "body": "notes",
        "draft": false,
        "prerelease": false,
        "assets": [
            {
                "name": asset_name,
                "path": asset_path,
                "size": bad_payload.len(),
                "digest": format!("sha256:{}", fake_sha)
            }
        ]
    });

    let base = spawn_mock_github_server(vec![
        (
            "/repos/1823616178/sing-for-windows/releases/latest".into(),
            200,
            "application/json",
            serde_json::to_vec(&release_json).unwrap(),
        ),
        (asset_path, 200, "text/html", bad_payload),
    ])
    .await;

    let dir = tempdir().unwrap();
    let store = ProfileStore::new(dir.path().to_path_buf()).unwrap();
    let svc = AppService::new(
        store,
        Arc::new(FakeKernelRuntime::default()),
        AppConfig {
            allow_loopback_urls_for_tests: true,
            update_repo_url: Some(base),
            current_app_version_override: Some("0.2.0".into()),
            ..Default::default()
        },
    )
    .unwrap();

    svc.check_app_update().await.unwrap();
    let err = svc.download_app_update().await.unwrap_err();
    assert_eq!(err.code, ErrorCode::UpdateIntegrityFailed);
}

#[cfg(not(windows))]
#[tokio::test]
async fn linux_detects_new_github_release_without_msi_download() {
    let release_json = serde_json::json!({
        "id": "1002",
        "tag_name": "v1.9.0",
        "name": "澄流 v1.9.0",
        "body": "Linux TUI release notes",
        "draft": false,
        "prerelease": false,
        "assets": []
    });
    let base = spawn_mock_github_server(vec![(
        "/repos/1823616178/sing-for-windows/releases/latest".into(),
        200,
        "application/json",
        serde_json::to_vec(&release_json).unwrap(),
    )])
    .await;

    let dir = tempdir().unwrap();
    let store = ProfileStore::new(dir.path().to_path_buf()).unwrap();
    let svc = AppService::new(
        store,
        Arc::new(FakeKernelRuntime::default()),
        AppConfig {
            allow_loopback_urls_for_tests: true,
            update_repo_url: Some(base),
            current_app_version_override: Some("1.0.9".into()),
            ..Default::default()
        },
    )
    .unwrap();

    let checked = svc.check_app_update().await.unwrap();
    assert_eq!(checked.status, UpdateCheckStatus::UpdateAvailable);
    assert_eq!(checked.latest_version.as_deref(), Some("1.9.0"));
    assert_eq!(checked.release_tag.as_deref(), Some("v1.9.0"));
    assert_eq!(checked.release_notes.as_deref(), Some("Linux TUI release notes"));

    let err = svc.download_app_update().await.unwrap_err();
    assert_eq!(err.code, ErrorCode::UpdateLaunchFailed);
}
