use super::materialize::{
    ensure_direct_outbound, find_direct_dns_server, is_leading_infra_dns_rule,
    is_leading_infra_route_rule,
};
use chengliu_contract::{
    AppError, AppMatchKind, AppRouting, AppRule, AppRuleTarget, ErrorCode, ErrorStage, IpTarget,
};
use serde_json::{json, Map, Value};
use std::collections::HashSet;

pub const MAX_APP_RULES: usize = 512;

/// Executables owned by Chengliu / sing-box that must never be routed back into
/// the proxy or rejected, preventing routing loops and control-plane lockouts.
const PROTECTED_PROCESS_NAMES: &[&str] = &[
    "sing-box.exe",
    "chengliu-helper.exe",
    "chengliu.exe",
    "chengliu-tui.exe",
    "sing-box",
    "chengliu-tui",
    "chengliu-linux-helper",
    "chengliu",
];

fn invalid(message: impl Into<String>) -> AppError {
    AppError::new(ErrorCode::ValidationFailed, ErrorStage::Validate, message)
        .with_field("app_routing")
}

fn is_protected_executable(name_lower: &str) -> bool {
    PROTECTED_PROCESS_NAMES.contains(&name_lower)
}

fn extract_exe_name_lower(path: &str) -> &str {
    path.rsplit(['\\', '/']).next().unwrap_or(path)
}

fn normalize_process_name_for_platform(
    raw: &str,
    index: usize,
    is_windows: bool,
) -> Result<String, AppError> {
    let trimmed = raw.trim().trim_matches('"').trim();
    if trimmed.is_empty() || trimmed.len() > 255 {
        return Err(invalid(format!("第 {} 条软件规则的进程名无效", index + 1)));
    }
    if trimmed.chars().any(|c| {
        c.is_control()
            || matches!(
                c,
                '\\' | '/' | ':' | '*' | '?' | '"' | '<' | '>' | '|'
            )
    }) {
        let example = if is_windows { "chrome.exe" } else { "curl" };
        return Err(invalid(format!(
            "第 {} 条软件规则的进程名包含非法字符，请仅填写可执行文件名（如 {example}）",
            index + 1
        )));
    }
    let normalized = if is_windows && !trimmed.contains('.') {
        format!("{trimmed}.exe")
    } else {
        trimmed.to_owned()
    };
    if is_protected_executable(&normalized.to_ascii_lowercase()) {
        return Err(invalid(format!(
            "不能将澄流核心进程（{normalized}）加入软件分流规则，以免造成回环或断联"
        )));
    }
    Ok(normalized)
}

fn normalize_process_path_for_platform(
    raw: &str,
    index: usize,
    is_windows: bool,
) -> Result<String, AppError> {
    let trimmed = raw.trim().trim_matches('"').trim();
    if trimmed.is_empty() || trimmed.len() > 512 {
        return Err(invalid(format!("第 {} 条软件规则的程序路径无效", index + 1)));
    }
    if trimmed
        .chars()
        .any(|c| c.is_control() || matches!(c, '*' | '?' | '"' | '<' | '>' | '|'))
    {
        return Err(invalid(format!(
            "第 {} 条软件规则的程序路径包含非法字符",
            index + 1
        )));
    }
    if is_windows {
        let normalized = trimmed.replace('/', "\\");
        let bytes = normalized.as_bytes();
        let is_drive_abs = bytes.len() >= 4
            && bytes[0].is_ascii_alphabetic()
            && bytes[1] == b':'
            && bytes[2] == b'\\';
        let is_unc_abs = normalized.starts_with(r"\\") && normalized.len() >= 5;
        if !is_drive_abs && !is_unc_abs {
            return Err(invalid(format!(
                "第 {} 条软件规则需要使用完整绝对路径（例如 C:\\Program Files\\...\\app.exe）",
                index + 1
            )));
        }
        let file_name = extract_exe_name_lower(&normalized);
        if file_name.is_empty() || !file_name.to_ascii_lowercase().ends_with(".exe") {
            return Err(invalid(format!(
                "第 {} 条软件规则的程序路径必须指向 .exe 可执行文件",
                index + 1
            )));
        }
        if is_protected_executable(&file_name.to_ascii_lowercase()) {
            return Err(invalid(format!(
                "不能将澄流核心进程（{file_name}）加入软件分流规则，以免造成回环或断联"
            )));
        }
        Ok(normalized)
    } else {
        if !trimmed.starts_with('/') || trimmed.contains('\\') {
            return Err(invalid(format!(
                "第 {} 条软件规则需要使用完整绝对路径（例如 /usr/bin/curl）",
                index + 1
            )));
        }
        if trimmed.split('/').any(|seg| seg == "..") {
            return Err(invalid(format!(
                "第 {} 条软件规则的程序路径不能包含 `..`",
                index + 1
            )));
        }
        let file_name = extract_exe_name_lower(trimmed);
        if file_name.is_empty() {
            return Err(invalid(format!(
                "第 {} 条软件规则的程序路径必须指向具体可执行文件",
                index + 1
            )));
        }
        if is_protected_executable(&file_name.to_ascii_lowercase()) {
            return Err(invalid(format!(
                "不能将澄流核心进程（{file_name}）加入软件分流规则，以免造成回环或断联"
            )));
        }
        Ok(trimmed.to_owned())
    }
}

/// Validate and normalize per-app routing preferences for a specific platform.
pub fn normalize_app_routing_for_platform(
    input: &AppRouting,
    is_windows: bool,
) -> Result<AppRouting, AppError> {
    if input.rules.len() > MAX_APP_RULES {
        return Err(invalid(format!(
            "最多可添加 {MAX_APP_RULES} 条软件分流规则"
        )));
    }
    if input.rules.is_empty() && input.fallback.is_some() {
        return Err(invalid("请先添加至少一个软件，或将其余软件设为跟随配置"));
    }

    let mut seen: HashSet<(AppMatchKind, String)> = HashSet::new();
    let mut rules = Vec::with_capacity(input.rules.len());
    for (i, rule) in input.rules.iter().enumerate() {
        let value = match rule.match_kind {
            AppMatchKind::ProcessName => {
                normalize_process_name_for_platform(&rule.value, i, is_windows)?
            }
            AppMatchKind::ProcessPath => {
                normalize_process_path_for_platform(&rule.value, i, is_windows)?
            }
        };
        let key = (
            rule.match_kind,
            if is_windows {
                value.to_ascii_lowercase()
            } else {
                value.clone()
            },
        );
        if !seen.insert(key) {
            return Err(invalid(format!("第 {} 条软件规则与已有规则重复", i + 1)));
        }
        let label = rule
            .label
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| s.chars().take(96).collect::<String>());
        rules.push(AppRule {
            value,
            match_kind: rule.match_kind,
            target: rule.target,
            label,
        });
    }

    Ok(AppRouting {
        rules,
        fallback: input.fallback,
    })
}

/// Validate and normalize per-app routing preferences at both the UI
/// preference boundary and the runtime trust boundary.
pub fn normalize_app_routing(input: &AppRouting) -> Result<AppRouting, AppError> {
    normalize_app_routing_for_platform(input, cfg!(windows))
}

pub(super) fn apply(
    root: &mut Map<String, Value>,
    selector: &str,
    settings: &AppRouting,
    preserved_ip_rule_count: usize,
) -> Result<(), AppError> {
    let settings = normalize_app_routing(settings)?;
    if settings.rules.is_empty() {
        return Ok(());
    }

    let needs_direct = settings.fallback == Some(IpTarget::Direct)
        || settings
            .rules
            .iter()
            .any(|r| r.target == AppRuleTarget::Direct);
    let direct = if needs_direct {
        ensure_direct_outbound(root)
            .ok_or_else(|| invalid("当前配置缺少出站列表，无法应用软件分流规则"))?
    } else {
        String::new()
    };

    let mut direct_names: Vec<String> = Vec::new();
    let mut direct_paths: Vec<String> = Vec::new();
    let mut proxy_names: Vec<String> = Vec::new();
    let mut proxy_paths: Vec<String> = Vec::new();

    let mut inserted_route_rules: Vec<Value> = Vec::with_capacity(settings.rules.len());
    for rule in &settings.rules {
        let matcher_key = match rule.match_kind {
            AppMatchKind::ProcessName => "process_name",
            AppMatchKind::ProcessPath => "process_path",
        };
        let mut obj = Map::new();
        obj.insert(matcher_key.into(), json!([rule.value]));
        match rule.target {
            AppRuleTarget::Direct => {
                obj.insert("outbound".into(), json!(direct));
                match rule.match_kind {
                    AppMatchKind::ProcessName => direct_names.push(rule.value.clone()),
                    AppMatchKind::ProcessPath => direct_paths.push(rule.value.clone()),
                }
            }
            AppRuleTarget::Proxy => {
                obj.insert("outbound".into(), json!(selector));
                match rule.match_kind {
                    AppMatchKind::ProcessName => proxy_names.push(rule.value.clone()),
                    AppMatchKind::ProcessPath => proxy_paths.push(rule.value.clone()),
                }
            }
            AppRuleTarget::Block => {
                obj.insert("action".into(), json!("reject"));
            }
        }
        inserted_route_rules.push(Value::Object(obj));
    }

    let route = root
        .entry("route".to_string())
        .or_insert_with(|| json!({}))
        .as_object_mut()
        .ok_or_else(|| invalid("当前配置的路由格式不正确"))?;

    if let Some(fallback) = settings.fallback {
        let final_out = match fallback {
            IpTarget::Direct => direct.as_str(),
            IpTarget::Proxy => selector,
        };
        route.insert("final".into(), json!(final_out));
    }

    let rules = route
        .entry("rules".to_string())
        .or_insert_with(|| json!([]))
        .as_array_mut()
        .ok_or_else(|| invalid("当前配置的路由规则格式不正确"))?;

    let infra_count = rules
        .iter()
        .take_while(|r| is_leading_infra_route_rule(r))
        .count();

    // When a whitelist/blacklist fallback is configured for unmatched apps
    // (e.g. "only proxy selected apps, direct everything else"), drop broad
    // subscription rules while preserving leading infra + explicit IP rules.
    if settings.fallback.is_some() {
        let keep = (infra_count + preserved_ip_rule_count).min(rules.len());
        rules.truncate(keep);
    }

    rules.splice(infra_count..infra_count, inserted_route_rules);

    // Split DNS for per-app rules when a direct DNS resolver is available:
    // - Explicit Direct apps use direct DNS so domestic/intranet CDNs resolve locally.
    // - In whitelist mode (fallback == Some(Direct)), explicit Proxy apps stay on
    //   dns.final while unmatched direct apps fall back to direct DNS.
    if let Some(direct_dns) = find_direct_dns_server(root) {
        if let Some(dns_obj) = root.get_mut("dns").and_then(Value::as_object_mut) {
            let original_final = dns_obj
                .get("final")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string);

            let mut dns_inserts: Vec<Value> = Vec::new();
            if !direct_names.is_empty() {
                dns_inserts.push(json!({
                    "process_name": direct_names,
                    "server": direct_dns,
                }));
            }
            if !direct_paths.is_empty() {
                dns_inserts.push(json!({
                    "process_path": direct_paths,
                    "server": direct_dns,
                }));
            }
            if settings.fallback == Some(IpTarget::Direct) {
                if let Some(proxy_dns) = original_final
                    .as_deref()
                    .filter(|p| *p != direct_dns.as_str())
                {
                    if !proxy_names.is_empty() {
                        dns_inserts.push(json!({
                            "process_name": proxy_names,
                            "server": proxy_dns,
                        }));
                    }
                    if !proxy_paths.is_empty() {
                        dns_inserts.push(json!({
                            "process_path": proxy_paths,
                            "server": proxy_dns,
                        }));
                    }
                    dns_obj.insert("final".into(), json!(direct_dns));
                }
            }

            if !dns_inserts.is_empty() {
                let dns_rules = dns_obj
                    .entry("rules".to_string())
                    .or_insert_with(|| json!([]))
                    .as_array_mut();
                if let Some(dns_rules) = dns_rules {
                    let dns_insert_at = dns_rules
                        .iter()
                        .take_while(|r| is_leading_infra_dns_rule(r))
                        .count();
                    if settings.fallback == Some(IpTarget::Direct) {
                        dns_rules.truncate(dns_insert_at);
                    }
                    dns_rules.splice(dns_insert_at..dns_insert_at, dns_inserts);
                }
            }
        }
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_names_paths_and_rejects_invalid_or_protected_rules() {
        let normalized = normalize_app_routing_for_platform(
            &AppRouting {
                rules: vec![
                    AppRule {
                        value: " chrome ".into(),
                        match_kind: AppMatchKind::ProcessName,
                        target: AppRuleTarget::Proxy,
                        label: Some(" Google Chrome ".into()),
                    },
                    AppRule {
                        value: "\"C:/Program Files/WeChat/WeChat.exe\"".into(),
                        match_kind: AppMatchKind::ProcessPath,
                        target: AppRuleTarget::Direct,
                        label: None,
                    },
                ],
                fallback: Some(IpTarget::Direct),
            },
            true,
        )
        .unwrap();

        assert_eq!(normalized.rules[0].value, "chrome.exe");
        assert_eq!(normalized.rules[0].label.as_deref(), Some("Google Chrome"));
        assert_eq!(
            normalized.rules[1].value,
            r"C:\Program Files\WeChat\WeChat.exe"
        );

        // Protected Chengliu / sing-box processes must be rejected.
        for bad in ["sing-box.exe", "CHENGLIU-HELPER.EXE", "chengliu.exe"] {
            assert!(normalize_app_routing_for_platform(
                &AppRouting {
                    rules: vec![AppRule {
                        value: bad.into(),
                        match_kind: AppMatchKind::ProcessName,
                        target: AppRuleTarget::Block,
                        label: None,
                    }],
                    fallback: None,
                },
                true,
            )
            .is_err());
        }

        // Case-insensitive duplicates rejected on Windows.
        assert!(normalize_app_routing_for_platform(
            &AppRouting {
                rules: vec![
                    AppRule {
                        value: "WeChat.exe".into(),
                        match_kind: AppMatchKind::ProcessName,
                        target: AppRuleTarget::Direct,
                        label: None,
                    },
                    AppRule {
                        value: "wechat.exe".into(),
                        match_kind: AppMatchKind::ProcessName,
                        target: AppRuleTarget::Proxy,
                        label: None,
                    },
                ],
                fallback: None,
            },
            true,
        )
        .is_err());

        // Fallback without rules rejected.
        assert!(normalize_app_routing(&AppRouting {
            rules: vec![],
            fallback: Some(IpTarget::Direct),
        })
        .is_err());

        // Relative process_path rejected.
        assert!(normalize_app_routing_for_platform(
            &AppRouting {
                rules: vec![AppRule {
                    value: r"WeChat\WeChat.exe".into(),
                    match_kind: AppMatchKind::ProcessPath,
                    target: AppRuleTarget::Direct,
                    label: None,
                }],
                fallback: None,
            },
            true,
        )
        .is_err());
    }

    #[test]
    fn normalizes_linux_process_names_and_paths() {
        let normalized = normalize_app_routing_for_platform(
            &AppRouting {
                rules: vec![
                    AppRule {
                        value: " curl ".into(),
                        match_kind: AppMatchKind::ProcessName,
                        target: AppRuleTarget::Proxy,
                        label: None,
                    },
                    AppRule {
                        value: "/usr/bin/python3".into(),
                        match_kind: AppMatchKind::ProcessPath,
                        target: AppRuleTarget::Direct,
                        label: Some("Python".into()),
                    },
                ],
                fallback: None,
            },
            false,
        )
        .unwrap();
        assert_eq!(normalized.rules[0].value, "curl");
        assert_eq!(normalized.rules[1].value, "/usr/bin/python3");

        for bad in ["sing-box", "chengliu-tui", "/usr/bin/sing-box"] {
            let kind = if bad.starts_with('/') {
                AppMatchKind::ProcessPath
            } else {
                AppMatchKind::ProcessName
            };
            assert!(normalize_app_routing_for_platform(
                &AppRouting {
                    rules: vec![AppRule {
                        value: bad.into(),
                        match_kind: kind,
                        target: AppRuleTarget::Block,
                        label: None,
                    }],
                    fallback: None,
                },
                false,
            )
            .is_err());
        }

        assert!(normalize_app_routing_for_platform(
            &AppRouting {
                rules: vec![AppRule {
                    value: "/usr/bin/../bin/curl".into(),
                    match_kind: AppMatchKind::ProcessPath,
                    target: AppRuleTarget::Direct,
                    label: None,
                }],
                fallback: None,
            },
            false,
        )
        .is_err());
    }
}
