use chengliu_contract::{ImportPreview, LocalProxyRoutingMode, ProxyMode, UserPreferences};

pub fn force_local_proxy_prefs(mut prefs: UserPreferences) -> UserPreferences {
    prefs.proxy_mode = ProxyMode::LocalProxy;
    prefs
}

pub fn block_reason_from_issues(can_activate: bool, messages: Vec<String>) -> Option<String> {
    if can_activate {
        return None;
    }
    let non_empty: Vec<String> = messages
        .into_iter()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .take(2)
        .collect();
    if non_empty.is_empty() {
        Some("配置未通过安全检查（白名单校验未通过）".to_string())
    } else {
        Some(non_empty.join("；"))
    }
}

pub fn preview_block_reason(preview: &ImportPreview) -> Option<String> {
    block_reason_from_issues(
        preview.summary.can_activate,
        preview
            .summary
            .blocking_issues
            .iter()
            .map(|i| i.message.clone())
            .collect(),
    )
}

pub fn short_notice(s: &str, max_chars: usize) -> String {
    let trimmed = s.trim();
    if trimmed.chars().count() <= max_chars {
        trimmed.to_string()
    } else {
        let prefix: String = trimmed.chars().take(max_chars.saturating_sub(1)).collect();
        format!("{prefix}…")
    }
}

pub fn routing_mode_label(mode: LocalProxyRoutingMode) -> &'static str {
    match mode {
        LocalProxyRoutingMode::Rule => "规则",
        LocalProxyRoutingMode::Global => "全局",
        LocalProxyRoutingMode::Direct => "直连",
    }
}

#[cfg(windows)]
pub fn phase_label(phase: chengliu_contract::ConnectionPhase) -> &'static str {
    use chengliu_contract::ConnectionPhase::*;
    match phase {
        MissingCore => "缺少代理核心",
        MissingProfile => "缺少可用配置",
        ProfileNeedsReview => "配置需要确认",
        Disconnected => "未连接",
        Preparing => "准备中",
        AwaitingElevation => "等待授权",
        Starting => "正在连接",
        Connected => "已连接",
        ControlApiLost => "控制连接中断",
        Disconnecting => "正在断开",
        Failed => "连接失败",
        RecoveryPending => "网络待恢复",
    }
}

#[cfg(windows)]
use chengliu_app::{AppConfig, AppService, WindowsKernelRuntime};
#[cfg(windows)]
use chengliu_windows_runtime::elevation::locate_helper_exe;
#[cfg(windows)]
use chengliu_windows_runtime::{ensure_supported_windows10, HelperLaunchMode, ProfileStore};
#[cfg(windows)]
use std::path::{Path, PathBuf};
#[cfg(windows)]
use std::sync::Arc;

#[cfg(windows)]
pub async fn init_service(
    data_dir: &Path,
) -> Result<(Arc<AppService>, Arc<WindowsKernelRuntime>), String> {
    ensure_supported_windows10().map_err(|e| e.user_message)?;
    std::fs::create_dir_all(data_dir).map_err(|e| format!("无法创建数据目录：{e}"))?;
    let store = ProfileStore::new(data_dir.to_path_buf()).map_err(|e| e.user_message)?;
    let helper_exe = locate_helper_exe().ok_or_else(|| {
        "程序所在目录缺少 chengliu-helper.exe，请将完整预览包解压后再运行".to_string()
    })?;
    let runtime = Arc::new(WindowsKernelRuntime::new(
        HelperLaunchMode::ElevatedUac { helper_exe },
        store.clone(),
    ));
    let svc = AppService::new(
        store,
        runtime.clone(),
        AppConfig {
            require_http_consent: false,
            ..Default::default()
        },
    )
    .map_err(|e| e.user_message)?;

    let current_prefs = svc.get_snapshot().preferences;
    let enforced = force_local_proxy_prefs(current_prefs);
    svc.update_preferences(enforced)
        .map_err(|e| e.user_message)?;
    let _ = svc.inspect_recovery().await;
    Ok((svc, runtime))
}

#[cfg(windows)]
pub fn default_data_dir() -> PathBuf {
    ProfileStore::default_root()
}

#[cfg(windows)]
async fn commit_preview(svc: &Arc<AppService>, preview: ImportPreview) -> Result<String, String> {
    if let Some(reason) = preview_block_reason(&preview) {
        return Err(reason);
    }
    let staged = svc
        .stage_rules(
            preview.preview_id.clone(),
            preview.raw_sha256.clone(),
            false,
        )
        .await
        .map_err(|e| e.user_message)?;
    if !staged.kernel_check_passed {
        return Err(staged.kernel_check_message);
    }
    let name = preview.suggested_name.trim().to_string();
    let name = if name.is_empty() {
        "导入配置".to_string()
    } else {
        name
    };
    let summary = svc
        .commit_profile(staged.staged_id, name, None, true)
        .map_err(|e| e.user_message)?;
    Ok(format!(
        "已导入配置「{}」（{} 个节点）",
        summary.name, summary.node_count
    ))
}

#[cfg(windows)]
pub async fn import_file_and_commit(svc: &Arc<AppService>, path: String) -> Result<String, String> {
    let trimmed = path.trim().to_string();
    if trimmed.is_empty() {
        return Err("请先填写或拖入 JSON 配置文件路径".to_string());
    }
    let preview = svc
        .preview_import_file(trimmed, None)
        .map_err(|e| e.user_message)?;
    commit_preview(svc, preview).await
}

#[cfg(windows)]
pub async fn import_url_and_commit(svc: &Arc<AppService>, url: String) -> Result<String, String> {
    let trimmed = url.trim().to_string();
    if trimmed.is_empty() {
        return Err("请输入订阅链接".to_string());
    }
    let preview = svc
        .preview_import_url(trimmed, true, None)
        .await
        .map_err(|e| e.user_message)?;
    commit_preview(svc, preview).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use chengliu_contract::LocalProxyRoutingMode;

    #[test]
    fn force_local_proxy_overrides_tun_and_keeps_routing_mode() {
        let prefs = UserPreferences {
            proxy_mode: ProxyMode::Tun,
            local_proxy_routing_mode: LocalProxyRoutingMode::Global,
            local_proxy_port: 3068,
            ..Default::default()
        };
        let forced = force_local_proxy_prefs(prefs);
        assert_eq!(forced.proxy_mode, ProxyMode::LocalProxy);
        assert_eq!(
            forced.local_proxy_routing_mode,
            LocalProxyRoutingMode::Global
        );
        assert_eq!(forced.local_proxy_port, 3068);
    }

    #[test]
    fn block_reason_handles_valid_blocked_and_empty_issues() {
        assert_eq!(block_reason_from_issues(true, vec!["x".into()]), None);
        assert_eq!(
            block_reason_from_issues(false, vec![]).as_deref(),
            Some("配置未通过安全检查（白名单校验未通过）")
        );
        assert_eq!(
            block_reason_from_issues(false, vec!["问题一".into(), "  ".into(), "问题二".into()])
                .as_deref(),
            Some("问题一；问题二".to_string()).as_deref()
        );
    }

    #[test]
    fn short_notice_truncates_on_char_boundary() {
        assert_eq!(short_notice("你好世界", 10), "你好世界");
        assert_eq!(short_notice("abcdefgh", 5), "abcd…");
    }

    #[test]
    fn routing_mode_labels_are_distinct() {
        assert_eq!(routing_mode_label(LocalProxyRoutingMode::Rule), "规则");
        assert_eq!(routing_mode_label(LocalProxyRoutingMode::Global), "全局");
        assert_eq!(routing_mode_label(LocalProxyRoutingMode::Direct), "直连");
    }
}
