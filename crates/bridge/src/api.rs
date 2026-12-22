use crate::frb_generated::StreamSink;
use chengliu_app::{AppConfig, AppService, WindowsKernelRuntime};
use chengliu_contract::{AppError, ErrorCode, ErrorStage, LocalProxyRoutingMode, UserPreferences};
use chengliu_core_dist::current_manifest;
use chengliu_windows_runtime::elevation::locate_helper_exe;
use chengliu_windows_runtime::{ensure_supported_windows10, HelperLaunchMode, ProfileStore};
use serde::Serialize;
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};

static SERVICE: OnceLock<Arc<AppService>> = OnceLock::new();

#[derive(Debug, Clone)]
pub struct BridgeInfo {
    pub app_version: String,
    pub target_core_version: String,
    pub target_arch: String,
}

#[flutter_rust_bridge::frb(sync)]
pub fn bridge_info() -> BridgeInfo {
    let manifest = current_manifest();
    BridgeInfo {
        app_version: env!("CARGO_PKG_VERSION").to_string(),
        target_core_version: manifest.version.to_string(),
        target_arch: format!("windows/{}", manifest.arch),
    }
}

fn serialize_err(err: AppError) -> String {
    serde_json::to_string(&err).unwrap_or_else(|_| {
        r#"{"code":"internal","stage":"internal","field_path":null,"retryable":false,"user_message":"内部错误"}"#.to_string()
    })
}

fn serialize_ok<T: Serialize>(val: &T) -> Result<String, String> {
    serde_json::to_string(val).map_err(|_| {
        serialize_err(AppError::new(
            ErrorCode::Internal,
            ErrorStage::Internal,
            "无法序列化返回数据",
        ))
    })
}

fn get_service() -> Result<Arc<AppService>, String> {
    if let Some(svc) = SERVICE.get() {
        return Ok(Arc::clone(svc));
    }
    init_service_internal(None)
}

fn init_service_internal(data_dir: Option<String>) -> Result<Arc<AppService>, String> {
    if let Some(svc) = SERVICE.get() {
        return Ok(Arc::clone(svc));
    }
    ensure_supported_windows10().map_err(serialize_err)?;
    let root = data_dir
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(ProfileStore::default_root);
    let store = ProfileStore::new(root).map_err(serialize_err)?;
    let helper_exe = locate_helper_exe().ok_or_else(|| {
        serialize_err(AppError::new(
            ErrorCode::ElevationFailed,
            ErrorStage::Privilege,
            "安装目录中缺少 chengliu-helper.exe，请重新安装澄流",
        ))
    })?;
    let runtime = Arc::new(WindowsKernelRuntime::new(
        HelperLaunchMode::ElevatedUac { helper_exe },
        store.clone(),
    ));
    let svc = AppService::new(store, runtime, AppConfig::default()).map_err(serialize_err)?;
    let _ = SERVICE.set(Arc::clone(&svc));
    Ok(Arc::clone(SERVICE.get().unwrap()))
}

pub async fn init_app(data_dir: Option<String>) -> Result<String, String> {
    let svc = init_service_internal(data_dir)?;
    svc.inspect_recovery().await.map_err(serialize_err)?;
    serialize_ok(&svc.get_snapshot())
}

pub async fn get_snapshot() -> Result<String, String> {
    let svc = get_service()?;
    serialize_ok(&svc.get_snapshot())
}

pub fn subscribe_events(sink: StreamSink<String>) -> Result<(), String> {
    let svc = get_service()?;
    let mut rx = svc.subscribe_events();
    let initial = svc.get_snapshot();
    if let Ok(json) = serde_json::to_string(&chengliu_contract::AppEvent::Snapshot {
        seq: initial.seq,
        observed_at_ms: 0,
        snapshot: Box::new(initial),
    }) {
        let _ = sink.add(json);
    }

    use flutter_rust_bridge::BaseAsyncRuntime;
    let runtime = crate::frb_generated::FLUTTER_RUST_BRIDGE_HANDLER.async_runtime();
    runtime.spawn(async move {
        loop {
            match rx.recv().await {
                Ok(ev) => {
                    if let Ok(json) = serde_json::to_string(&ev) {
                        if sink.add(json).is_err() {
                            break;
                        }
                    }
                }
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                    let snap = svc.get_snapshot();
                    if let Ok(json) =
                        serde_json::to_string(&chengliu_contract::AppEvent::Snapshot {
                            seq: snap.seq,
                            observed_at_ms: 0,
                            snapshot: Box::new(snap),
                        })
                    {
                        if sink.add(json).is_err() {
                            break;
                        }
                    }
                }
                Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
            }
        }
    });
    Ok(())
}

pub async fn inspect_core() -> Result<String, String> {
    let svc = get_service()?;
    serialize_ok(&svc.inspect_core())
}

pub async fn prepare_core_online() -> Result<String, String> {
    let svc = get_service()?;
    let info = svc.prepare_core_online().await.map_err(serialize_err)?;
    serialize_ok(&info)
}

pub async fn prepare_core_offline(zip_path: String) -> Result<String, String> {
    let svc = get_service()?;
    let info = svc
        .prepare_core_offline(zip_path)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&info)
}

pub async fn preview_import_file(
    file_path: String,
    suggested_name: Option<String>,
) -> Result<String, String> {
    let svc = get_service()?;
    let preview = svc
        .preview_import_file(file_path, suggested_name)
        .map_err(serialize_err)?;
    serialize_ok(&preview)
}

pub async fn portal_invitation(base_url: String) -> Result<String, String> {
    let invitation = get_service()?
        .portal_invitation(&base_url)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&invitation)
}

pub async fn portal_register(
    base_url: String,
    user_name: String,
    password: String,
    display_name: String,
    invite: String,
) -> Result<String, String> {
    let registration = get_service()?
        .portal_register(&base_url, &user_name, &password, &display_name, &invite)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&registration)
}

pub async fn portal_logout(profile_id: String) -> Result<String, String> {
    let result = get_service()?
        .portal_logout(&profile_id)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&result)
}

pub async fn portal_rotate(profile_id: String, password: String) -> Result<String, String> {
    serialize_ok(
        &get_service()?
            .portal_rotate(&profile_id, &password)
            .await
            .map_err(serialize_err)?,
    )
}

pub async fn portal_activity(profile_id: String, sink: StreamSink<String>) -> Result<(), String> {
    // The generated Dart method does not await the task future. Deliver
    // failures through the same stream as the activity snapshots.
    let result = match get_service() {
        Ok(svc) => svc
            .portal_activity(&profile_id, |frame| sink.add(frame).is_ok())
            .await
            .map_err(serialize_err),
        Err(e) => Err(e),
    };
    if let Err(e) = result {
        let _ = sink.add_error(e);
    }
    Ok(())
}

pub async fn portal_devices(profile_id: String) -> Result<String, String> {
    let result = get_service()?
        .portal_devices(&profile_id)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&result)
}

pub async fn portal_revoke_device(profile_id: String, device_id: String) -> Result<String, String> {
    let result = get_service()?
        .portal_revoke_device(&profile_id, &device_id)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&result)
}

pub async fn portal_traffic(profile_id: String, days: u32) -> Result<String, String> {
    let result = get_service()?
        .portal_traffic(&profile_id, days)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&result)
}

pub async fn portal_overview(profile_id: String) -> Result<String, String> {
    let overview = get_service()?
        .portal_overview(&profile_id)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&overview)
}

pub async fn portal_public_announcements(base_url: String) -> Result<String, String> {
    let list = get_service()?
        .portal_public_announcements(&base_url)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&list)
}

pub async fn portal_announcements(profile_id: String) -> Result<String, String> {
    let list = get_service()?
        .portal_announcements(&profile_id)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&list)
}

pub async fn portal_mark_announcements_read(
    profile_id: String,
    ids: Vec<String>,
    all: bool,
) -> Result<String, String> {
    let result = get_service()?
        .portal_mark_announcements_read(&profile_id, ids, all)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&result)
}

pub async fn portal_readiness(profile_id: String) -> Result<String, String> {
    let overview = get_service()?
        .portal_readiness(&profile_id)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&overview)
}

pub async fn sync_portal_config(
    profile_id: String,
    expected_revision: u64,
) -> Result<String, String> {
    let result = get_service()?
        .sync_portal_config(&profile_id, expected_revision)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&result)
}

pub async fn preview_portal_login(
    base_url: String,
    user_name: String,
    password: String,
    profile_id: Option<String>,
    server: Option<String>,
    routing: Option<String>,
) -> Result<String, String> {
    let preview = get_service()?
        .begin_portal_login(base_url, user_name, password, profile_id, server, routing)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&preview)
}

pub async fn resume_portal_login(
    waiting_id: String,
    server: Option<String>,
) -> Result<String, String> {
    let step = get_service()?
        .resume_portal_login(waiting_id, server)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&step)
}

pub async fn discard_portal_login(candidate_id: String) -> Result<String, String> {
    let revoked = get_service()?.discard_portal_login(&candidate_id).await;
    serialize_ok(&serde_json::json!({"ok": true, "revoked": revoked}))
}

pub async fn cleanup_unused_portal_logins() -> Result<String, String> {
    let revoked = get_service()?.cleanup_unused_portal_logins().await;
    serialize_ok(&serde_json::json!({"ok": true, "revoked": revoked}))
}

pub async fn preview_portal_scope(
    profile_id: String,
    server: Option<String>,
) -> Result<String, String> {
    let preview = get_service()?
        .preview_portal_scope(profile_id, server)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&preview)
}

pub async fn preview_portal_routing(
    profile_id: String,
    routing: Option<String>,
) -> Result<String, String> {
    let preview = get_service()?
        .preview_portal_routing(profile_id, routing)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&preview)
}

pub async fn preview_import_url(
    raw_url: String,
    allow_http: bool,
    suggested_name: Option<String>,
) -> Result<String, String> {
    let svc = get_service()?;
    let preview = svc
        .preview_import_url(raw_url, allow_http, suggested_name)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&preview)
}

pub async fn refresh_profile_preview(
    profile_id: String,
    allow_http: bool,
) -> Result<String, String> {
    let svc = get_service()?;
    let preview = svc
        .refresh_profile_preview(profile_id, allow_http)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&preview)
}

pub async fn stage_rules(
    preview_id: String,
    consent_raw_sha256: String,
    consent_http_rules: bool,
) -> Result<String, String> {
    let svc = get_service()?;
    let result = svc
        .stage_rules(preview_id, consent_raw_sha256, consent_http_rules)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&result)
}

pub async fn commit_profile(
    staged_id: String,
    profile_name: String,
    expected_revision: Option<u64>,
    activate: bool,
) -> Result<String, String> {
    let svc = get_service()?;
    let summary = svc
        .commit_profile(staged_id, profile_name, expected_revision, activate)
        .map_err(serialize_err)?;
    serialize_ok(&summary)
}

pub async fn save_preview_only(preview_id: String, profile_name: String) -> Result<String, String> {
    let svc = get_service()?;
    let summary = svc
        .save_preview_only(preview_id, profile_name)
        .map_err(serialize_err)?;
    serialize_ok(&summary)
}

pub async fn rename_profile(profile_id: String, new_name: String) -> Result<String, String> {
    let svc = get_service()?;
    let summary = svc
        .rename_profile(profile_id, new_name)
        .map_err(serialize_err)?;
    serialize_ok(&summary)
}

pub async fn activate_profile(
    profile_id: String,
    disconnect_if_connected: bool,
) -> Result<String, String> {
    let svc = get_service()?;
    let snap = svc
        .activate_profile(profile_id, disconnect_if_connected)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&snap)
}

pub async fn rollback_profile(
    profile_id: String,
    expected_revision: Option<u64>,
    previous_node: Option<String>,
) -> Result<String, String> {
    let svc = get_service()?;
    let summary = svc
        .rollback_profile_checked(profile_id, expected_revision, previous_node)
        .map_err(serialize_err)?;
    serialize_ok(&summary)
}

pub async fn delete_profile(profile_id: String) -> Result<String, String> {
    let svc = get_service()?;
    let snap = svc.delete_profile(profile_id).map_err(serialize_err)?;
    serialize_ok(&snap)
}

pub async fn connect(profile_id: String, expected_revision: u64) -> Result<String, String> {
    let svc = get_service()?;
    svc.connect(profile_id, expected_revision)
        .await
        .map_err(serialize_err)
}

pub async fn probe_nodes(session_id: String, members: Vec<String>) -> Result<String, String> {
    let batch = get_service()?
        .probe_nodes(session_id, members)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&batch)
}

pub async fn select_node(
    session_id: Option<String>,
    group_tag: String,
    member_tag: String,
) -> Result<String, String> {
    let svc = get_service()?;
    let snap = svc
        .select_node(session_id, group_tag, member_tag)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&snap)
}

pub async fn set_routing_mode(mode: String) -> Result<String, String> {
    let svc = get_service()?;
    let parsed = LocalProxyRoutingMode::from_clash_mode(&mode).ok_or_else(|| {
        serialize_err(AppError::new(
            ErrorCode::ValidationFailed,
            ErrorStage::ControlApi,
            "无效的分流模式参数",
        ))
    })?;
    let snap = svc.set_routing_mode(parsed).await.map_err(serialize_err)?;
    serialize_ok(&snap)
}

pub async fn set_system_proxy(enabled: bool) -> Result<String, String> {
    let svc = get_service()?;
    let snap = svc.set_system_proxy(enabled).await.map_err(serialize_err)?;
    serialize_ok(&snap)
}

pub async fn disconnect(session_id: Option<String>) -> Result<String, String> {
    let svc = get_service()?;
    let snap = svc.disconnect(session_id).await.map_err(serialize_err)?;
    serialize_ok(&snap)
}

pub async fn cancel_operation(operation_id: String) -> Result<String, String> {
    let svc = get_service()?;
    let snap = svc
        .cancel_operation(operation_id)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&snap)
}

pub async fn resync_session() -> Result<String, String> {
    let svc = get_service()?;
    let snap = svc.resync_session().await.map_err(serialize_err)?;
    serialize_ok(&snap)
}

pub async fn recheck_recovery() -> Result<String, String> {
    let svc = get_service()?;
    let snap = svc.recheck_recovery().await.map_err(serialize_err)?;
    serialize_ok(&snap)
}

pub async fn update_preferences(prefs_json: String) -> Result<String, String> {
    let svc = get_service()?;
    let prefs: UserPreferences = serde_json::from_str(&prefs_json).map_err(|_| {
        serialize_err(AppError::new(
            ErrorCode::ValidationFailed,
            ErrorStage::Storage,
            "偏好设置参数无效",
        ))
    })?;
    let updated = svc.update_preferences(prefs).map_err(serialize_err)?;
    serialize_ok(&updated)
}

pub async fn clear_logs() -> Result<String, String> {
    let svc = get_service()?;
    serialize_ok(&svc.clear_logs().map_err(serialize_err)?)
}

pub async fn clear_all_data(clear_core: bool) -> Result<String, String> {
    let svc = get_service()?;
    let result = svc
        .clear_all_data(clear_core)
        .await
        .map_err(serialize_err)?;
    serialize_ok(&result)
}

pub async fn export_sanitized_logs() -> Result<String, String> {
    let svc = get_service()?;
    Ok(svc.export_sanitized_logs())
}

pub async fn deactivate_profile(profile_id: String) -> Result<String, String> {
    serialize_ok(
        &get_service()?
            .deactivate_profile(&profile_id)
            .await
            .map_err(serialize_err)?,
    )
}

pub async fn portal_health(base_url: String) -> Result<String, String> {
    serialize_ok(
        &get_service()?
            .portal_health(&base_url)
            .await
            .map_err(serialize_err)?,
    )
}

pub async fn portal_profile(profile_id: String, display_name: String) -> Result<String, String> {
    serialize_ok(
        &get_service()?
            .portal_profile(&profile_id, &display_name)
            .await
            .map_err(serialize_err)?,
    )
}

pub async fn portal_password(
    profile_id: String,
    old_password: String,
    new_password: String,
) -> Result<String, String> {
    serialize_ok(
        &get_service()?
            .portal_password(&profile_id, &old_password, &new_password)
            .await
            .map_err(serialize_err)?,
    )
}

pub async fn portal_link(
    profile_id: String,
    operation: String,
    days: u32,
    max_access: Option<u32>,
    routing: Option<String>,
) -> Result<String, String> {
    serialize_ok(
        &get_service()?
            .portal_link(&profile_id, &operation, days, max_access, routing)
            .await
            .map_err(serialize_err)?,
    )
}

pub async fn portal_statistics(profile_id: String, days: u32) -> Result<String, String> {
    serialize_ok(
        &get_service()?
            .portal_statistics(&profile_id, days)
            .await
            .map_err(serialize_err)?,
    )
}

pub async fn check_app_update() -> Result<String, String> {
    let info = get_service()?
        .check_app_update()
        .await
        .map_err(serialize_err)?;
    serialize_ok(&info)
}

pub async fn download_app_update() -> Result<String, String> {
    let info = get_service()?
        .download_app_update()
        .await
        .map_err(serialize_err)?;
    serialize_ok(&info)
}

pub async fn launch_app_update_installer() -> Result<String, String> {
    #[derive(Serialize)]
    struct LaunchResult {
        path: String,
    }
    let path = get_service()?
        .launch_app_update_installer()
        .map_err(serialize_err)?;
    serialize_ok(&LaunchResult { path })
}

pub async fn open_release_page() -> Result<String, String> {
    #[derive(Serialize)]
    struct OpenResult {
        url: String,
    }
    let url = get_service()?
        .open_update_release_page()
        .map_err(serialize_err)?;
    serialize_ok(&OpenResult { url })
}

pub async fn portal_dns_whitelist(
    profile_id: String,
    revision: Option<String>,
    domains: Vec<String>,
    ip_cidrs: Vec<String>,
) -> Result<String, String> {
    serialize_ok(
        &get_service()?
            .portal_dns_whitelist(&profile_id, revision, domains, ip_cidrs)
            .await
            .map_err(serialize_err)?,
    )
}

pub async fn list_windows_apps() -> Result<String, String> {
    let apps = get_service()?
        .list_windows_apps()
        .await
        .map_err(serialize_err)?;
    serialize_ok(&apps)
}
