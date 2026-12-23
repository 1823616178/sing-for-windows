use chengliu_app::AppService;
use chengliu_contract::{
    AppError, AppEvent, AppSnapshot, AppUpdateInfo, CoreInfo, ErrorCode, ErrorStage, ImportPreview,
    LocalProxyRoutingMode, ProfileSummary, StageResult, UserPreferences,
};
#[cfg(unix)]
use chengliu_linux_runtime::LinuxEnvironmentReport;
use serde::{de::DeserializeOwned, Deserialize, Serialize};
#[cfg(unix)]
use serde_json::json;
use serde_json::Value;
use std::sync::Arc;
use tokio::sync::broadcast;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProbeBatchData {
    pub delays: Vec<Option<u32>>,
    pub countries: Vec<Option<String>>,
}

#[cfg(unix)]
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonInfo {
    pub pid: u32,
    pub version: String,
    pub socket_path: String,
    pub data_dir: String,
}

#[cfg(unix)]
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum RpcRequest {
    Subscribe,
    Call {
        method: String,
        #[serde(default)]
        params: Value,
    },
}

#[cfg(unix)]
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RpcResponse<T> {
    pub ok: bool,
    pub data: Option<T>,
    #[serde(default)]
    pub error: Option<AppError>,
}

#[cfg(unix)]
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SubscribeHeader {
    pub ok: bool,
    #[serde(default)]
    pub snapshot: Option<AppSnapshot>,
    #[serde(default)]
    pub env: Option<LinuxEnvironmentReport>,
    #[serde(default)]
    pub daemon_pid: Option<u32>,
    #[serde(default)]
    pub error: Option<AppError>,
}

#[cfg(unix)]
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EventFrame {
    pub event: AppEvent,
}

#[derive(Debug, Clone, Deserialize)]
pub struct Device {
    pub id: String,
    pub name: String,
    pub current: bool,
    pub last: i64,
}

#[derive(Deserialize)]
pub struct Devices {
    pub items: Vec<Device>,
}

#[derive(Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum SyncResult {
    Unchanged,
    Review,
    Saved,
}

#[derive(Deserialize)]
pub struct PortalOverview {
    pub account: Account,
}

#[derive(Deserialize)]
pub struct Account {
    pub display_name: String,
    pub user_name: String,
    pub groups: Vec<String>,
    pub limit_bytes: String,
    pub used_bytes: String,
    pub expires_ts: Option<i64>,
    pub config_blocked_reason: Option<String>,
}

impl Account {
    pub fn usage(&self) -> String {
        match (
            self.used_bytes.parse::<u128>(),
            self.limit_bytes.parse::<u128>(),
        ) {
            (Ok(used), Ok(0)) => format!("不限（已用 {used} B）"),
            (Ok(used), Ok(limit)) => format!(
                "{:.1}%（{used}/{limit} B）",
                used as f64 * 100.0 / limit as f64
            ),
            _ => "未知".into(),
        }
    }
}

#[derive(Clone)]
pub enum ServiceClient {
    Local(Arc<AppService>),
    #[cfg(unix)]
    Daemon(Box<crate::daemon::DaemonClient>),
}

fn absolute_path(path: String) -> Result<String, AppError> {
    std::path::absolute(path)
        .map(|p| p.to_string_lossy().into_owned())
        .map_err(|_| {
            AppError::new(
                chengliu_contract::ErrorCode::ValidationFailed,
                chengliu_contract::ErrorStage::Import,
                "无法解析本地文件路径",
            )
        })
}

impl ServiceClient {
    pub fn is_daemon(&self) -> bool {
        #[cfg(unix)]
        {
            matches!(self, Self::Daemon(_))
        }
        #[cfg(not(unix))]
        {
            false
        }
    }

    #[cfg(unix)]
    pub fn daemon_pid(&self) -> Option<u32> {
        if let Self::Daemon(d) = self {
            return Some(d.pid());
        }
        None
    }

    pub fn get_snapshot(&self) -> AppSnapshot {
        match self {
            Self::Local(svc) => svc.get_snapshot(),
            #[cfg(unix)]
            Self::Daemon(d) => d.cached_snapshot(),
        }
    }

    pub async fn fetch_snapshot(&self) -> Result<AppSnapshot, AppError> {
        match self {
            Self::Local(svc) => Ok(svc.get_snapshot()),
            #[cfg(unix)]
            Self::Daemon(d) => d.call("get_snapshot", json!({})).await,
        }
    }

    pub fn subscribe_events(&self) -> broadcast::Receiver<AppEvent> {
        match self {
            Self::Local(svc) => svc.subscribe_events(),
            #[cfg(unix)]
            Self::Daemon(d) => d.subscribe_events(),
        }
    }

    pub async fn daemon_shutdown(&self) -> Result<(), AppError> {
        match self {
            Self::Local(_) => Ok(()),
            #[cfg(unix)]
            Self::Daemon(d) => {
                let _: Value = d.call("shutdown", json!({})).await?;
                Ok(())
            }
        }
    }

    pub async fn connect(&self, profile_id: String, revision: u64) -> Result<String, AppError> {
        match self {
            Self::Local(svc) => svc.connect(profile_id, revision).await,
            #[cfg(unix)]
            Self::Daemon(d) => {
                d.call(
                    "connect",
                    json!({ "profile_id": profile_id, "revision": revision }),
                )
                .await
            }
        }
    }

    pub async fn disconnect(&self, reason: Option<String>) -> Result<AppSnapshot, AppError> {
        match self {
            Self::Local(svc) => svc.disconnect(reason).await,
            #[cfg(unix)]
            Self::Daemon(d) => {
                d.call_snapshot("disconnect", json!({ "reason": reason }))
                    .await
            }
        }
    }

    pub async fn cancel_operation(&self, operation_id: String) -> Result<AppSnapshot, AppError> {
        match self {
            Self::Local(svc) => svc.cancel_operation(operation_id).await,
            #[cfg(unix)]
            Self::Daemon(d) => {
                d.call_snapshot("cancel_operation", json!({ "operation_id": operation_id }))
                    .await
            }
        }
    }

    pub async fn resync_session(&self) -> Result<AppSnapshot, AppError> {
        match self {
            Self::Local(svc) => svc.resync_session().await,
            #[cfg(unix)]
            Self::Daemon(d) => d.call_snapshot("resync_session", json!({})).await,
        }
    }

    pub async fn recheck_recovery(&self) -> Result<AppSnapshot, AppError> {
        match self {
            Self::Local(svc) => svc.recheck_recovery().await,
            #[cfg(unix)]
            Self::Daemon(d) => d.call_snapshot("recheck_recovery", json!({})).await,
        }
    }

    pub async fn select_node(
        &self,
        session_id: Option<String>,
        group_tag: String,
        member_tag: String,
    ) -> Result<AppSnapshot, AppError> {
        match self {
            Self::Local(svc) => svc.select_node(session_id, group_tag, member_tag).await,
            #[cfg(unix)]
            Self::Daemon(d) => {
                d.call_snapshot(
                    "select_node",
                    json!({
                        "session_id": session_id,
                        "group_tag": group_tag,
                        "member_tag": member_tag,
                    }),
                )
                .await
            }
        }
    }

    pub async fn set_routing_mode(
        &self,
        mode: LocalProxyRoutingMode,
    ) -> Result<AppSnapshot, AppError> {
        match self {
            Self::Local(svc) => svc.set_routing_mode(mode).await,
            #[cfg(unix)]
            Self::Daemon(d) => {
                d.call_snapshot("set_routing_mode", json!({ "mode": mode }))
                    .await
            }
        }
    }

    pub async fn probe_nodes(
        &self,
        session_id: String,
        members: Vec<String>,
    ) -> Result<ProbeBatchData, AppError> {
        match self {
            Self::Local(svc) => {
                let batch = svc.probe_nodes(session_id, members).await?;
                Ok(ProbeBatchData {
                    delays: batch.delays,
                    countries: batch
                        .countries
                        .into_iter()
                        .map(|c| c.map(str::to_string))
                        .collect(),
                })
            }
            #[cfg(unix)]
            Self::Daemon(d) => {
                d.call(
                    "probe_nodes",
                    json!({ "session_id": session_id, "members": members }),
                )
                .await
            }
        }
    }

    pub async fn update_preferences(
        &self,
        prefs: UserPreferences,
    ) -> Result<UserPreferences, AppError> {
        match self {
            Self::Local(svc) => svc.update_preferences(prefs),
            #[cfg(unix)]
            Self::Daemon(d) => {
                let updated: UserPreferences = d
                    .call("update_preferences", json!({ "prefs": prefs }))
                    .await?;
                d.refresh_cached_snapshot().await;
                Ok(updated)
            }
        }
    }

    pub async fn preview_import_file(
        &self,
        path: String,
        suggested_name: Option<String>,
    ) -> Result<ImportPreview, AppError> {
        let path = absolute_path(path)?;
        match self {
            Self::Local(svc) => svc.preview_import_file(path, suggested_name),
            #[cfg(unix)]
            Self::Daemon(d) => {
                d.call(
                    "preview_import_file",
                    json!({ "path": path, "suggested_name": suggested_name }),
                )
                .await
            }
        }
    }

    pub async fn preview_import_url(
        &self,
        url: String,
        allow_http: bool,
        suggested_name: Option<String>,
    ) -> Result<ImportPreview, AppError> {
        match self {
            Self::Local(svc) => svc.preview_import_url(url, allow_http, suggested_name).await,
            #[cfg(unix)]
            Self::Daemon(d) => {
                d.call(
                    "preview_import_url",
                    json!({ "url": url, "allow_http": allow_http, "suggested_name": suggested_name }),
                )
                .await
            }
        }
    }

    pub async fn stage_rules(
        &self,
        preview_id: String,
        raw_sha256: String,
        consent_http: bool,
    ) -> Result<StageResult, AppError> {
        match self {
            Self::Local(svc) => svc.stage_rules(preview_id, raw_sha256, consent_http).await,
            #[cfg(unix)]
            Self::Daemon(d) => {
                d.call(
                    "stage_rules",
                    json!({
                        "preview_id": preview_id,
                        "raw_sha256": raw_sha256,
                        "consent_http": consent_http,
                    }),
                )
                .await
            }
        }
    }

    pub async fn commit_profile(
        &self,
        staged_id: String,
        name: String,
        replace_revision: Option<u64>,
        activate: bool,
    ) -> Result<ProfileSummary, AppError> {
        match self {
            Self::Local(svc) => svc.commit_profile(staged_id, name, replace_revision, activate),
            #[cfg(unix)]
            Self::Daemon(d) => {
                let sum: ProfileSummary = d
                    .call(
                        "commit_profile",
                        json!({
                            "staged_id": staged_id,
                            "name": name,
                            "replace_revision": replace_revision,
                            "activate": activate,
                        }),
                    )
                    .await?;
                d.refresh_cached_snapshot().await;
                Ok(sum)
            }
        }
    }

    pub async fn save_preview_only(
        &self,
        preview_id: String,
        name: String,
    ) -> Result<ProfileSummary, AppError> {
        match self {
            Self::Local(svc) => svc.save_preview_only(preview_id, name),
            #[cfg(unix)]
            Self::Daemon(d) => {
                let sum: ProfileSummary = d
                    .call(
                        "save_preview_only",
                        json!({ "preview_id": preview_id, "name": name }),
                    )
                    .await?;
                d.refresh_cached_snapshot().await;
                Ok(sum)
            }
        }
    }

    pub async fn activate_profile(
        &self,
        profile_id: String,
        disconnect_if_connected: bool,
    ) -> Result<AppSnapshot, AppError> {
        match self {
            Self::Local(svc) => {
                svc.activate_profile(profile_id, disconnect_if_connected)
                    .await
            }
            #[cfg(unix)]
            Self::Daemon(d) => {
                // Keep the legacy wire key for older daemons.
                d.call_snapshot(
                    "activate_profile",
                    json!({ "profile_id": profile_id, "allow_http": disconnect_if_connected }),
                )
                .await
            }
        }
    }

    pub async fn rollback_profile(&self, profile_id: String) -> Result<ProfileSummary, AppError> {
        match self {
            Self::Local(svc) => svc.rollback_profile(profile_id),
            #[cfg(unix)]
            Self::Daemon(d) => {
                let sum: ProfileSummary = d
                    .call("rollback_profile", json!({ "profile_id": profile_id }))
                    .await?;
                d.refresh_cached_snapshot().await;
                Ok(sum)
            }
        }
    }

    pub async fn delete_profile(&self, profile_id: String) -> Result<AppSnapshot, AppError> {
        match self {
            Self::Local(svc) => svc.delete_profile(profile_id),
            #[cfg(unix)]
            Self::Daemon(d) => {
                d.call_snapshot("delete_profile", json!({ "profile_id": profile_id }))
                    .await
            }
        }
    }

    pub async fn refresh_profile_preview(
        &self,
        profile_id: String,
        allow_http: bool,
    ) -> Result<ImportPreview, AppError> {
        match self {
            Self::Local(svc) => svc.refresh_profile_preview(profile_id, allow_http).await,
            #[cfg(unix)]
            Self::Daemon(d) => {
                d.call(
                    "refresh_profile_preview",
                    json!({ "profile_id": profile_id, "allow_http": allow_http }),
                )
                .await
            }
        }
    }

    pub async fn begin_portal_login(
        &self,
        base_url: String,
        user_name: String,
        password: String,
    ) -> Result<Value, AppError> {
        match self {
            Self::Local(svc) => {
                let step = svc
                    .begin_portal_login(base_url, user_name, password, None, None, None)
                    .await?;
                serde_json::to_value(&step).map_err(|_| serialize_error())
            }
            #[cfg(unix)]
            Self::Daemon(d) => {
                d.call(
                    "begin_portal_login",
                    json!({
                        "base_url": base_url,
                        "user_name": user_name,
                        "password": password,
                    }),
                )
                .await
            }
        }
    }

    pub async fn resume_portal_login(
        &self,
        waiting_id: String,
        server: Option<String>,
    ) -> Result<Value, AppError> {
        match self {
            Self::Local(svc) => {
                let step = svc.resume_portal_login(waiting_id, server).await?;
                serde_json::to_value(&step).map_err(|_| serialize_error())
            }
            #[cfg(unix)]
            Self::Daemon(d) => {
                d.call(
                    "resume_portal_login",
                    json!({ "waiting_id": waiting_id, "server": server }),
                )
                .await
            }
        }
    }

    pub async fn discard_portal_login(&self, handle: String) -> Result<(), AppError> {
        match self {
            Self::Local(svc) => {
                let _ = svc.discard_portal_login(&handle).await;
                Ok(())
            }
            #[cfg(unix)]
            Self::Daemon(d) => {
                let _: Value = d
                    .call("discard_portal_login", json!({ "handle": handle }))
                    .await?;
                Ok(())
            }
        }
    }

    pub async fn cleanup_unused_portal_logins(&self) -> Result<(), AppError> {
        match self {
            Self::Local(svc) => {
                svc.cleanup_unused_portal_logins().await;
                Ok(())
            }
            #[cfg(unix)]
            Self::Daemon(d) => {
                let _: Value = d.call("cleanup_unused_portal_logins", json!({})).await?;
                Ok(())
            }
        }
    }

    pub async fn portal_devices(&self, profile_id: String) -> Result<Devices, AppError> {
        match self {
            Self::Local(svc) => parse_json(
                serde_json::to_value(svc.portal_devices(&profile_id).await?)
                    .map_err(|_| serialize_error())?,
            ),
            #[cfg(unix)]
            Self::Daemon(d) => {
                d.call("portal_devices", json!({ "profile_id":profile_id }))
                    .await
            }
        }
    }

    pub async fn revoke_device(&self, profile_id: String, device: String) -> Result<(), AppError> {
        match self {
            Self::Local(svc) => {
                svc.portal_revoke_device(&profile_id, &device).await?;
            }
            #[cfg(unix)]
            Self::Daemon(d) => {
                let _: Value = d
                    .call(
                        "portal_revoke_device",
                        json!({"profile_id":profile_id, "device":device}),
                    )
                    .await?;
            }
        }
        Ok(())
    }

    pub async fn mark_read(&self, profile_id: String) -> Result<(), AppError> {
        match self {
            Self::Local(svc) => {
                svc.portal_mark_announcements_read(&profile_id, vec![], true)
                    .await?;
            }
            #[cfg(unix)]
            Self::Daemon(d) => {
                let _: Value = d
                    .call("portal_mark_read", json!({"profile_id":profile_id}))
                    .await?;
            }
        }
        Ok(())
    }

    pub async fn sync_portal_config(
        &self,
        profile_id: String,
        revision: u64,
    ) -> Result<SyncResult, AppError> {
        match self {
            Self::Local(svc) => {
                let res = svc.sync_portal_config(&profile_id, revision).await?;
                parse_json(serde_json::to_value(&res).map_err(|_| serialize_error())?)
            }
            #[cfg(unix)]
            Self::Daemon(d) => {
                d.call(
                    "sync_portal_config",
                    json!({ "profile_id": profile_id, "revision": revision }),
                )
                .await
            }
        }
    }

    pub async fn portal_overview(&self, profile_id: String) -> Result<PortalOverview, AppError> {
        match self {
            Self::Local(svc) => {
                let res = svc.portal_overview(&profile_id).await?;
                parse_json(serde_json::to_value(&res).map_err(|_| serialize_error())?)
            }
            #[cfg(unix)]
            Self::Daemon(d) => {
                d.call("portal_overview", json!({ "profile_id": profile_id }))
                    .await
            }
        }
    }

    pub async fn portal_announcements(&self, profile_id: String) -> Result<Value, AppError> {
        match self {
            Self::Local(svc) => {
                let res = svc.portal_announcements(&profile_id).await?;
                serde_json::to_value(&res).map_err(|_| serialize_error())
            }
            #[cfg(unix)]
            Self::Daemon(d) => {
                d.call("portal_announcements", json!({ "profile_id": profile_id }))
                    .await
            }
        }
    }

    pub async fn portal_logout(&self, profile_id: String) -> Result<Value, AppError> {
        match self {
            Self::Local(svc) => {
                let res = svc.portal_logout(&profile_id).await?;
                serde_json::to_value(&res).map_err(|_| serialize_error())
            }
            #[cfg(unix)]
            Self::Daemon(d) => {
                d.call("portal_logout", json!({ "profile_id": profile_id }))
                    .await
            }
        }
    }

    pub async fn prepare_core_online(&self) -> Result<CoreInfo, AppError> {
        match self {
            Self::Local(svc) => svc.prepare_core_online().await,
            #[cfg(unix)]
            Self::Daemon(d) => d.call("prepare_core_online", json!({})).await,
        }
    }

    pub async fn prepare_core_offline(&self, path: String) -> Result<CoreInfo, AppError> {
        let path = absolute_path(path)?;
        match self {
            Self::Local(svc) => svc.prepare_core_offline(path).await,
            #[cfg(unix)]
            Self::Daemon(d) => {
                d.call("prepare_core_offline", json!({ "path": path }))
                    .await
            }
        }
    }

    pub async fn inspect_core(&self) -> Result<CoreInfo, AppError> {
        match self {
            Self::Local(svc) => Ok(svc.inspect_core()),
            #[cfg(unix)]
            Self::Daemon(d) => d.call("inspect_core", json!({})).await,
        }
    }

    pub async fn check_app_update(&self) -> Result<AppUpdateInfo, AppError> {
        match self {
            Self::Local(svc) => svc.check_app_update().await,
            #[cfg(unix)]
            Self::Daemon(d) => d.call("check_app_update", json!({})).await,
        }
    }

    pub async fn clear_logs(&self) -> Result<AppSnapshot, AppError> {
        match self {
            Self::Local(svc) => svc.clear_logs(),
            #[cfg(unix)]
            Self::Daemon(d) => d.call_snapshot("clear_logs", json!({})).await,
        }
    }

    pub async fn export_sanitized_logs(&self) -> Result<String, AppError> {
        match self {
            Self::Local(svc) => Ok(svc.export_sanitized_logs()),
            #[cfg(unix)]
            Self::Daemon(d) => d.call("export_sanitized_logs", json!({})).await,
        }
    }
}

fn serialize_error() -> AppError {
    AppError::new(
        ErrorCode::Internal,
        ErrorStage::Internal,
        "内部响应序列化失败",
    )
}

#[allow(dead_code)]
pub fn parse_json<T: DeserializeOwned>(value: Value) -> Result<T, AppError> {
    serde_json::from_value(value).map_err(|_| {
        AppError::new(
            ErrorCode::Internal,
            ErrorStage::Internal,
            "控制接口响应格式无效",
        )
    })
}
