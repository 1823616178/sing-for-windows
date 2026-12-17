use super::*;
use std::net::IpAddr;

pub(super) fn validate_tun_parameters(obj: &Map<String, Value>, fp: &str) -> Result<(), AppError> {
    for key in ["auto_route", "strict_route"] {
        if obj.get(key).is_some_and(|value| !value.is_boolean()) {
            return Err(AppError::new(
                ErrorCode::ValidationFailed,
                ErrorStage::Validate,
                format!("字段 `{fp}.{key}` 必须是布尔值"),
            )
            .with_field(format!("{fp}.{key}")));
        }
    }
    if let Some(stack) = obj.get("stack") {
        if !matches!(stack.as_str(), Some("system" | "gvisor" | "mixed")) {
            return Err(AppError::new(
                ErrorCode::ValidationFailed,
                ErrorStage::Validate,
                format!("字段 `{fp}.stack` 仅支持 system、gvisor 或 mixed"),
            )
            .with_field(format!("{fp}.stack")));
        }
    }
    if let Some(mtu) = obj.get("mtu") {
        if !mtu.as_u64().is_some_and(|value| (576..=65_535).contains(&value)) {
            return Err(AppError::new(
                ErrorCode::ValidationFailed,
                ErrorStage::Validate,
                format!("字段 `{fp}.mtu` 必须是 576–65535 的整数"),
            )
            .with_field(format!("{fp}.mtu")));
        }
    }
    for key in ["address", "inet4_address", "inet6_address"] {
        let Some(value) = obj.get(key) else {
            continue;
        };
        let values: Vec<&Value> = if value.is_array() {
            value.as_array().unwrap().iter().collect()
        } else {
            vec![value]
        };
        for (index, entry) in values.iter().enumerate() {
            let cidr = entry.as_str().ok_or_else(|| {
                AppError::new(
                    ErrorCode::ValidationFailed,
                    ErrorStage::Validate,
                    format!("字段 `{fp}.{key}` 必须是 CIDR 字符串或字符串数组"),
                )
                .with_field(format!("{fp}.{key}[{index}]"))
            })?;
            let valid = cidr.split_once('/').is_some_and(|(ip, prefix)| {
                ip.trim()
                    .parse::<IpAddr>()
                    .ok()
                    .zip(prefix.trim().parse::<u8>().ok())
                    .is_some_and(|(ip, length)| {
                        length <= if ip.is_ipv4() { 32 } else { 128 }
                    })
            });
            if !valid {
                return Err(AppError::new(
                    ErrorCode::ValidationFailed,
                    ErrorStage::Validate,
                    format!("字段 `{fp}.{key}[{index}]` 不是有效的 CIDR 地址"),
                )
                .with_field(format!("{fp}.{key}[{index}]")));
            }
        }
    }
    Ok(())
}

pub(super) fn describe_outbound_protocol(typ: &str, obj: &Map<String, Value>) -> (String, String) {
    let proto = typ.to_ascii_uppercase();
    let mut parts: Vec<String> = Vec::new();
    if let Some(tr) = obj.get("transport").and_then(Value::as_object) {
        if let Some(tt) = tr.get("type").and_then(Value::as_str) {
            parts.push(tt.to_ascii_uppercase());
        }
    }
    if let Some(tls) = obj.get("tls").and_then(Value::as_object) {
        if tls.get("enabled").and_then(Value::as_bool).unwrap_or(false) {
            parts.push("TLS".to_string());
        }
    }
    let summary = if parts.is_empty() {
        proto.clone()
    } else {
        format!("{proto} · {}", parts.join(" + "))
    };
    (proto, summary)
}

pub(super) fn scan_forbidden_keys(val: &Value, path: &str, out: &mut Vec<ValidationIssue>) {
    match val {
        Value::Object(map) => {
            for (k, v) in map {
                let child = if path.is_empty() {
                    k.clone()
                } else {
                    format!("{path}.{k}")
                };
                if FORBIDDEN_PATH_KEYS.contains(&k.as_str()) {
                    out.push(ValidationIssue {
                        field_path: child.clone(),
                        blocking: true,
                        message: format!("安全白名单禁止配置项 `{k}`（任意文件路径或外部资源）"),
                    });
                }
                scan_forbidden_keys(v, &child, out);
            }
        }
        Value::Array(arr) => {
            for (i, item) in arr.iter().enumerate() {
                scan_forbidden_keys(item, &format!("{path}[{i}]"), out);
            }
        }
        _ => {}
    }
}

pub(super) fn validate_rule_set_refs(
    obj: &Map<String, Value>,
    known: &HashSet<String>,
    fp: &str,
) -> Result<(), AppError> {
    let Some(rs) = obj.get("rule_set") else {
        return Ok(());
    };
    match rs {
        Value::String(tag) => {
            if !known.contains(tag) {
                return Err(AppError::new(
                    ErrorCode::ValidationFailed,
                    ErrorStage::Validate,
                    format!("规则引用了不存在的规则集 `{tag}`"),
                )
                .with_field(format!("{fp}.rule_set")));
            }
        }
        Value::Array(arr) => {
            for (i, v) in arr.iter().enumerate() {
                let tag = v.as_str().ok_or_else(|| {
                    AppError::new(
                        ErrorCode::ValidationFailed,
                        ErrorStage::Validate,
                        "rule_set 元素必须是字符串",
                    )
                    .with_field(format!("{fp}.rule_set[{i}]"))
                })?;
                if !known.contains(tag) {
                    return Err(AppError::new(
                        ErrorCode::ValidationFailed,
                        ErrorStage::Validate,
                        format!("规则引用了不存在的规则集 `{tag}`"),
                    )
                    .with_field(format!("{fp}.rule_set[{i}]")));
                }
            }
        }
        _ => {
            return Err(AppError::new(
                ErrorCode::ValidationFailed,
                ErrorStage::Validate,
                "rule_set 必须是字符串或字符串数组",
            )
            .with_field(format!("{fp}.rule_set")));
        }
    }
    Ok(())
}

pub(super) fn detect_graph_cycle(
    edges: &HashMap<String, Vec<(String, String)>>,
) -> Option<(String, String)> {
    // 0 = unvisited, 1 = visiting, 2 = visited
    let mut state: HashMap<&str, u8> = HashMap::new();
    let mut keys: Vec<&str> = edges.keys().map(String::as_str).collect();
    keys.sort_unstable();

    fn dfs<'a>(
        node: &'a str,
        edges: &'a HashMap<String, Vec<(String, String)>>,
        state: &mut HashMap<&'a str, u8>,
    ) -> Option<(String, String)> {
        state.insert(node, 1);
        if let Some(neighbors) = edges.get(node) {
            for (next, fp) in neighbors {
                match state.get(next.as_str()).copied().unwrap_or(0) {
                    1 => return Some((fp.clone(), format!("{node} -> {next}"))),
                    0 => {
                        if let Some(found) = dfs(next.as_str(), edges, state) {
                            return Some(found);
                        }
                    }
                    _ => {}
                }
            }
        }
        state.insert(node, 2);
        None
    }

    for k in keys {
        if state.get(k).copied().unwrap_or(0) == 0 {
            if let Some(found) = dfs(k, edges, &mut state) {
                return Some(found);
            }
        }
    }
    None
}

pub(super) fn expect_object<'a>(
    val: &'a Value,
    fp: &str,
) -> Result<&'a Map<String, Value>, AppError> {
    val.as_object().ok_or_else(|| {
        AppError::new(
            ErrorCode::ValidationFailed,
            ErrorStage::Validate,
            format!("字段 `{fp}` 必须是 JSON 对象"),
        )
        .with_field(fp)
    })
}

pub(super) fn expect_array<'a>(val: &'a Value, fp: &str) -> Result<&'a Vec<Value>, AppError> {
    val.as_array().ok_or_else(|| {
        AppError::new(
            ErrorCode::ValidationFailed,
            ErrorStage::Validate,
            format!("字段 `{fp}` 必须是数组"),
        )
        .with_field(fp)
    })
}

pub(super) fn expect_non_empty_string(
    obj: &Map<String, Value>,
    key: &str,
    fp: &str,
) -> Result<String, AppError> {
    obj.get(key)
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .map(ToString::to_string)
        .ok_or_else(|| {
            AppError::new(
                ErrorCode::ValidationFailed,
                ErrorStage::Validate,
                format!("字段 `{fp}` 必须是非空字符串"),
            )
            .with_field(fp)
        })
}

pub(super) fn optional_string(
    obj: &Map<String, Value>,
    key: &str,
    fp: &str,
) -> Result<Option<String>, AppError> {
    match obj.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) if !s.trim().is_empty() => Ok(Some(s.clone())),
        _ => Err(AppError::new(
            ErrorCode::ValidationFailed,
            ErrorStage::Validate,
            format!("字段 `{fp}` 必须是非空字符串"),
        )
        .with_field(fp)),
    }
}
