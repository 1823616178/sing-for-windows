use super::*;

#[derive(Debug, Clone)]
pub struct RuntimeMaterializePlan {
    /// Map of rule_set tag -> controlled local read-only file path.
    pub rule_local_paths: BTreeMap<String, String>,
    /// Isolated cache.db path for this profile & revision.
    pub cache_db_path: String,
    /// Loopback Clash API port (`127.0.0.1:<port>`).
    pub clash_api_port: u16,
    /// Per-session 32-byte random secret (hex).
    pub clash_api_secret: String,
    /// Optional preferred node tag to set as selector default before boot.
    pub preferred_node: Option<String>,
    /// Optional override for TUN interface name.
    pub tun_interface_override: Option<String>,
    /// Test-only switch: strips TUN inbound so non-elevated tests can run sing-box Clash API.
    pub test_no_tun: bool,
}

#[derive(Debug, Clone)]
pub struct MaterializedConfig {
    pub json_text: String,
    pub stripped_fields: Vec<String>,
    pub rewritten_rule_count: usize,
    pub selector_tag: String,
    pub effective_default_node: String,
}

/// Transform a verified `AnalyzedConfig` into the controlled Windows runtime configuration.
/// Re-checks the whitelist before generating output (defense in depth for the elevated helper).
pub fn materialize_runtime_config(
    analyzed: &AnalyzedConfig,
    plan: &RuntimeMaterializePlan,
) -> Result<MaterializedConfig, AppError> {
    if !analyzed.can_activate() {
        let first = &analyzed.blocking_issues[0];
        return Err(AppError::new(
            ErrorCode::WhitelistBlocked,
            ErrorStage::Whitelist,
            first.message.clone(),
        )
        .with_field(first.field_path.clone()));
    }

    let mut root = analyzed.root.clone();
    let mut stripped_fields = Vec::new();

    // 1. Ensure log never writes to disk (SSD-friendly) and clamp verbose levels to warn.
    let log_entry = root
        .entry("log".to_string())
        .or_insert_with(|| Value::Object(Map::new()));
    if let Value::Object(log_obj) = log_entry {
        log_obj.remove("output");
        let verbose = matches!(
            log_obj.get("level").and_then(Value::as_str),
            None | Some("trace" | "debug" | "info")
        );
        if verbose {
            log_obj.insert("level".to_string(), Value::String("warn".to_string()));
        }
    }

    // 2. Strip Linux-only TUN fields (or omit TUN in non-elevated test mode).
    if let Some(Value::Array(inbounds)) = root.get_mut("inbounds") {
        if plan.test_no_tun {
            inbounds.clear();
            stripped_fields.push("inbounds[0](test_no_tun)".to_string());
        } else {
            for (i, item) in inbounds.iter_mut().enumerate() {
                if let Value::Object(obj) = item {
                    if obj.get("type").and_then(Value::as_str) == Some("tun") {
                        for &linux_key in LINUX_ONLY_TUN_FIELDS {
                            if obj.remove(linux_key).is_some() {
                                stripped_fields.push(format!("inbounds[{i}].{linux_key}"));
                            }
                        }
                        if let Some(ref iface) = plan.tun_interface_override {
                            obj.insert("interface_name".to_string(), Value::String(iface.clone()));
                        }
                    }
                }
            }
        }
    }

    // 3. Apply preferred node to selector default (only if valid member).
    let selector_tag = analyzed.selector_tag.clone().ok_or_else(|| {
        AppError::new(
            ErrorCode::WhitelistBlocked,
            ErrorStage::Whitelist,
            "缺少有效的节点选择组",
        )
        .with_field("outbounds")
    })?;
    let mut effective_default = analyzed.default_node.clone().unwrap_or_default();

    if let Some(Value::Array(outbounds)) = root.get_mut("outbounds") {
        for item in outbounds.iter_mut() {
            if let Value::Object(obj) = item {
                if obj.get("type").and_then(Value::as_str) == Some("selector")
                    && obj.get("tag").and_then(Value::as_str) == Some(selector_tag.as_str())
                {
                    if let Some(ref pref) = plan.preferred_node {
                        if analyzed.nodes.iter().any(|n| n.tag == *pref) {
                            obj.insert("default".to_string(), Value::String(pref.clone()));
                            effective_default = pref.clone();
                        }
                    }
                }
            }
        }
    }

    // 4. Rewrite remote rule_sets into controlled local binary snapshots.
    let mut rewritten_rule_count = 0usize;
    if let Some(Value::Object(route_obj)) = root.get_mut("route") {
        if let Some(Value::Array(rs_arr)) = route_obj.get_mut("rule_set") {
            for (i, item) in rs_arr.iter_mut().enumerate() {
                let obj = item.as_object_mut().ok_or_else(|| {
                    AppError::new(
                        ErrorCode::ValidationFailed,
                        ErrorStage::RuleStage,
                        "规则集项必须是对象",
                    )
                    .with_field(format!("route.rule_set[{i}]"))
                })?;
                let tag = obj
                    .get("tag")
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .to_string();
                let local_path = plan.rule_local_paths.get(&tag).ok_or_else(|| {
                    AppError::new(
                        ErrorCode::RuleSetPartialFailure,
                        ErrorStage::RuleStage,
                        format!("规则集 `{tag}` 尚未备齐本地快照，禁止生成运行副本"),
                    )
                    .with_field(format!("route.rule_set[{i}]"))
                })?;
                obj.insert("type".to_string(), Value::String("local".to_string()));
                obj.insert("path".to_string(), Value::String(local_path.clone()));
                obj.remove("url");
                obj.remove("http_client");
                obj.remove("download_detour");
                obj.remove("update_interval");
                rewritten_rule_count += 1;
            }
        }
    }

    // 5. Inject isolated cache_file and restricted loopback Clash API.
    let exp_entry = root
        .entry("experimental".to_string())
        .or_insert_with(|| Value::Object(Map::new()));
    let exp_obj = exp_entry.as_object_mut().ok_or_else(|| {
        AppError::new(
            ErrorCode::ValidationFailed,
            ErrorStage::Whitelist,
            "experimental 必须是 JSON 对象",
        )
        .with_field("experimental")
    })?;

    let mut cache_obj = Map::new();
    cache_obj.insert("enabled".to_string(), Value::Bool(true));
    cache_obj.insert(
        "path".to_string(),
        Value::String(plan.cache_db_path.clone()),
    );
    // Keep SSD writes minimal: never persist per-packet FakeIP or DNS RDRC entries to bbolt.
    cache_obj.insert("store_fakeip".to_string(), Value::Bool(false));
    cache_obj.insert("store_rdrc".to_string(), Value::Bool(false));
    exp_obj.insert("cache_file".to_string(), Value::Object(cache_obj));

    let mut clash_obj = Map::new();
    clash_obj.insert(
        "external_controller".to_string(),
        Value::String(format!("127.0.0.1:{}", plan.clash_api_port)),
    );
    clash_obj.insert(
        "secret".to_string(),
        Value::String(plan.clash_api_secret.clone()),
    );
    exp_obj.insert("clash_api".to_string(), Value::Object(clash_obj));

    let json_text = serde_json::to_string_pretty(&Value::Object(root)).map_err(|_| {
        AppError::new(
            ErrorCode::Internal,
            ErrorStage::Check,
            "无法序列化运行配置副本",
        )
    })?;

    Ok(MaterializedConfig {
        json_text,
        stripped_fields,
        rewritten_rule_count,
        selector_tag,
        effective_default_node: effective_default,
    })
}
