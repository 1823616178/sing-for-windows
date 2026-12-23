use super::*;
use ipnet::IpNet;
use std::net::IpAddr;

const DEFAULT_TUN_IPV6_ADDRESS: &str = "fd00::1/126";
const SYNTH_TUN_IPV4_CANDIDATES: &[&str] = &[
    "172.19.0.1/30",
    "172.19.254.1/30",
    "198.18.0.1/30",
    "198.18.254.1/30",
    "172.31.254.1/30",
    "10.254.254.1/30",
    "10.253.253.1/30",
];
pub const TUN_IPV6_SKIPPED_NO_HOST_ROUTE_TAG: &str = "ipv6-skipped-no-host-route";

fn pick_non_conflicting_tun_ipv4(host_excludes: &[String]) -> &'static str {
    let host_nets: Vec<IpNet> = host_excludes
        .iter()
        .filter_map(|cidr| parse_ip_net_or_addr(cidr))
        .collect();
    for candidate in SYNTH_TUN_IPV4_CANDIDATES {
        let Some(cand_net) = parse_ip_net_or_addr(candidate) else {
            continue;
        };
        if !host_nets.iter().any(|host| ip_nets_overlap(&cand_net, host)) {
            return candidate;
        }
    }
    SYNTH_TUN_IPV4_CANDIDATES[0]
}

fn is_ipv4_cidr(text: &str) -> bool {
    text.split('/')
        .next()
        .and_then(|ip| ip.trim().parse::<IpAddr>().ok())
        .is_some_and(|ip| ip.is_ipv4())
}

fn is_ipv6_cidr(text: &str) -> bool {
    text.split('/')
        .next()
        .and_then(|ip| ip.trim().parse::<IpAddr>().ok())
        .is_some_and(|ip| ip.is_ipv6())
}

fn tun_has_address_family(obj: &Map<String, Value>, predicate: fn(&str) -> bool) -> bool {
    ["address", "inet4_address", "inet6_address"]
        .iter()
        .filter_map(|key| obj.get(*key))
        .flat_map(|value| {
            let entries: Vec<&Value> = if let Some(array) = value.as_array() {
                array.iter().collect()
            } else {
                vec![value]
            };
            entries
        })
        .filter_map(Value::as_str)
        .any(predicate)
}

fn tun_has_ipv4(obj: &Map<String, Value>) -> bool {
    tun_has_address_family(obj, is_ipv4_cidr)
}

fn tun_has_ipv6(obj: &Map<String, Value>) -> bool {
    tun_has_address_family(obj, is_ipv6_cidr)
}

fn strip_ipv6_entries_from_field(obj: &mut Map<String, Value>, key: &str) -> bool {
    let mut removed = false;
    let mut remove_key = false;
    if let Some(value) = obj.get_mut(key) {
        match value {
            Value::Array(entries) => {
                let before = entries.len();
                entries.retain(|entry| !entry.as_str().is_some_and(is_ipv6_cidr));
                if entries.len() < before {
                    removed = true;
                }
                if entries.is_empty() {
                    remove_key = true;
                }
            }
            Value::String(text) if is_ipv6_cidr(text) => {
                removed = true;
                remove_key = true;
            }
            _ => {}
        }
    }
    if remove_key {
        obj.remove(key);
    }
    removed
}

fn strip_tun_ipv6(obj: &mut Map<String, Value>, stripped_fields: &mut Vec<String>, index: usize) {
    // Keep IPv6 intact if a custom profile defines an IPv6-only TUN without IPv4.
    if !tun_has_ipv4(obj) {
        return;
    }
    let mut changed = false;
    changed |= strip_ipv6_entries_from_field(obj, "address");
    changed |= obj.remove("inet6_address").is_some();
    changed |= obj.remove("inet6_route_address").is_some();
    changed |= obj.remove("inet6_route_exclude_address").is_some();
    changed |= strip_ipv6_entries_from_field(obj, "route_address");
    changed |= strip_ipv6_entries_from_field(obj, "route_exclude_address");
    changed |= strip_ipv6_entries_from_field(obj, "dns_address");
    if changed || obj.get("auto_route").and_then(Value::as_bool) == Some(true) {
        stripped_fields.push(format!(
            "inbounds[{index}].address({TUN_IPV6_SKIPPED_NO_HOST_ROUTE_TAG})"
        ));
    }
}

fn ensure_tun_ipv6(obj: &mut Map<String, Value>, stripped_fields: &mut Vec<String>, index: usize) {
    if obj.get("auto_route").and_then(Value::as_bool) != Some(true) || tun_has_ipv6(obj) {
        return;
    }
    if obj.contains_key("address") || !obj.contains_key("inet4_address") {
        let address = obj
            .entry("address".to_string())
            .or_insert_with(|| Value::Array(Vec::new()));
        match address {
            Value::Array(entries) => entries.push(Value::String(DEFAULT_TUN_IPV6_ADDRESS.into())),
            Value::String(existing) => {
                let existing = existing.clone();
                *address = Value::Array(vec![
                    Value::String(existing),
                    Value::String(DEFAULT_TUN_IPV6_ADDRESS.into()),
                ]);
            }
            _ => return,
        }
    } else {
        obj.insert(
            "inet6_address".to_string(),
            Value::String(DEFAULT_TUN_IPV6_ADDRESS.into()),
        );
    }
    stripped_fields.push(format!("inbounds[{index}].address(ipv6-default)"));
}

fn parse_ip_net_or_addr(text: &str) -> Option<IpNet> {
    let trimmed = text.trim();
    trimmed
        .parse::<IpNet>()
        .ok()
        .or_else(|| trimmed.parse::<IpAddr>().ok().map(IpNet::from))
        .map(|net| net.trunc())
}

fn ip_nets_overlap(a: &IpNet, b: &IpNet) -> bool {
    a.contains(b) || b.contains(a)
}

fn ensure_tun_route_exclude_address(
    obj: &mut Map<String, Value>,
    extra_excludes: &[String],
    ip_routing: &chengliu_contract::IpRouting,
) {
    if obj.get("auto_route").and_then(Value::as_bool) != Some(true) {
        return;
    }

    let tun_networks: Vec<IpNet> = ["address", "inet4_address", "inet6_address"]
        .iter()
        .filter_map(|key| obj.get(*key))
        .flat_map(|value| {
            if let Some(entries) = value.as_array() {
                entries.iter().collect::<Vec<_>>()
            } else {
                vec![value]
            }
        })
        .filter_map(Value::as_str)
        .filter_map(|cidr| cidr.parse::<IpNet>().ok())
        .map(|network| network.trunc())
        .collect();

    let has_v4 = tun_has_ipv4(obj);
    let has_v6 = tun_has_ipv6(obj);
    let proxy_ip_nets: Vec<IpNet> = ip_routing
        .rules
        .iter()
        .filter(|rule| rule.target == chengliu_contract::IpTarget::Proxy)
        .filter_map(|rule| parse_ip_net_or_addr(&rule.cidr))
        .collect();

    let mut host_networks: Vec<IpNet> = extra_excludes
        .iter()
        .filter_map(|cidr| cidr.trim().parse::<IpNet>().ok().map(|net| net.trunc()))
        .filter(|net| (net.addr().is_ipv4() && has_v4) || (net.addr().is_ipv6() && has_v6))
        .filter(|net| !proxy_ip_nets.iter().any(|proxy| ip_nets_overlap(net, proxy)))
        .filter(|net| !tun_networks.iter().any(|tun| ip_nets_overlap(net, tun)))
        .collect();
    host_networks.sort_by_key(|net| (net.addr().is_ipv6(), net.prefix_len()));

    if tun_networks.is_empty() && host_networks.is_empty() {
        return;
    }

    if let Some(Value::String(existing)) = obj.get("route_exclude_address") {
        let existing = existing.clone();
        obj.insert(
            "route_exclude_address".to_string(),
            Value::Array(vec![Value::String(existing)]),
        );
    }
    let excludes = obj
        .entry("route_exclude_address".to_string())
        .or_insert_with(|| Value::Array(Vec::new()));
    let Some(excludes) = excludes.as_array_mut() else {
        return;
    };

    let mut existing_nets: Vec<IpNet> = excludes
        .iter()
        .filter_map(Value::as_str)
        .filter_map(parse_ip_net_or_addr)
        .collect();

    for network in tun_networks {
        let text = network.to_string();
        if !excludes.iter().any(|entry| entry.as_str() == Some(text.as_str())) {
            excludes.push(Value::String(text));
            existing_nets.push(network);
        }
    }

    for network in host_networks {
        if existing_nets.iter().any(|existing| existing.contains(&network)) {
            continue;
        }
        let text = network.to_string();
        if !excludes.iter().any(|entry| entry.as_str() == Some(text.as_str())) {
            excludes.push(Value::String(text));
            existing_nets.push(network);
        }
    }
}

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
    /// Active access mode: TUN virtual adapter or loopback mixed local proxy.
    pub proxy_mode: ProxyMode,
    /// Routing mode for LocalProxy (`rule`, `global` or `direct`).
    pub routing_mode: LocalProxyRoutingMode,
    pub ip_routing: chengliu_contract::IpRouting,
    pub app_routing: chengliu_contract::AppRouting,
    /// Loopback TCP port for the mixed HTTP+SOCKS5 inbound in LocalProxy mode.
    pub local_proxy_port: u16,
    /// Whether the TUN inbound should include IPv6 addresses and `::/0` routing.
    /// Set to `false` on IPv4-only Windows hosts (no physical IPv6 default route)
    /// so apps do not issue direct IPv6 dials that fail with `WSAENETUNREACH`.
    pub enable_tun_ipv6: bool,
    /// Host on-link private/local subnets (e.g. `192.168.1.0/24`) to exclude
    /// from TUN `route_exclude_address` unless overridden by a user Proxy rule.
    pub tun_route_excludes: Vec<String>,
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

    // 1. Ensure log never writes to disk (SSD-friendly) while preserving the configured
    // level so the helper can surface complete kernel output. Output is always captured
    // from the child's stdout/stderr pipe instead of an arbitrary user-supplied path.
    let log_entry = root
        .entry("log".to_string())
        .or_insert_with(|| Value::Object(Map::new()));
    if let Value::Object(log_obj) = log_entry {
        log_obj.remove("output");
        if log_obj.get("disabled").and_then(Value::as_bool) == Some(true) {
            stripped_fields.push("log.disabled".to_string());
        }
        log_obj.insert("disabled".to_string(), Value::Bool(false));
        if log_obj.get("level").and_then(Value::as_str).is_none() {
            log_obj.insert("level".to_string(), Value::String("info".to_string()));
        }
    }

    // 2. Configure inbounds according to selected ProxyMode (TUN vs loopback Mixed local proxy).
    let primary_tag =
        analyzed
            .primary_inbound_tag
            .clone()
            .unwrap_or_else(|| match plan.proxy_mode {
                ProxyMode::Tun => "tun-in".to_string(),
                ProxyMode::LocalProxy => "mixed-in".to_string(),
            });

    match plan.proxy_mode {
        ProxyMode::LocalProxy => {
            if plan.local_proxy_port < MIN_LOCAL_PROXY_PORT {
                return Err(AppError::new(
                    ErrorCode::ValidationFailed,
                    ErrorStage::Validate,
                    format!("本地代理端口必须在 {MIN_LOCAL_PROXY_PORT}–65535 之间"),
                )
                .with_field("local_proxy_port"));
            }
            let mut mixed = Map::new();
            mixed.insert("type".to_string(), Value::String("mixed".to_string()));
            mixed.insert("tag".to_string(), Value::String(primary_tag));
            mixed.insert("listen".to_string(), Value::String("127.0.0.1".to_string()));
            mixed.insert(
                "listen_port".to_string(),
                Value::Number(serde_json::Number::from(plan.local_proxy_port)),
            );
            root.insert(
                "inbounds".to_string(),
                Value::Array(vec![Value::Object(mixed)]),
            );
        }
        ProxyMode::Tun => {
            let inbounds_val = root
                .entry("inbounds".to_string())
                .or_insert_with(|| Value::Array(Vec::new()));
            if let Value::Array(inbounds) = inbounds_val {
                if plan.test_no_tun {
                    inbounds.clear();
                    stripped_fields.push("inbounds[0](test_no_tun)".to_string());
                } else {
                    let has_tun = inbounds
                        .iter()
                        .any(|item| item.get("type").and_then(Value::as_str) == Some("tun"));
                    if has_tun {
                        for (i, item) in inbounds.iter_mut().enumerate() {
                            if let Value::Object(obj) = item {
                                if obj.get("type").and_then(Value::as_str) == Some("tun") {
                                    if plan.enable_tun_ipv6 {
                                        ensure_tun_ipv6(obj, &mut stripped_fields, i);
                                    } else {
                                        strip_tun_ipv6(obj, &mut stripped_fields, i);
                                    }
                                    ensure_tun_route_exclude_address(
                                        obj,
                                        &plan.tun_route_excludes,
                                        &plan.ip_routing,
                                    );
                                    if !obj.contains_key("stack") {
                                        obj.insert(
                                            "stack".to_string(),
                                            Value::String("gvisor".to_string()),
                                        );
                                    }
                                    if cfg!(windows) {
                                        for &linux_key in LINUX_ONLY_TUN_FIELDS {
                                            if obj.remove(linux_key).is_some() {
                                                stripped_fields
                                                    .push(format!("inbounds[{i}].{linux_key}"));
                                            }
                                        }
                                    } else {
                                        // On Linux (including WSL2 without nftables/iptables), strip
                                        // Android-only fields and auto_redirect hooks that require nftables.
                                        for &unsupported_key in &[
                                            "auto_redirect",
                                            "auto_redirect_input_mark",
                                            "auto_redirect_output_mark",
                                            "auto_redirect_reset_mark",
                                            "auto_redirect_nfqueue",
                                            "auto_redirect_iproute2_fallback_rule_index",
                                            "include_android_user",
                                            "include_package",
                                            "exclude_package",
                                            "platform",
                                        ] {
                                            if obj.remove(unsupported_key).is_some() {
                                                stripped_fields
                                                    .push(format!("inbounds[{i}].{unsupported_key}"));
                                            }
                                        }
                                    }
                                    if let Some(ref iface) = plan.tun_interface_override {
                                        obj.insert(
                                            "interface_name".to_string(),
                                            Value::String(iface.clone()),
                                        );
                                    }
                                }
                            }
                        }
                    } else {
                        // Synthesize a safe platform TUN inbound (<= 15 bytes IFNAMSIZ on Linux).
                        let default_iface = if cfg!(windows) {
                            "ChengliuTun"
                        } else {
                            "chengliu-tun"
                        };
                        let iface = plan
                            .tun_interface_override
                            .clone()
                            .unwrap_or_else(|| default_iface.to_string());
                        let mut tun = Map::new();
                        tun.insert("type".to_string(), Value::String("tun".to_string()));
                        tun.insert("tag".to_string(), Value::String(primary_tag));
                        tun.insert("interface_name".to_string(), Value::String(iface));
                        let mut tun_addresses = vec![Value::String(
                            pick_non_conflicting_tun_ipv4(&plan.tun_route_excludes).to_string(),
                        )];
                        if plan.enable_tun_ipv6 {
                            tun_addresses.push(Value::String(DEFAULT_TUN_IPV6_ADDRESS.to_string()));
                        } else {
                            stripped_fields.push(format!(
                                "inbounds[0].address({TUN_IPV6_SKIPPED_NO_HOST_ROUTE_TAG})"
                            ));
                        }
                        tun.insert("address".to_string(), Value::Array(tun_addresses));
                        tun.insert(
                            "mtu".to_string(),
                            Value::Number(serde_json::Number::from(4064u32)),
                        );
                        tun.insert("stack".to_string(), Value::String("gvisor".to_string()));
                        tun.insert("auto_route".to_string(), Value::Bool(true));
                        tun.insert("strict_route".to_string(), Value::Bool(true));
                        ensure_tun_route_exclude_address(
                            &mut tun,
                            &plan.tun_route_excludes,
                            &plan.ip_routing,
                        );
                        inbounds.clear();
                        inbounds.push(Value::Object(tun));
                    }
                }
            }
        }
    }

    // Karing keeps DNS interception enabled for both its TUN and mixed entry
    // points. When a profile already declares DNS servers but omits the rule,
    // make the controlled runtime copy safe by adding it before user rules.
    // The raw profile stays unchanged and the runtime config remains isolated.
    ensure_dns_hijack_rule(&mut root);
    if plan.proxy_mode == ProxyMode::Tun && !plan.enable_tun_ipv6 && !plan.test_no_tun {
        converge_dns_strategy_ipv4_only(&mut root);
    }
    ensure_default_domain_resolver(&mut root);

    // A synthesized TUN also captures the core's own outbound sockets. Keep
    // explicit interface choices (per-outbound bindings take precedence).
    if plan.proxy_mode == ProxyMode::Tun
        && root["inbounds"]
            .get(0)
            .and_then(|v| v["auto_route"].as_bool())
            == Some(true)
    {
        if let Some(route) = root
            .entry("route")
            .or_insert_with(|| serde_json::json!({}))
            .as_object_mut()
        {
            if route
                .get("default_interface")
                .and_then(Value::as_str)
                .is_none_or(str::is_empty)
            {
                route.insert("auto_detect_interface".into(), Value::Bool(true));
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

    let original_dns_final = root
        .get("dns")
        .and_then(Value::as_object)
        .and_then(|dns| dns.get("final"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string);

    // Local global mode must take precedence over the custom IP and app rules.
    super::ip_routing::apply(&mut root, &selector_tag, &plan.ip_routing)?;
    super::app_routing::apply(
        &mut root,
        &selector_tag,
        &plan.app_routing,
        plan.ip_routing.rules.len(),
    )?;

    // 4b. In LocalProxy mode, wire `clash_mode` rules so `rule`, `global` and `direct` modes can be
    //     selected at launch and switched live via Clash API PATCH /configs without restarting.
    if plan.proxy_mode == ProxyMode::LocalProxy {
        inject_local_proxy_clash_mode_rules(
            &mut root,
            &selector_tag,
            original_dns_final.as_deref(),
        );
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
    if plan.proxy_mode == ProxyMode::LocalProxy {
        clash_obj.insert(
            "default_mode".to_string(),
            Value::String(plan.routing_mode.as_clash_mode().to_string()),
        );
    }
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

pub(super) fn is_leading_infra_route_rule(rule: &Value) -> bool {
    let Some(obj) = rule.as_object() else {
        return false;
    };
    if matches!(
        obj.get("action").and_then(Value::as_str),
        Some("sniff" | "hijack-dns")
    ) {
        return true;
    }
    if obj.contains_key("clash_mode") || obj.get("invert").and_then(Value::as_bool) == Some(true) {
        return false;
    }
    if obj.get("protocol").and_then(Value::as_str) == Some("dns") {
        return true;
    }
    if obj.get("ip_is_private").and_then(Value::as_bool) == Some(true)
        && obj.get("outbound").and_then(Value::as_str).is_some()
        && obj.get("action").and_then(Value::as_str) != Some("reject")
    {
        return true;
    }
    false
}

pub(super) fn is_leading_infra_dns_rule(rule: &Value) -> bool {
    let Some(obj) = rule.as_object() else {
        return false;
    };
    if obj.contains_key("clash_mode") {
        return false;
    }
    // Keep the outbound:any resolver rule ahead of mode selectors. Karing uses
    // it to keep DNS lookups made by core outbounds on the dedicated resolver.
    obj.get("outbound")
        .and_then(Value::as_str)
        .is_some_and(|outbound| outbound.eq_ignore_ascii_case("any"))
}

fn converge_dns_strategy_ipv4_only(root: &mut Map<String, Value>) {
    let Some(dns_obj) = root.get_mut("dns").and_then(Value::as_object_mut) else {
        return;
    };
    let should_override = match dns_obj.get("strategy").and_then(Value::as_str) {
        None | Some("") | Some("prefer_ipv4") | Some("prefer_ipv6") => true,
        Some(_) => false,
    };
    if should_override {
        dns_obj.insert("strategy".to_string(), Value::String("ipv4_only".to_string()));
    }
}

fn ensure_default_domain_resolver(root: &mut Map<String, Value>) {
    let has_dns_servers = root
        .get("dns")
        .and_then(Value::as_object)
        .and_then(|dns| dns.get("servers"))
        .and_then(Value::as_array)
        .is_some_and(|servers| !servers.is_empty());
    if !has_dns_servers {
        return;
    }

    let has_existing = root
        .get("route")
        .and_then(Value::as_object)
        .and_then(|route| route.get("default_domain_resolver"))
        .is_some_and(|v| match v {
            Value::String(s) => !s.trim().is_empty(),
            Value::Object(m) => !m.is_empty(),
            _ => false,
        });
    if has_existing {
        return;
    }

    let Some(direct_dns) = find_direct_dns_server(root) else {
        return;
    };
    let route_entry = root
        .entry("route".to_string())
        .or_insert_with(|| Value::Object(Map::new()));
    if let Some(route_obj) = route_entry.as_object_mut() {
        route_obj.insert(
            "default_domain_resolver".to_string(),
            Value::String(direct_dns),
        );
    }
}

fn ensure_dns_hijack_rule(root: &mut Map<String, Value>) {
    let has_dns_servers = root
        .get("dns")
        .and_then(Value::as_object)
        .and_then(|dns| dns.get("servers"))
        .and_then(Value::as_array)
        .is_some_and(|servers| !servers.is_empty());
    if !has_dns_servers {
        return;
    }

    let route_entry = root
        .entry("route".to_string())
        .or_insert_with(|| Value::Object(Map::new()));
    let Some(route_obj) = route_entry.as_object_mut() else {
        return;
    };
    let rules_entry = route_obj
        .entry("rules".to_string())
        .or_insert_with(|| Value::Array(Vec::new()));
    let Some(rules) = rules_entry.as_array_mut() else {
        return;
    };

    let has_hijack = rules.iter().any(|rule| {
        rule.get("action")
            .and_then(Value::as_str)
            .is_some_and(|action| action.eq_ignore_ascii_case("hijack-dns"))
    });
    if has_hijack {
        return;
    }

    let insert_at = rules
        .iter()
        .take_while(|rule| {
            rule.get("action")
                .and_then(Value::as_str)
                .is_some_and(|action| action.eq_ignore_ascii_case("sniff"))
        })
        .count();
    rules.insert(
        insert_at,
        serde_json::json!({"protocol":"dns", "action":"hijack-dns"}),
    );
}

pub(super) fn ensure_direct_outbound(root: &mut Map<String, Value>) -> Option<String> {
    let outbounds = root.get_mut("outbounds")?.as_array_mut()?;
    if let Some(tag) = outbounds
        .iter()
        .find(|outbound| outbound["type"] == "direct" && outbound.get("detour").is_none())
        .and_then(|outbound| outbound["tag"].as_str())
    {
        return Some(tag.to_owned());
    }

    let mut tag = "chengliu-direct".to_string();
    while outbounds.iter().any(|outbound| outbound["tag"] == tag) {
        tag.push('_');
    }
    outbounds.push(serde_json::json!({"type":"direct", "tag":tag}));
    Some(tag)
}

fn has_catchall_clash_mode_rule(rules: &[Value], mode: &str, outbound: &str) -> bool {
    rules.iter().any(|rule| {
        let Some(obj) = rule.as_object() else {
            return false;
        };
        obj.len() == 2
            && obj.get("clash_mode")
                .and_then(Value::as_str)
                .is_some_and(|value| value.eq_ignore_ascii_case(mode))
            && obj.get("outbound").and_then(Value::as_str) == Some(outbound)
    })
}

fn has_catchall_dns_mode_rule(rules: &[Value], mode: &str, server: &str) -> bool {
    rules.iter().any(|rule| {
        let Some(obj) = rule.as_object() else {
            return false;
        };
        obj.len() == 2
            && obj.get("clash_mode")
                .and_then(Value::as_str)
                .is_some_and(|value| value.eq_ignore_ascii_case(mode))
            && obj.get("server").and_then(Value::as_str) == Some(server)
    })
}

pub(super) fn find_direct_dns_server(root: &Map<String, Value>) -> Option<String> {
    let direct_outbounds: HashSet<&str> = root
        .get("outbounds")
        .and_then(Value::as_array)
        .into_iter()
        .flat_map(|outbounds| outbounds.iter())
        .filter_map(|outbound| {
            let obj = outbound.as_object()?;
            (obj.get("type").and_then(Value::as_str) == Some("direct")
                && obj.get("detour").is_none())
                .then(|| obj.get("tag")?.as_str())
                .flatten()
        })
        .collect();
    let servers = root
        .get("dns")
        .and_then(Value::as_object)
        .and_then(|dns| dns.get("servers"))
        .and_then(Value::as_array)?;

    // Prefer an explicitly direct DNS server. This follows Karing's split-DNS
    // convention and avoids selecting a first local resolver when a profile
    // declares a dedicated direct remote resolver later in the list.
    servers
        .iter()
        .find_map(|server| {
            let obj = server.as_object()?;
            let tag = obj.get("tag")?.as_str()?;
            obj.get("detour")
                .and_then(Value::as_str)
                .filter(|detour| direct_outbounds.contains(detour))
                .map(|_| tag.to_owned())
        })
        .or_else(|| {
            servers.iter().find_map(|server| {
                let obj = server.as_object()?;
                let tag = obj.get("tag")?.as_str()?;
                let server_type = obj.get("type").and_then(Value::as_str);
                (!matches!(server_type, Some("fakeip" | "rcode")) && obj.get("detour").is_none())
                    .then(|| tag.to_owned())
            })
        })
}

fn inject_local_proxy_clash_mode_rules(
    root: &mut Map<String, Value>,
    selector_tag: &str,
    original_dns_final: Option<&str>,
) {
    // Omitting route.final selects the first outbound, even if it is direct.
    let first_outbound = root["outbounds"][0]["tag"]
        .as_str()
        .unwrap_or(selector_tag)
        .to_owned();
    let direct_tag = ensure_direct_outbound(root);
    let direct_dns_server = find_direct_dns_server(root);
    let route_entry = root
        .entry("route".to_string())
        .or_insert_with(|| Value::Object(Map::new()));
    if let Value::Object(route_obj) = route_entry {
        let effective_final = route_obj
            .get("final")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .unwrap_or(&first_outbound)
            .to_string();

        let rules_entry = route_obj
            .entry("rules".to_string())
            .or_insert_with(|| Value::Array(Vec::new()));
        if let Value::Array(rules) = rules_entry {
            // Mode catch-alls stay after sniff, DNS hijack and private-network
            // rules, so Direct and Global do not override those safety rules.
            let mut insert_at = rules
                .iter()
                .take_while(|r| is_leading_infra_route_rule(r))
                .count();
            let global = serde_json::json!({"clash_mode":"global","outbound":selector_tag});
            if !has_catchall_clash_mode_rule(rules, "global", selector_tag) {
                rules.insert(insert_at, global);
                insert_at += 1;
            }
            if let Some(direct_tag) = direct_tag.as_deref() {
                if !has_catchall_clash_mode_rule(rules, "direct", direct_tag) {
                    rules.insert(
                        insert_at,
                        serde_json::json!({"clash_mode":"direct","outbound":direct_tag}),
                    );
                }
            }
            let has_rule = rules.iter().any(|r| {
                r.get("clash_mode")
                    .and_then(Value::as_str)
                    .is_some_and(|m| m.eq_ignore_ascii_case("rule"))
            });
            if !has_rule {
                let mut rule_mode_fallback = Map::new();
                rule_mode_fallback
                    .insert("clash_mode".to_string(), Value::String("rule".to_string()));
                rule_mode_fallback.insert("outbound".to_string(), Value::String(effective_final));
                rules.push(Value::Object(rule_mode_fallback));
            }
        }
    }

    // Global mode uses original dns.final. Direct mode selects the first DNS server that
    // does not detour through another outbound, preserving split-DNS profiles.
    if let Some(Value::Object(dns_obj)) = root.get_mut("dns") {
        let final_dns = original_dns_final
            .map(ToString::to_string)
            .or_else(|| {
                dns_obj
                    .get("final")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string)
            });
        if final_dns.is_some() || direct_dns_server.is_some() {
            let rules_entry = dns_obj
                .entry("rules".to_string())
                .or_insert_with(|| Value::Array(Vec::new()));
            if let Value::Array(rules) = rules_entry {
                let mut insert_at = rules
                    .iter()
                    .take_while(|rule| is_leading_infra_dns_rule(rule))
                    .count();
                if let Some(final_dns) = final_dns {
                    if !has_catchall_dns_mode_rule(rules, "global", &final_dns) {
                        rules.insert(
                            insert_at,
                            serde_json::json!({"clash_mode":"global","server":final_dns}),
                        );
                    }
                    insert_at += 1;
                }
                if let Some(direct_dns_server) = direct_dns_server {
                    if !has_catchall_dns_mode_rule(rules, "direct", &direct_dns_server) {
                        rules.insert(
                            insert_at,
                            serde_json::json!({"clash_mode":"direct","server":direct_dns_server}),
                        );
                    }
                }
            }
        }
    }
}
