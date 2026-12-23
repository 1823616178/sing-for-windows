use crate::json_strict::parse_strict_json_object;
use crate::sanitize::redact_url_for_display;
use crate::url_guard::validate_url_syntax_with_trusted_origin;
use chengliu_contract::{
    AppError, ErrorCode, ErrorStage, LocalProxyRoutingMode, NodeSummary, ProfileSourceKind,
    ProfileSummary, ProxyMode, RuleSourceSummary, RuleStageStatus, ValidationIssue,
    MIN_LOCAL_PROXY_PORT,
};
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap, HashSet};

/// Preview and runtime generation must agree on which TUN fields are removed.
#[cfg(windows)]
const UNSUPPORTED_TUN_FIELDS: &[&str] = &[
    "iproute2_table_index",
    "iproute2_rule_index",
    "auto_redirect",
    "auto_redirect_input_mark",
    "auto_redirect_output_mark",
    "auto_redirect_reset_mark",
    "auto_redirect_nfqueue",
    "auto_redirect_iproute2_fallback_rule_index",
    "exclude_uid",
    "include_uid",
    "exclude_uid_range",
    "include_uid_range",
    "include_android_user",
    "include_package",
    "exclude_package",
    "platform",
];

// Keep Linux routing table and UID settings, skip Android fields and nftables hooks.
#[cfg(not(windows))]
const UNSUPPORTED_TUN_FIELDS: &[&str] = &[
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
];

const ALLOWED_TOP_LEVEL_KEYS: &[&str] = &[
    "log",
    "dns",
    "http_clients",
    "inbounds",
    "outbounds",
    "route",
    "experimental",
];

const ALLOWED_OUTBOUND_TYPES: &[&str] = &[
    "selector",
    "tuic",
    "vless",
    "hysteria2",
    "direct",
    "block",
    "dns",
];

const ALLOWED_DNS_SERVER_TYPES: &[&str] = &[
    "https", "h3", "udp", "tcp", "tls", "quic", "local", "hosts", "fakeip", "dhcp", "rcode",
];

/// Keys anywhere in an untrusted config that represent arbitrary filesystem paths or external UI.
const FORBIDDEN_PATH_KEYS: &[&str] = &[
    "certificate_path",
    "key_path",
    "private_key_path",
    "external_ui",
    "external_ui_download_url",
    "external_ui_download_detour",
];

#[derive(Debug, Clone)]
pub struct RemoteRulePlan {
    pub tag: String,
    pub format: String,
    pub raw_url: String,
    pub is_http: bool,
    pub host: String,
    pub http_client: Option<String>,
    pub can_stage_equivalently: bool,
}

#[derive(Debug, Clone)]
pub struct AnalyzedConfig {
    pub raw_sha256: String,
    pub root: Map<String, Value>,
    pub primary_inbound_tag: Option<String>,
    pub tun_interface_name: Option<String>,
    pub auto_route: bool,
    pub strict_route: bool,
    pub selector_tag: Option<String>,
    pub interrupt_exist_connections: bool,
    pub default_node: Option<String>,
    pub nodes: Vec<NodeSummary>,
    pub route_rule_count: u32,
    pub dns_server_count: u32,
    pub http_client_count: u32,
    pub remote_rules: Vec<RemoteRulePlan>,
    pub rule_sources: Vec<RuleSourceSummary>,
    pub stripped_fields: Vec<String>,
    pub warnings: Vec<String>,
    pub blocking_issues: Vec<ValidationIssue>,
}

impl AnalyzedConfig {
    pub fn can_activate(&self) -> bool {
        self.blocking_issues.is_empty()
    }

    pub fn has_http_rules(&self) -> bool {
        self.rule_sources.iter().any(|r| r.is_remote && r.is_http)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn to_profile_summary(
        &self,
        id: String,
        name: String,
        source_kind: ProfileSourceKind,
        source_host: Option<String>,
        source_is_http: bool,
        revision: u64,
        last_good_revision: Option<u64>,
        is_active: bool,
        rules_ready: bool,
        check_passed: bool,
        preferred_node: Option<String>,
        active_node: Option<&str>,
        updated_at_ms: i64,
    ) -> ProfileSummary {
        let selected_tag = preferred_node
            .as_deref()
            .filter(|p| self.nodes.iter().any(|n| n.tag == *p))
            .or(self.default_node.as_deref())
            .map(ToString::to_string);

        let nodes = self
            .nodes
            .iter()
            .map(|n| {
                let mut c = n.clone();
                c.is_selected = selected_tag.as_deref() == Some(n.tag.as_str());
                c.is_active = active_node == Some(n.tag.as_str());
                c
            })
            .collect::<Vec<_>>();

        ProfileSummary {
            id,
            name,
            source_kind,
            source_host,
            source_is_http,
            revision,
            last_good_revision,
            has_rollback: last_good_revision.is_some() && last_good_revision != Some(revision),
            is_active,
            raw_sha256: self.raw_sha256.clone(),
            rules_ready,
            check_passed,
            can_activate: self.can_activate(),
            has_http_rules: self.has_http_rules(),
            node_count: nodes.len() as u32,
            rule_set_count: self.rule_sources.len() as u32,
            route_rule_count: self.route_rule_count,
            dns_server_count: self.dns_server_count,
            http_client_count: self.http_client_count,
            tun_interface_name: self.tun_interface_name.clone(),
            auto_route: self.auto_route,
            strict_route: self.strict_route,
            selector_tag: self.selector_tag.clone(),
            interrupt_exist_connections: self.interrupt_exist_connections,
            default_node: self.default_node.clone(),
            preferred_node: selected_tag,
            requires_node_selection: false,
            nodes,
            rule_sources: self.rule_sources.clone(),
            stripped_fields: self.stripped_fields.clone(),
            warnings: self.warnings.clone(),
            blocking_issues: self.blocking_issues.clone(),
            updated_at_ms,
        }
    }
}

/// Parse, validate references & cycles, and run the P0 execution whitelist on raw JSON bytes.
/// Fatal JSON syntax/structural errors return `Err(AppError)`.
/// Whitelist / unsupported-feature issues are returned inside `AnalyzedConfig.blocking_issues`
/// so the user can still inspect and save-only (per 01-product.md & 03-core-config.md).
pub fn analyze_config_bytes(
    bytes: &[u8],
    allow_loopback_urls_for_tests: bool,
) -> Result<AnalyzedConfig, AppError> {
    analyze_config_bytes_with_trusted_origin(bytes, allow_loopback_urls_for_tests, None)
}

pub fn analyze_config_bytes_with_trusted_origin(
    bytes: &[u8],
    allow_loopback_urls_for_tests: bool,
    trusted_rule_origin: Option<&str>,
) -> Result<AnalyzedConfig, AppError> {
    let raw_sha256 = hex::encode(Sha256::digest(bytes));
    let root = parse_strict_json_object(bytes)?;

    let mut blocking_issues: Vec<ValidationIssue> = Vec::new();
    let mut warnings: Vec<String> = Vec::new();
    let mut stripped_fields: Vec<String> = Vec::new();

    // 1. Check top-level keys against P0 whitelist.
    for key in root.keys() {
        if !ALLOWED_TOP_LEVEL_KEYS.contains(&key.as_str()) {
            blocking_issues.push(ValidationIssue {
                field_path: key.clone(),
                blocking: true,
                message: format!("首版白名单不支持顶层配置项 `{key}`，仅可保存查看"),
            });
        }
    }

    // 2. Check log section.
    if let Some(log_val) = root.get("log") {
        let log_obj = expect_object(log_val, "log")?;
        if log_obj.contains_key("output") {
            blocking_issues.push(ValidationIssue {
                field_path: "log.output".to_string(),
                blocking: true,
                message: "禁止配置文件指定任意日志写入路径 (log.output)".to_string(),
            });
        }
    }

    // 3. Check experimental section.
    if let Some(exp_val) = root.get("experimental") {
        let exp_obj = expect_object(exp_val, "experimental")?;
        if exp_obj.contains_key("clash_api") {
            blocking_issues.push(ValidationIssue {
                field_path: "experimental.clash_api".to_string(),
                blocking: true,
                message: "禁止在导入配置中启用外部控制接口 (experimental.clash_api)".to_string(),
            });
        }
        if exp_obj.contains_key("v2ray_api") {
            blocking_issues.push(ValidationIssue {
                field_path: "experimental.v2ray_api".to_string(),
                blocking: true,
                message: "禁止在导入配置中启用 v2ray_api (experimental.v2ray_api)".to_string(),
            });
        }
        if let Some(cf) = exp_obj.get("cache_file") {
            let cf_obj = expect_object(cf, "experimental.cache_file")?;
            if cf_obj.contains_key("path") {
                blocking_issues.push(ValidationIssue {
                    field_path: "experimental.cache_file.path".to_string(),
                    blocking: true,
                    message: "缓存文件路径由客户端受控隔离，禁止自定义 path".to_string(),
                });
            }
        }
    }

    // 4. Scan entire tree for forbidden file-path / external-UI keys.
    scan_forbidden_keys(&Value::Object(root.clone()), "", &mut blocking_issues);

    // 5. Analyze inbounds.
    let mut inbound_tags: HashSet<String> = HashSet::new();
    let mut tun_count = 0usize;
    let mut mixed_count = 0usize;
    let mut primary_inbound_tag = None;
    let mut tun_interface_name = None;
    let mut auto_route = false;
    let mut strict_route = false;

    if let Some(inbounds_val) = root.get("inbounds") {
        let arr = expect_array(inbounds_val, "inbounds")?;
        for (i, item) in arr.iter().enumerate() {
            let fp = format!("inbounds[{i}]");
            let obj = expect_object(item, &fp)?;
            let typ = expect_non_empty_string(obj, "type", &format!("{fp}.type"))?;
            let current_tag = optional_string(obj, "tag", &format!("{fp}.tag"))?;
            if let Some(ref tag) = current_tag {
                if !inbound_tags.insert(tag.clone()) {
                    return Err(AppError::new(
                        ErrorCode::ValidationFailed,
                        ErrorStage::Validate,
                        "入站 tag 重复",
                    )
                    .with_field(format!("{fp}.tag")));
                }
            }
            if typ == "tun" {
                validate_tun_parameters(obj, &fp)?;
                if mixed_count > 0 {
                    blocking_issues.push(ValidationIssue {
                        field_path: format!("{fp}.type"),
                        blocking: true,
                        message: "同一配置不允许同时声明多个监听入站".to_string(),
                    });
                    continue;
                }
                tun_count += 1;
                if primary_inbound_tag.is_none() {
                    primary_inbound_tag = current_tag;
                }
                tun_interface_name =
                    optional_string(obj, "interface_name", &format!("{fp}.interface_name"))?;
                auto_route = obj
                    .get("auto_route")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                strict_route = obj
                    .get("strict_route")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                for &key in UNSUPPORTED_TUN_FIELDS {
                    if obj.contains_key(key) {
                        stripped_fields.push(format!("{fp}.{key}"));
                    }
                }
                if !strict_route {
                    warnings.push(
                        "未开启严格防泄漏模式（strict_route）：部分系统域名解析可能不经过代理".to_string(),
                    );
                }
            } else if typ == "mixed" && tun_count == 0 && mixed_count == 0 {
                let listen = optional_string(obj, "listen", &format!("{fp}.listen"))?;
                let is_loopback = matches!(listen.as_deref(), None | Some("127.0.0.1"));
                let sets_sys_proxy = obj
                    .get("set_system_proxy")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                if !is_loopback {
                    blocking_issues.push(ValidationIssue {
                        field_path: format!("{fp}.listen"),
                        blocking: true,
                        message: "本地 mixed 入站仅允许监听 127.0.0.1，禁止对外网或局域网开放"
                            .to_string(),
                    });
                } else if sets_sys_proxy {
                    blocking_issues.push(ValidationIssue {
                        field_path: format!("{fp}.set_system_proxy"),
                        blocking: true,
                        message: "系统代理由客户端受控管理，禁止配置直接启用 set_system_proxy"
                            .to_string(),
                    });
                } else {
                    mixed_count += 1;
                    primary_inbound_tag = current_tag;
                    auto_route = true;
                }
            } else {
                blocking_issues.push(ValidationIssue {
                    field_path: format!("{fp}.type"),
                    blocking: true,
                    message: format!("安全白名单不允许额外的 `{typ}` 监听入站"),
                });
            }
        }
    }
    if tun_count == 0 && mixed_count == 0 {
        blocking_issues.push(ValidationIssue {
            field_path: "inbounds".to_string(),
            blocking: true,
            message: "配置缺少受支持的 TUN 或本地回环 mixed 入站".to_string(),
        });
    } else if tun_count > 1 {
        blocking_issues.push(ValidationIssue {
            field_path: "inbounds".to_string(),
            blocking: true,
            message: "同一配置仅支持 1 个 TUN 入站".to_string(),
        });
    }

    // 6. Analyze outbounds.
    let outbounds_val = root.get("outbounds").ok_or_else(|| {
        AppError::new(
            ErrorCode::ValidationFailed,
            ErrorStage::Validate,
            "配置缺少 outbounds 定义",
        )
        .with_field("outbounds")
    })?;
    let outbounds_arr = expect_array(outbounds_val, "outbounds")?;

    let mut outbound_meta: HashMap<String, (usize, String, &Map<String, Value>)> = HashMap::new();
    let mut selector_indices: Vec<usize> = Vec::new();
    let mut outbound_edges: HashMap<String, Vec<(String, String)>> = HashMap::new();

    for (i, item) in outbounds_arr.iter().enumerate() {
        let fp = format!("outbounds[{i}]");
        let obj = expect_object(item, &fp)?;
        let typ = expect_non_empty_string(obj, "type", &format!("{fp}.type"))?;
        let tag = expect_non_empty_string(obj, "tag", &format!("{fp}.tag"))?;

        if outbound_meta.contains_key(&tag) {
            return Err(AppError::new(
                ErrorCode::ValidationFailed,
                ErrorStage::Validate,
                format!("出站 tag `{tag}` 重复"),
            )
            .with_field(format!("{fp}.tag")));
        }

        if !ALLOWED_OUTBOUND_TYPES.contains(&typ.as_str()) {
            blocking_issues.push(ValidationIssue {
                field_path: format!("{fp}.type"),
                blocking: true,
                message: format!("首版白名单暂不支持 `{typ}` 类型出站（{tag}）"),
            });
        }

        if typ == "selector" {
            selector_indices.push(i);
        }
        outbound_meta.insert(tag, (i, typ, obj));
    }

    // Validate outbound references (selector members, default, detour).
    for (tag, (idx, typ, obj)) in &outbound_meta {
        let fp = format!("outbounds[{idx}]");
        let edges = outbound_edges.entry(tag.clone()).or_default();

        if let Some(detour) = optional_string(obj, "detour", &format!("{fp}.detour"))? {
            if !outbound_meta.contains_key(&detour) {
                return Err(AppError::new(
                    ErrorCode::ValidationFailed,
                    ErrorStage::Validate,
                    format!("出站 detour 引用了不存在的目标 `{detour}`"),
                )
                .with_field(format!("{fp}.detour")));
            }
            edges.push((detour, format!("{fp}.detour")));
        }

        if typ == "selector" {
            let members_val = obj.get("outbounds").ok_or_else(|| {
                AppError::new(
                    ErrorCode::ValidationFailed,
                    ErrorStage::Validate,
                    "selector 缺少 outbounds 成员列表",
                )
                .with_field(format!("{fp}.outbounds"))
            })?;
            let members_arr = expect_array(members_val, &format!("{fp}.outbounds"))?;
            if members_arr.is_empty() {
                return Err(AppError::new(
                    ErrorCode::ValidationFailed,
                    ErrorStage::Validate,
                    "selector 成员列表不能为空",
                )
                .with_field(format!("{fp}.outbounds")));
            }
            let mut member_set = HashSet::new();
            for (mi, mv) in members_arr.iter().enumerate() {
                let mfp = format!("{fp}.outbounds[{mi}]");
                let mtag = mv.as_str().filter(|s| !s.is_empty()).ok_or_else(|| {
                    AppError::new(
                        ErrorCode::ValidationFailed,
                        ErrorStage::Validate,
                        "selector 成员必须是非空字符串",
                    )
                    .with_field(&mfp)
                })?;
                if !outbound_meta.contains_key(mtag) {
                    return Err(AppError::new(
                        ErrorCode::ValidationFailed,
                        ErrorStage::Validate,
                        format!("selector 引用了不存在的成员 `{mtag}`"),
                    )
                    .with_field(&mfp));
                }
                member_set.insert(mtag.to_string());
                edges.push((mtag.to_string(), mfp));
            }
            if let Some(def) = optional_string(obj, "default", &format!("{fp}.default"))? {
                if !member_set.contains(&def) {
                    return Err(AppError::new(
                        ErrorCode::ValidationFailed,
                        ErrorStage::Validate,
                        format!("selector 默认成员 `{def}` 不在 outbounds 列表中"),
                    )
                    .with_field(format!("{fp}.default")));
                }
            }
        }
    }

    // Detect outbound cycles (selector or detour loops).
    if let Some((cycle_field, cycle_desc)) = detect_graph_cycle(&outbound_edges) {
        return Err(AppError::new(
            ErrorCode::ValidationFailed,
            ErrorStage::Validate,
            format!("检测到出站循环引用：{cycle_desc}"),
        )
        .with_field(cycle_field));
    }

    let mut selector_tag = None;
    let mut interrupt_exist_connections = false;
    let mut default_node = None;
    let mut nodes: Vec<NodeSummary> = Vec::new();

    if selector_indices.is_empty() {
        blocking_issues.push(ValidationIssue {
            field_path: "outbounds".to_string(),
            blocking: true,
            message: "配置缺少可控的 selector 节点选择组".to_string(),
        });
    } else if selector_indices.len() > 1 {
        blocking_issues.push(ValidationIssue {
            field_path: "outbounds".to_string(),
            blocking: true,
            message: "首版仅支持 1 个 selector 选择组".to_string(),
        });
    }

    if let Some(&sidx) = selector_indices.first() {
        let sobj = outbounds_arr[sidx].as_object().unwrap();
        let stag = sobj["tag"].as_str().unwrap().to_string();
        let members = sobj["outbounds"].as_array().unwrap();
        let def = sobj
            .get("default")
            .and_then(Value::as_str)
            .map(ToString::to_string)
            .or_else(|| {
                members
                    .first()
                    .and_then(Value::as_str)
                    .map(ToString::to_string)
            });
        interrupt_exist_connections = sobj
            .get("interrupt_exist_connections")
            .and_then(Value::as_bool)
            .unwrap_or(false);

        for mv in members {
            let mtag = mv.as_str().unwrap();
            let (_, ref mtype, mobj) = outbound_meta[mtag];
            let (proto, transport_summary) = describe_outbound_protocol(mtype, mobj);
            nodes.push(NodeSummary {
                portal: None,
                tag: mtag.to_string(),
                protocol: proto,
                transport_summary,
                is_default: def.as_deref() == Some(mtag),
                is_selected: def.as_deref() == Some(mtag),
                is_active: false,
            });
        }
        selector_tag = Some(stag);
        default_node = def;
    }

    // 7. Analyze DNS servers & bootstrap cycles first so `http_clients[i].domain_resolver` can
    //    verify whether the resolver is direct (no detour).
    let mut dns_server_tags: HashSet<String> = HashSet::new();
    let mut dns_server_plain_direct: HashMap<String, bool> = HashMap::new();
    let mut dns_edges: HashMap<String, Vec<(String, String)>> = HashMap::new();
    let mut dns_server_count = 0u32;

    if let Some(dns_val) = root.get("dns") {
        let dns_obj = expect_object(dns_val, "dns")?;
        if let Some(servers_val) = dns_obj.get("servers") {
            let servers_arr = expect_array(servers_val, "dns.servers")?;
            dns_server_count = servers_arr.len() as u32;
            for (i, item) in servers_arr.iter().enumerate() {
                let fp = format!("dns.servers[{i}]");
                let obj = expect_object(item, &fp)?;
                let tag = expect_non_empty_string(obj, "tag", &format!("{fp}.tag"))?;
                if !dns_server_tags.insert(tag.clone()) {
                    return Err(AppError::new(
                        ErrorCode::ValidationFailed,
                        ErrorStage::Validate,
                        format!("DNS 服务器 tag `{tag}` 重复"),
                    )
                    .with_field(format!("{fp}.tag")));
                }
                if let Some(typ) = optional_string(obj, "type", &format!("{fp}.type"))? {
                    if !ALLOWED_DNS_SERVER_TYPES.contains(&typ.as_str()) {
                        blocking_issues.push(ValidationIssue {
                            field_path: format!("{fp}.type"),
                            blocking: true,
                            message: format!("不支持的 DNS 服务器类型 `{typ}`"),
                        });
                    }
                }
            }
            for (i, item) in servers_arr.iter().enumerate() {
                let fp = format!("dns.servers[{i}]");
                let obj = item.as_object().unwrap();
                let tag = obj["tag"].as_str().unwrap().to_string();
                let edges = dns_edges.entry(tag.clone()).or_default();
                let detour = optional_string(obj, "detour", &format!("{fp}.detour"))?;
                if let Some(ref detour) = detour {
                    if !outbound_meta.contains_key(detour) {
                        return Err(AppError::new(
                            ErrorCode::ValidationFailed,
                            ErrorStage::Validate,
                            format!("DNS 服务器引用了不存在的 detour `{detour}`"),
                        )
                        .with_field(format!("{fp}.detour")));
                    }
                }
                let is_direct_dns = detour.is_none();
                dns_server_plain_direct.insert(tag, is_direct_dns);
                if let Some(dr) =
                    optional_string(obj, "domain_resolver", &format!("{fp}.domain_resolver"))?
                {
                    if !dns_server_tags.contains(&dr) {
                        return Err(AppError::new(
                            ErrorCode::ValidationFailed,
                            ErrorStage::Validate,
                            format!("DNS 引导解析器 `{dr}` 不存在"),
                        )
                        .with_field(format!("{fp}.domain_resolver")));
                    }
                    edges.push((dr, format!("{fp}.domain_resolver")));
                }
            }
            if let Some((cycle_field, cycle_desc)) = detect_graph_cycle(&dns_edges) {
                return Err(AppError::new(
                    ErrorCode::ValidationFailed,
                    ErrorStage::Validate,
                    format!("检测到 DNS 引导循环引用：{cycle_desc}"),
                )
                .with_field(cycle_field));
            }
        }
    }

    // 8. Analyze http_clients.
    let mut http_client_plain_direct: HashMap<String, bool> = HashMap::new();
    let mut http_client_count = 0u32;
    if let Some(hc_val) = root.get("http_clients") {
        let arr = expect_array(hc_val, "http_clients")?;
        http_client_count = arr.len() as u32;
        for (i, item) in arr.iter().enumerate() {
            let fp = format!("http_clients[{i}]");
            let obj = expect_object(item, &fp)?;
            let tag = expect_non_empty_string(obj, "tag", &format!("{fp}.tag"))?;
            if http_client_plain_direct.contains_key(&tag) {
                return Err(AppError::new(
                    ErrorCode::ValidationFailed,
                    ErrorStage::Validate,
                    format!("http_clients tag `{tag}` 重复"),
                )
                .with_field(format!("{fp}.tag")));
            }
            if let Some(detour) = optional_string(obj, "detour", &format!("{fp}.detour"))? {
                if !outbound_meta.contains_key(&detour) {
                    return Err(AppError::new(
                        ErrorCode::ValidationFailed,
                        ErrorStage::Validate,
                        format!("http_clients 引用了不存在的 detour `{detour}`"),
                    )
                    .with_field(format!("{fp}.detour")));
                }
            }
            let domain_resolver =
                optional_string(obj, "domain_resolver", &format!("{fp}.domain_resolver"))?;
            if let Some(ref dr) = domain_resolver {
                if !dns_server_tags.contains(dr) {
                    return Err(AppError::new(
                        ErrorCode::ValidationFailed,
                        ErrorStage::Validate,
                        format!("http_clients 引用了不存在的 domain_resolver `{dr}`"),
                    )
                    .with_field(format!("{fp}.domain_resolver")));
                }
            }
            // Equivalent to unprivileged plain direct downloader iff no detour, any
            // domain_resolver is also direct (no detour), and no custom transport/TLS/dialer.
            let resolver_is_direct = domain_resolver
                .as_deref()
                .is_none_or(|dr| dns_server_plain_direct.get(dr).copied().unwrap_or(false));
            let is_plain_direct = resolver_is_direct
                && obj.keys().all(|k| {
                    matches!(
                        k.as_str(),
                        "tag" | "idle_timeout" | "disable_keep_alive" | "domain_resolver"
                    )
                });
            http_client_plain_direct.insert(tag, is_plain_direct);
        }
    }

    // 8. Analyze route & rule_sets (parse rule_set tags first because dns.rules can reference them).
    let mut rule_set_tags: HashSet<String> = HashSet::new();
    let mut remote_rules: Vec<RemoteRulePlan> = Vec::new();
    let mut rule_sources: Vec<RuleSourceSummary> = Vec::new();
    let mut route_rule_count = 0u32;
    let mut route_default_http_client: Option<String> = None;

    if let Some(route_val) = root.get("route") {
        let route_obj = expect_object(route_val, "route")?;
        if let Some(dhc) = optional_string(
            route_obj,
            "default_http_client",
            "route.default_http_client",
        )? {
            if !http_client_plain_direct.contains_key(&dhc) {
                return Err(AppError::new(
                    ErrorCode::ValidationFailed,
                    ErrorStage::Validate,
                    format!("route.default_http_client 引用了不存在的客户端 `{dhc}`"),
                )
                .with_field("route.default_http_client"));
            }
            route_default_http_client = Some(dhc);
        }

        if let Some(rs_val) = route_obj.get("rule_set") {
            let rs_arr = expect_array(rs_val, "route.rule_set")?;
            for (i, item) in rs_arr.iter().enumerate() {
                let fp = format!("route.rule_set[{i}]");
                let obj = expect_object(item, &fp)?;
                let tag = expect_non_empty_string(obj, "tag", &format!("{fp}.tag"))?;
                if !rule_set_tags.insert(tag.clone()) {
                    return Err(AppError::new(
                        ErrorCode::ValidationFailed,
                        ErrorStage::Validate,
                        format!("规则集 tag `{tag}` 重复"),
                    )
                    .with_field(format!("{fp}.tag")));
                }
                let rtype = expect_non_empty_string(obj, "type", &format!("{fp}.type"))?;
                let format = optional_string(obj, "format", &format!("{fp}.format"))?
                    .unwrap_or_else(|| "binary".to_string());

                match rtype.as_str() {
                    "remote" => {
                        let raw_url = expect_non_empty_string(obj, "url", &format!("{fp}.url"))?;
                        let validated = validate_url_syntax_with_trusted_origin(
                            &raw_url,
                            ErrorStage::Validate,
                            Some(&format!("{fp}.url")),
                            allow_loopback_urls_for_tests,
                            trusted_rule_origin,
                        )?;
                        let explicit_hc =
                            optional_string(obj, "http_client", &format!("{fp}.http_client"))?;
                        if let Some(ref hc) = explicit_hc {
                            if !http_client_plain_direct.contains_key(hc) {
                                return Err(AppError::new(
                                    ErrorCode::ValidationFailed,
                                    ErrorStage::Validate,
                                    format!("规则集引用了不存在的 http_client `{hc}`"),
                                )
                                .with_field(format!("{fp}.http_client")));
                            }
                        }
                        let download_detour = optional_string(
                            obj,
                            "download_detour",
                            &format!("{fp}.download_detour"),
                        )?;
                        if let Some(ref dd) = download_detour {
                            if !outbound_meta.contains_key(dd) {
                                return Err(AppError::new(
                                    ErrorCode::ValidationFailed,
                                    ErrorStage::Validate,
                                    format!("规则集引用了不存在的 download_detour `{dd}`"),
                                )
                                .with_field(format!("{fp}.download_detour")));
                            }
                        }

                        let effective_hc = explicit_hc
                            .clone()
                            .or_else(|| route_default_http_client.clone());

                        let can_stage_equivalently = download_detour.is_none()
                            && match &effective_hc {
                                None => true,
                                Some(hc_tag) => http_client_plain_direct
                                    .get(hc_tag)
                                    .copied()
                                    .unwrap_or(false),
                            };

                        if !can_stage_equivalently {
                            blocking_issues.push(ValidationIssue {
                                field_path: format!("{fp}.http_client"),
                                blocking: true,
                                message: format!(
                                    "规则集 `{tag}` 依赖代理或自定义 HTTP 客户端，首版普通权限快照器不可悄悄绕过该策略"
                                ),
                            });
                        }

                        let redacted = redact_url_for_display(&raw_url);
                        remote_rules.push(RemoteRulePlan {
                            tag: tag.clone(),
                            format: format.clone(),
                            raw_url,
                            is_http: validated.is_http,
                            host: validated.host.clone(),
                            http_client: explicit_hc.clone(),
                            can_stage_equivalently,
                        });
                        rule_sources.push(RuleSourceSummary {
                            tag,
                            format,
                            is_remote: true,
                            is_http: validated.is_http,
                            host: Some(validated.host),
                            url_redacted: redacted.map(|r| r.redacted),
                            http_client: explicit_hc,
                            can_stage_equivalently,
                            sha256: None,
                            size_bytes: None,
                            status: if can_stage_equivalently {
                                RuleStageStatus::Pending
                            } else {
                                RuleStageStatus::Unsupported
                            },
                        });
                    }
                    "local" => {
                        blocking_issues.push(ValidationIssue {
                            field_path: format!("{fp}.path"),
                            blocking: true,
                            message: format!("禁止导入配置直接引用任意本地规则文件路径（{tag}）"),
                        });
                        rule_sources.push(RuleSourceSummary {
                            tag,
                            format,
                            is_remote: false,
                            is_http: false,
                            host: None,
                            url_redacted: None,
                            http_client: None,
                            can_stage_equivalently: false,
                            sha256: None,
                            size_bytes: None,
                            status: RuleStageStatus::Unsupported,
                        });
                    }
                    other => {
                        blocking_issues.push(ValidationIssue {
                            field_path: format!("{fp}.type"),
                            blocking: true,
                            message: format!("不支持的规则集类型 `{other}`"),
                        });
                    }
                }
            }
        }
    }

    // 9. Validate DNS final & rules (after rule_set_tags have been collected).
    if let Some(dns_val) = root.get("dns") {
        let dns_obj = expect_object(dns_val, "dns")?;
        if let Some(final_dns) = optional_string(dns_obj, "final", "dns.final")? {
            if !dns_server_tags.contains(&final_dns) {
                return Err(AppError::new(
                    ErrorCode::ValidationFailed,
                    ErrorStage::Validate,
                    format!("dns.final 引用了不存在的服务器 `{final_dns}`"),
                )
                .with_field("dns.final"));
            }
        }

        if let Some(rules_val) = dns_obj.get("rules") {
            let rules_arr = expect_array(rules_val, "dns.rules")?;
            for (i, item) in rules_arr.iter().enumerate() {
                let fp = format!("dns.rules[{i}]");
                let obj = expect_object(item, &fp)?;
                if let Some(srv) = optional_string(obj, "server", &format!("{fp}.server"))? {
                    if !dns_server_tags.contains(&srv) {
                        return Err(AppError::new(
                            ErrorCode::ValidationFailed,
                            ErrorStage::Validate,
                            format!("DNS 规则引用了不存在的服务器 `{srv}`"),
                        )
                        .with_field(format!("{fp}.server")));
                    }
                }
                validate_rule_set_refs(obj, &rule_set_tags, &fp)?;
            }
        }
    }

    // 10. Validate route rules & top-level route refs.
    if let Some(route_val) = root.get("route") {
        let route_obj = route_val.as_object().unwrap();
        if let Some(final_out) = optional_string(route_obj, "final", "route.final")? {
            if !outbound_meta.contains_key(&final_out) {
                return Err(AppError::new(
                    ErrorCode::ValidationFailed,
                    ErrorStage::Validate,
                    format!("route.final 引用了不存在的出站 `{final_out}`"),
                )
                .with_field("route.final"));
            }
        }
        if let Some(ddr) = optional_string(
            route_obj,
            "default_domain_resolver",
            "route.default_domain_resolver",
        )? {
            if !dns_server_tags.contains(&ddr) {
                return Err(AppError::new(
                    ErrorCode::ValidationFailed,
                    ErrorStage::Validate,
                    format!("route.default_domain_resolver 引用了不存在的 DNS 服务器 `{ddr}`"),
                )
                .with_field("route.default_domain_resolver"));
            }
        }

        if let Some(rules_val) = route_obj.get("rules") {
            let rules_arr = expect_array(rules_val, "route.rules")?;
            route_rule_count = rules_arr.len() as u32;
            for (i, item) in rules_arr.iter().enumerate() {
                let fp = format!("route.rules[{i}]");
                let obj = expect_object(item, &fp)?;
                if let Some(out) = optional_string(obj, "outbound", &format!("{fp}.outbound"))? {
                    if !outbound_meta.contains_key(&out) {
                        return Err(AppError::new(
                            ErrorCode::ValidationFailed,
                            ErrorStage::Validate,
                            format!("路由规则引用了不存在的出站 `{out}`"),
                        )
                        .with_field(format!("{fp}.outbound")));
                    }
                }
                validate_rule_set_refs(obj, &rule_set_tags, &fp)?;
            }
        }
    }

    if !stripped_fields.is_empty() {
        warnings.push(format!(
            "生成 TUN 运行配置时将忽略 {} 个当前平台不支持的网卡设置",
            stripped_fields.len()
        ));
    }

    Ok(AnalyzedConfig {
        raw_sha256,
        root,
        primary_inbound_tag,
        tun_interface_name,
        auto_route,
        strict_route,
        selector_tag,
        interrupt_exist_connections,
        default_node,
        nodes,
        route_rule_count,
        dns_server_count,
        http_client_count,
        remote_rules,
        rule_sources,
        stripped_fields,
        warnings,
        blocking_issues,
    })
}

mod app_routing;
pub use app_routing::normalize_app_routing;
mod ip_routing;
pub use ip_routing::normalize_ip_routing;
mod materialize;
mod validation;
pub use materialize::*;
use validation::*;

/// Produce human-readable diff lines comparing an existing profile revision with a candidate revision.
pub fn diff_profile_summaries(old: &ProfileSummary, new: &ProfileSummary) -> Vec<String> {
    let mut diffs = Vec::new();
    if old.raw_sha256 != new.raw_sha256 {
        diffs.push("配置文件内容已更新".to_string());
    } else {
        diffs.push("配置文件内容无变化".to_string());
    }

    let old_nodes: HashSet<&str> = old.nodes.iter().map(|n| n.tag.as_str()).collect();
    let new_nodes: HashSet<&str> = new.nodes.iter().map(|n| n.tag.as_str()).collect();
    let added: Vec<&str> = new
        .nodes
        .iter()
        .filter(|n| !old_nodes.contains(n.tag.as_str()))
        .map(|n| n.tag.as_str())
        .collect();
    let removed: Vec<&str> = old
        .nodes
        .iter()
        .filter(|n| !new_nodes.contains(n.tag.as_str()))
        .map(|n| n.tag.as_str())
        .collect();
    if !added.is_empty() {
        diffs.push(format!("新增节点：{}", added.join("、")));
    }
    if !removed.is_empty() {
        diffs.push(format!("移除节点：{}", removed.join("、")));
    }
    if old.route_rule_count != new.route_rule_count {
        diffs.push(format!(
            "路由规则数量：{} → {}",
            old.route_rule_count, new.route_rule_count
        ));
    }
    if old.dns_server_count != new.dns_server_count {
        diffs.push(format!(
            "DNS 服务器数量：{} → {}",
            old.dns_server_count, new.dns_server_count
        ));
    }
    if old.rule_set_count != new.rule_set_count {
        diffs.push(format!(
            "分流规则数量：{} → {}",
            old.rule_set_count, new.rule_set_count
        ));
    }
    diffs
}

#[cfg(test)]
mod tests {
    use super::*;

    const STRUCTURE_ONLY: &str = include_str!("../../../docs/examples/structure-only.json");

    #[test]
    fn c01_analyzes_structure_only_fixture_accurately() {
        let analyzed = analyze_config_bytes(STRUCTURE_ONLY.as_bytes(), false).unwrap();
        assert!(
            analyzed.can_activate(),
            "blocking: {:?}",
            analyzed.blocking_issues
        );
        assert_eq!(analyzed.tun_interface_name.as_deref(), Some("DesignDemo"));
        assert!(analyzed.auto_route);
        assert!(!analyzed.strict_route);
        assert_eq!(analyzed.selector_tag.as_deref(), Some("pick"));
        assert!(analyzed.interrupt_exist_connections);
        assert_eq!(analyzed.default_node.as_deref(), Some("tuic-a"));
        assert_eq!(analyzed.nodes.len(), 4);
        let tags: Vec<&str> = analyzed.nodes.iter().map(|n| n.tag.as_str()).collect();
        assert_eq!(tags, vec!["tuic-a", "ws-a", "tuic-b", "ws-b"]);
        assert!(!tags.contains(&"local")); // direct must not be in selector list
        assert_eq!(analyzed.nodes[0].transport_summary, "TUIC · TLS");
        assert_eq!(analyzed.nodes[1].transport_summary, "VLESS · WS + TLS");
        assert_eq!(analyzed.http_client_count, 2);
        assert_eq!(analyzed.dns_server_count, 3);
        assert_eq!(analyzed.route_rule_count, 7);
        assert_eq!(analyzed.rule_sources.len(), 12);
        assert!(analyzed
            .rule_sources
            .iter()
            .all(|r| r.is_http && r.can_stage_equivalently));
        if cfg!(windows) {
            assert_eq!(analyzed.stripped_fields.len(), 3);
        } else {
            assert_eq!(analyzed.stripped_fields, ["inbounds[0].auto_redirect"]);
        }
    }

    #[test]
    fn c02_rejects_missing_member_cycles_and_forbidden_fields() {
        // Missing selector member
        let bad_member = br#"{
          "inbounds":[{"type":"tun","tag":"in"}],
          "outbounds":[{"type":"selector","tag":"pick","outbounds":["ghost"],"default":"ghost"}]
        }"#;
        let err = analyze_config_bytes(bad_member, false).unwrap_err();
        assert_eq!(err.code, ErrorCode::ValidationFailed);
        assert_eq!(err.field_path.as_deref(), Some("outbounds[0].outbounds[0]"));

        // Selector default not in members
        let bad_default = br#"{
          "inbounds":[{"type":"tun","tag":"in"}],
          "outbounds":[
            {"type":"selector","tag":"pick","outbounds":["a"],"default":"b"},
            {"type":"direct","tag":"a"},
            {"type":"direct","tag":"b"}
          ]
        }"#;
        let err = analyze_config_bytes(bad_default, false).unwrap_err();
        assert_eq!(err.field_path.as_deref(), Some("outbounds[0].default"));

        // Outbound detour cycle
        let cycle = br#"{
          "inbounds":[{"type":"tun","tag":"in"}],
          "outbounds":[
            {"type":"selector","tag":"pick","outbounds":["n1"]},
            {"type":"tuic","tag":"n1","detour":"n2"},
            {"type":"vless","tag":"n2","detour":"n1"}
          ]
        }"#;
        let err = analyze_config_bytes(cycle, false).unwrap_err();
        assert_eq!(err.code, ErrorCode::ValidationFailed);

        // Forbidden clash_api & log.output & mixed inbound -> save-only (blocking_issues non-empty)
        let blocked = br#"{
          "log":{"level":"info","output":"C:/evil.log"},
          "inbounds":[{"type":"tun","tag":"in"},{"type":"mixed","tag":"m","listen":"0.0.0.0"}],
          "outbounds":[{"type":"selector","tag":"pick","outbounds":["d"]},{"type":"direct","tag":"d"}],
          "experimental":{"clash_api":{"external_controller":"0.0.0.0:9090"}}
        }"#;
        let analyzed = analyze_config_bytes(blocked, false).unwrap();
        assert!(!analyzed.can_activate());
        let paths: Vec<&str> = analyzed
            .blocking_issues
            .iter()
            .map(|b| b.field_path.as_str())
            .collect();
        assert!(paths.contains(&"log.output"));
        assert!(paths.contains(&"experimental.clash_api"));
        assert!(paths.contains(&"inbounds[1].type"));
    }

    #[test]
    fn rejects_invalid_tun_parameters_before_starting_the_kernel() {
        let base: Value =
            serde_json::from_str(include_str!("../../../tests/fixtures/valid_minimal.json"))
                .unwrap();
        for (field, invalid) in [
            ("mtu", Value::from(0)),
            ("mtu", Value::from(70_000)),
            ("stack", Value::from("invalid")),
            ("auto_route", Value::from("true")),
            ("strict_route", Value::from(0)),
            ("address", serde_json::json!(["not-a-cidr"])),
            ("address", serde_json::json!(["2001:db8::1/129"])),
        ] {
            let mut config = base.clone();
            config["inbounds"][0][field] = invalid;
            let err = analyze_config_bytes(config.to_string().as_bytes(), false).unwrap_err();
            assert_eq!(err.code, ErrorCode::ValidationFailed, "field: {field}");
            assert!(err
                .field_path
                .as_deref()
                .unwrap_or_default()
                .starts_with("inbounds[0]"));
        }
    }

    #[test]
    fn materializes_windows_runtime_copy_cleanly() {
        let analyzed = analyze_config_bytes(STRUCTURE_ONLY.as_bytes(), false).unwrap();
        let mut rule_paths = BTreeMap::new();
        for r in &analyzed.remote_rules {
            rule_paths.insert(
                r.tag.clone(),
                format!("C:\\ProgramData\\Chengliu\\rules\\{}.srs", r.tag),
            );
        }
        let mat = materialize_runtime_config(
            &analyzed,
            &RuntimeMaterializePlan {
                rule_local_paths: rule_paths.clone(),
                cache_db_path: "C:\\ProgramData\\Chengliu\\cache\\p1-r1.db".to_string(),
                clash_api_port: 19091,
                clash_api_secret: "0123456789abcdef0123456789abcdef".to_string(),
                preferred_node: Some("ws-b".to_string()),
                tun_interface_override: None,
                proxy_mode: ProxyMode::Tun,
                routing_mode: LocalProxyRoutingMode::Rule,
                ip_routing: Default::default(),
                app_routing: Default::default(),
                local_proxy_port: 3067,
                enable_tun_ipv6: true,
                tun_route_excludes: Vec::new(),
                test_no_tun: false,
            },
        )
        .unwrap();
        assert_eq!(mat.rewritten_rule_count, 12);
        assert_eq!(mat.effective_default_node, "ws-b");
        let parsed: Value = serde_json::from_str(&mat.json_text).unwrap();
        assert_eq!(parsed["inbounds"][0]["type"], "tun");
        assert_eq!(parsed["inbounds"][0]["stack"], "gvisor");
        assert!(parsed["inbounds"][0]["address"]
            .as_array()
            .unwrap()
            .iter()
            .any(|address| address.as_str().is_some_and(|text| text.starts_with("fd"))));
        let route_excludes = parsed["inbounds"][0]["route_exclude_address"]
            .as_array()
            .unwrap();
        assert!(route_excludes.iter().any(|entry| entry == "172.27.88.0/30"));
        assert!(route_excludes.iter().any(|entry| entry == "fd00::/126"));
        assert!(analyzed.root["inbounds"][0]
            .get("route_exclude_address")
            .is_none());

        let mut with_existing_exclusion: Value = serde_json::from_str(STRUCTURE_ONLY).unwrap();
        with_existing_exclusion["inbounds"][0]["route_exclude_address"] =
            serde_json::json!(["192.0.2.0/24"]);
        let analyzed_with_existing =
            analyze_config_bytes(with_existing_exclusion.to_string().as_bytes(), false).unwrap();
        let preserved = materialize_runtime_config(
            &analyzed_with_existing,
            &RuntimeMaterializePlan {
                rule_local_paths: rule_paths.clone(),
                cache_db_path: "C:\\ProgramData\\Chengliu\\cache\\p1-r1.db".to_string(),
                clash_api_port: 19091,
                clash_api_secret: "0123456789abcdef0123456789abcdef".to_string(),
                preferred_node: None,
                tun_interface_override: None,
                proxy_mode: ProxyMode::Tun,
                routing_mode: LocalProxyRoutingMode::Rule,
                ip_routing: Default::default(),
                app_routing: Default::default(),
                local_proxy_port: 3067,
                enable_tun_ipv6: true,
                tun_route_excludes: Vec::new(),
                test_no_tun: false,
            },
        )
        .unwrap();
        let preserved_json: Value = serde_json::from_str(&preserved.json_text).unwrap();
        let preserved_excludes = preserved_json["inbounds"][0]["route_exclude_address"]
            .as_array()
            .unwrap();
        assert!(preserved_excludes.iter().any(|entry| entry == "192.0.2.0/24"));
        assert!(preserved_excludes.iter().any(|entry| entry == "172.27.88.0/30"));
        if cfg!(windows) {
            assert!(parsed["inbounds"][0].get("iproute2_table_index").is_none());
        } else {
            assert!(parsed["inbounds"][0].get("iproute2_table_index").is_some());
        }
        assert!(parsed["inbounds"][0].get("auto_redirect").is_none());
        assert_eq!(parsed["route"]["rule_set"][0]["type"], "local");
        assert!(parsed["route"]["rule_set"][0].get("url").is_none());
        assert_eq!(
            parsed["experimental"]["clash_api"]["external_controller"],
            "127.0.0.1:19091"
        );
        assert_eq!(parsed["log"]["level"], "info");
        assert!(parsed["log"].get("output").is_none());
        assert_eq!(parsed["experimental"]["cache_file"]["store_fakeip"], false);
        assert_eq!(parsed["experimental"]["cache_file"]["store_rdrc"], false);
        assert_eq!(parsed["outbounds"][0]["default"], "ws-b");

        let mut explicit = analyzed.clone();
        explicit.root["inbounds"][0]["stack"] = Value::String("system".into());
        let explicit_mat = materialize_runtime_config(
            &explicit,
            &RuntimeMaterializePlan {
                rule_local_paths: rule_paths.clone(),
                cache_db_path: "C:\\ProgramData\\Chengliu\\cache\\p1-r1.db".to_string(),
                clash_api_port: 19091,
                clash_api_secret: "0123456789abcdef0123456789abcdef".to_string(),
                preferred_node: None,
                tun_interface_override: None,
                proxy_mode: ProxyMode::Tun,
                routing_mode: LocalProxyRoutingMode::Rule,
                ip_routing: Default::default(),
                app_routing: Default::default(),
                local_proxy_port: 3067,
                enable_tun_ipv6: true,
                tun_route_excludes: Vec::new(),
                test_no_tun: false,
            },
        )
        .unwrap();
        let explicit_parsed: Value = serde_json::from_str(&explicit_mat.json_text).unwrap();
        assert_eq!(explicit_parsed["inbounds"][0]["stack"], "system");

        let mut logging = analyzed.clone();
        logging.root["log"]["disabled"] = Value::Bool(true);
        let logging_mat = materialize_runtime_config(
            &logging,
            &RuntimeMaterializePlan {
                rule_local_paths: rule_paths.clone(),
                cache_db_path: "C:\\ProgramData\\Chengliu\\cache\\p1-r1.db".to_string(),
                clash_api_port: 19091,
                clash_api_secret: "0123456789abcdef0123456789abcdef".to_string(),
                preferred_node: None,
                tun_interface_override: None,
                proxy_mode: ProxyMode::Tun,
                routing_mode: LocalProxyRoutingMode::Rule,
                ip_routing: Default::default(),
                app_routing: Default::default(),
                local_proxy_port: 3067,
                enable_tun_ipv6: true,
                tun_route_excludes: Vec::new(),
                test_no_tun: false,
            },
        )
        .unwrap();
        let logging_parsed: Value = serde_json::from_str(&logging_mat.json_text).unwrap();
        assert_eq!(logging_parsed["log"]["disabled"], false);
        assert_eq!(logging.root["log"]["disabled"], true);

        // Local proxy mode (Global) replaces TUN with loopback mixed inbound and injects clash_mode rules.
        let local_mat = materialize_runtime_config(
            &analyzed,
            &RuntimeMaterializePlan {
                rule_local_paths: rule_paths,
                cache_db_path: "C:\\ProgramData\\Chengliu\\cache\\p1-r1.db".to_string(),
                clash_api_port: 19091,
                clash_api_secret: "0123456789abcdef0123456789abcdef".to_string(),
                preferred_node: Some("ws-b".to_string()),
                tun_interface_override: None,
                proxy_mode: ProxyMode::LocalProxy,
                routing_mode: LocalProxyRoutingMode::Global,
                ip_routing: Default::default(),
                app_routing: Default::default(),
                local_proxy_port: 3067,
                enable_tun_ipv6: true,
                tun_route_excludes: Vec::new(),
                test_no_tun: false,
            },
        )
        .unwrap();
        let local_parsed: Value = serde_json::from_str(&local_mat.json_text).unwrap();
        assert_eq!(local_parsed["inbounds"].as_array().unwrap().len(), 1);
        assert_eq!(local_parsed["inbounds"][0]["type"], "mixed");
        assert_eq!(local_parsed["inbounds"][0]["tag"], "in");
        assert_eq!(local_parsed["inbounds"][0]["listen"], "127.0.0.1");
        assert_eq!(local_parsed["inbounds"][0]["listen_port"], 3067);
        assert!(local_parsed["inbounds"][0]
            .get("set_system_proxy")
            .is_none());
        assert_eq!(
            local_parsed["experimental"]["clash_api"]["default_mode"],
            "global"
        );
        let rules = local_parsed["route"]["rules"].as_array().unwrap();
        // Leading sniff, hijack-dns, ip_is_private remain before clash_mode=global!
        assert_eq!(rules[0]["action"], "sniff");
        assert_eq!(rules[1]["action"], "hijack-dns");
        assert_eq!(rules[2]["ip_is_private"], true);
        assert_eq!(rules[3]["clash_mode"], "global");
        assert_eq!(rules[3]["outbound"], "pick");
        assert_eq!(rules.last().unwrap()["clash_mode"], "rule");
        assert_eq!(rules.last().unwrap()["outbound"], "pick");
        // DNS rules prepend clash_mode=global -> dns.final ("secure").
        let dns_rules = local_parsed["dns"]["rules"].as_array().unwrap();
        assert_eq!(dns_rules[0]["clash_mode"], "global");
        assert_eq!(dns_rules[0]["server"], "secure");
    }

    #[test]
    fn materialization_adds_dns_hijack_for_tun_and_local_proxy_without_mutating_raw_config() {
        let mut raw: Value =
            serde_json::from_str(include_str!("../../../tests/fixtures/valid_minimal.json"))
                .unwrap();
        raw["dns"] = serde_json::json!({
            "servers": [{"type": "local", "tag": "local-dns"}],
            "final": "local-dns"
        });
        let analyzed = analyze_config_bytes(raw.to_string().as_bytes(), false).unwrap();
        assert!(!analyzed.root["route"]["rules"]
            .as_array()
            .unwrap()
            .iter()
            .any(|rule| rule["action"] == "hijack-dns"));

        for proxy_mode in [ProxyMode::Tun, ProxyMode::LocalProxy] {
            let materialized = materialize_runtime_config(
                &analyzed,
                &RuntimeMaterializePlan {
                    rule_local_paths: BTreeMap::new(),
                    cache_db_path: "cache.db".into(),
                    clash_api_port: 19093,
                    clash_api_secret: "secret".into(),
                    preferred_node: None,
                    tun_interface_override: None,
                    proxy_mode,
                    routing_mode: LocalProxyRoutingMode::Rule,
                    ip_routing: Default::default(),
                app_routing: Default::default(),
                    local_proxy_port: 3067,
                    enable_tun_ipv6: true,
                    tun_route_excludes: Vec::new(),
                    test_no_tun: false,
                },
            )
            .unwrap();
            let rendered: Value = serde_json::from_str(&materialized.json_text).unwrap();
            let rules = rendered["route"]["rules"].as_array().unwrap();
            assert_eq!(rules[0]["action"], "sniff");
            assert_eq!(rules[1]["action"], "hijack-dns");
            if proxy_mode == ProxyMode::Tun {
                assert_eq!(rules[2]["ip_is_private"], true);
            } else {
                assert_eq!(rules[2]["ip_is_private"], true);
                assert!(rules
                    .iter()
                    .any(|rule| rule["clash_mode"] == "global"));
            }
        }

        assert!(!analyzed.root["route"]["rules"]
            .as_array()
            .unwrap()
            .iter()
            .any(|rule| rule["action"] == "hijack-dns"));
    }

    #[test]
    fn materialization_preserves_outbound_detours_in_tun_and_local_proxy_modes() {
        let mut raw: Value =
            serde_json::from_str(include_str!("../../../tests/fixtures/valid_minimal.json"))
                .unwrap();
        raw["outbounds"][1]["detour"] = Value::String("direct".into());
        raw["outbounds"][2]["detour"] = Value::String("direct".into());
        let analyzed = analyze_config_bytes(raw.to_string().as_bytes(), false).unwrap();

        for proxy_mode in [ProxyMode::Tun, ProxyMode::LocalProxy] {
            let materialized = materialize_runtime_config(
                &analyzed,
                &RuntimeMaterializePlan {
                    rule_local_paths: BTreeMap::new(),
                    cache_db_path: "cache.db".into(),
                    clash_api_port: 19094,
                    clash_api_secret: "secret".into(),
                    preferred_node: None,
                    tun_interface_override: None,
                    proxy_mode,
                    routing_mode: LocalProxyRoutingMode::Rule,
                    ip_routing: Default::default(),
                app_routing: Default::default(),
                    local_proxy_port: 3067,
                    enable_tun_ipv6: true,
                    tun_route_excludes: Vec::new(),
                    test_no_tun: false,
                },
            )
            .unwrap();
            let rendered: Value = serde_json::from_str(&materialized.json_text).unwrap();
            assert_eq!(rendered["outbounds"][1]["detour"], "direct");
            assert_eq!(rendered["outbounds"][2]["detour"], "direct");
        }
    }

    #[test]
    fn materializes_direct_local_proxy_mode_with_direct_route_and_dns_rules() {
        let mut raw: Value = serde_json::from_str(STRUCTURE_ONLY).unwrap();
        raw["dns"]["rules"]
            .as_array_mut()
            .unwrap()
            .insert(0, serde_json::json!({"outbound":"any","server":"boot"}));
        let analyzed = analyze_config_bytes(raw.to_string().as_bytes(), false).unwrap();
        let materialized = materialize_runtime_config(
            &analyzed,
            &RuntimeMaterializePlan {
                rule_local_paths: analyzed
                    .remote_rules
                    .iter()
                    .map(|rule| {
                        (
                            rule.tag.clone(),
                            format!("C:\\Rules\\{}.srs", rule.tag),
                        )
                    })
                    .collect(),
                cache_db_path: "cache.db".into(),
                clash_api_port: 19095,
                clash_api_secret: "secret".into(),
                preferred_node: None,
                tun_interface_override: None,
                proxy_mode: ProxyMode::LocalProxy,
                routing_mode: LocalProxyRoutingMode::Direct,
                ip_routing: Default::default(),
                app_routing: Default::default(),
                local_proxy_port: 3067,
                enable_tun_ipv6: true,
                tun_route_excludes: Vec::new(),
                test_no_tun: false,
            },
        )
        .unwrap();
        let rendered: Value = serde_json::from_str(&materialized.json_text).unwrap();
        assert_eq!(
            rendered["experimental"]["clash_api"]["default_mode"],
            "direct"
        );
        let route_rules = rendered["route"]["rules"].as_array().unwrap();
        assert!(route_rules.iter().any(|rule| {
            rule == &serde_json::json!({"clash_mode":"direct","outbound":"local"})
        }));
        assert!(route_rules.iter().any(|rule| {
            rule == &serde_json::json!({"clash_mode":"global","outbound":"pick"})
        }));
        let dns_rules = rendered["dns"]["rules"].as_array().unwrap();
        assert_eq!(dns_rules[0], serde_json::json!({"outbound":"any","server":"boot"}));
        assert_eq!(dns_rules[1]["clash_mode"], "global");
        assert_eq!(dns_rules[2]["clash_mode"], "direct");
        assert!(dns_rules.iter().any(|rule| {
            rule == &serde_json::json!({"clash_mode":"direct","server":"regional"})
        }));
    }

    #[test]
    fn direct_mode_prefers_explicitly_direct_dns_server() {
        let mut raw: Value = serde_json::from_str(STRUCTURE_ONLY).unwrap();
        raw["dns"]["servers"][1]["detour"] = Value::String("local".into());
        let analyzed = analyze_config_bytes(raw.to_string().as_bytes(), false).unwrap();
        let materialized = materialize_runtime_config(
            &analyzed,
            &RuntimeMaterializePlan {
                rule_local_paths: analyzed
                    .remote_rules
                    .iter()
                    .map(|rule| {
                        (
                            rule.tag.clone(),
                            format!("C:\\Rules\\{}.srs", rule.tag),
                        )
                    })
                    .collect(),
                cache_db_path: "cache.db".into(),
                clash_api_port: 19096,
                clash_api_secret: "secret".into(),
                preferred_node: None,
                tun_interface_override: None,
                proxy_mode: ProxyMode::LocalProxy,
                routing_mode: LocalProxyRoutingMode::Direct,
                ip_routing: Default::default(),
                app_routing: Default::default(),
                local_proxy_port: 3067,
                enable_tun_ipv6: true,
                tun_route_excludes: Vec::new(),
                test_no_tun: false,
            },
        )
        .unwrap();
        let rendered: Value = serde_json::from_str(&materialized.json_text).unwrap();
        let dns_rules = rendered["dns"]["rules"].as_array().unwrap();
        assert!(dns_rules.iter().any(|rule| {
            rule == &serde_json::json!({"clash_mode":"direct","server":"regional"})
        }));
        assert!(!dns_rules.iter().any(|rule| {
            rule == &serde_json::json!({"clash_mode":"direct","server":"boot"})
        }));
    }

    #[test]
    fn accepts_loopback_mixed_config_and_synthesizes_tun_in_tun_mode() {
        let cfg = br#"{
          "inbounds": [{"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 7890}],
          "outbounds": [
            {"type": "selector", "tag": "pick", "outbounds": ["n1"], "default": "n1"},
            {"type": "vless", "tag": "n1", "server": "192.0.2.1", "server_port": 443, "uuid": "00000000-0000-4000-8000-000000000001"},
            {"type": "direct", "tag": "direct"}
          ],
          "route": {"rules": [{"action": "sniff"}, {"ip_is_private": true, "outbound": "direct"}], "final": "pick"}
        }"#;
        let analyzed = analyze_config_bytes(cfg, false).unwrap();
        assert!(analyzed.can_activate(), "{:?}", analyzed.blocking_issues);
        let mat_tun = materialize_runtime_config(
            &analyzed,
            &RuntimeMaterializePlan {
                rule_local_paths: BTreeMap::new(),
                cache_db_path: "cache.db".into(),
                clash_api_port: 19092,
                clash_api_secret: "secret".into(),
                preferred_node: None,
                tun_interface_override: None,
                proxy_mode: ProxyMode::Tun,
                routing_mode: LocalProxyRoutingMode::Rule,
                ip_routing: Default::default(),
                app_routing: Default::default(),
                local_proxy_port: 3067,
                enable_tun_ipv6: true,
                tun_route_excludes: Vec::new(),
                test_no_tun: false,
            },
        )
        .unwrap();
        let parsed: Value = serde_json::from_str(&mat_tun.json_text).unwrap();
        assert_eq!(parsed["inbounds"][0]["type"], "tun");
        assert_eq!(parsed["inbounds"][0]["tag"], "mixed-in");
        let expected_iface = if cfg!(windows) {
            "ChengliuTun"
        } else {
            "chengliu-tun"
        };
        assert_eq!(parsed["inbounds"][0]["interface_name"], expected_iface);
        assert_eq!(parsed["inbounds"][0]["auto_route"], true);
        assert_eq!(parsed["inbounds"][0]["strict_route"], true);
        assert_eq!(parsed["inbounds"][0]["address"].as_array().unwrap().len(), 2);
        assert_eq!(parsed["route"]["auto_detect_interface"], true);
    }

    #[test]
    fn local_modes_keep_default_outbound_and_override_partial_global_rules() {
        let mut input: Value =
            serde_json::from_str(include_str!("../../../tests/fixtures/valid_minimal.json"))
                .unwrap();
        input["outbounds"].as_array_mut().unwrap().rotate_right(1);
        input["route"] = serde_json::json!({"rules":[
            {"action":"sniff"},
            {"protocol":"dns","action":"hijack-dns"},
            {"clash_mode":"global","domain":"one.example","outbound":"direct"},
            {"domain":"other.example","outbound":"direct"}
        ]});
        let analyze =
            |value: &Value| analyze_config_bytes(value.to_string().as_bytes(), false).unwrap();
        let mut plan = RuntimeMaterializePlan {
            rule_local_paths: Default::default(),
            cache_db_path: "cache.db".into(),
            clash_api_port: 19092,
            clash_api_secret: "secret".into(),
            preferred_node: None,
            tun_interface_override: None,
            proxy_mode: ProxyMode::LocalProxy,
            routing_mode: LocalProxyRoutingMode::Rule,
            ip_routing: Default::default(),
            app_routing: Default::default(),
            local_proxy_port: 3067,
            enable_tun_ipv6: true,
            tun_route_excludes: Vec::new(),
            test_no_tun: false,
        };
        let render = |cfg: &Value, plan: &RuntimeMaterializePlan| -> Value {
            serde_json::from_str(
                &materialize_runtime_config(&analyze(cfg), plan)
                    .unwrap()
                    .json_text,
            )
            .unwrap()
        };
        let local = render(&input, &plan);
        let rules = local["route"]["rules"].as_array().unwrap();
        assert_eq!(rules[1]["action"], "hijack-dns");
        assert_eq!(
            rules[2],
            serde_json::json!({"clash_mode":"global","outbound":"节点 选择"})
        );
        assert_eq!(rules[3], serde_json::json!({"clash_mode":"direct","outbound":"direct"}));
        assert_eq!(rules[4], input["route"]["rules"][2]);
        assert_eq!(rules.last().unwrap()["outbound"], "direct");
        assert!(local["route"].get("auto_detect_interface").is_none());
        plan.proxy_mode = ProxyMode::Tun;
        input["route"]["default_interface"] = Value::from("Ethernet");
        let tun = render(&input, &plan);
        assert_eq!(tun["route"], input["route"]);
    }

    #[test]
    fn accepts_sbm_cn_routing_with_direct_domain_resolver_and_trusted_lan_origin() {
        let lan_origin = "http://192.168.10.20:46981";
        let sbm_cn = serde_json::json!({
            "log": {"level": "info", "timestamp": true},
            "http_clients": [{"tag": "rules-http", "domain_resolver": "dns-direct"}],
            "dns": {
                "servers": [
                    {"type": "udp", "tag": "dns-direct", "server": "223.5.5.5"},
                    {"type": "https", "tag": "dns-remote", "server": "1.1.1.1", "detour": "proxy"},
                    {"type": "local", "tag": "dns-local"}
                ],
                "rules": [
                    {"domain_suffix": ["localhost", "local", "lan", "home.arpa"], "server": "dns-local"},
                    {"domain_suffix": ["example.com"], "server": "dns-remote"},
                    {"domain_suffix": ["example.cn"], "server": "dns-direct"},
                    {"rule_set": "ads", "action": "reject"},
                    {"rule_set": "geosite-cn", "server": "dns-direct"}
                ],
                "final": "dns-remote",
                "strategy": "ipv4_only"
            },
            "inbounds": [{
                "type": "tun",
                "tag": "tun-in",
                "interface_name": "singbox-tun",
                "address": ["172.19.0.1/30"],
                "auto_route": true,
                "strict_route": true,
                "udp_timeout": "5m"
            }],
            "outbounds": [
                {"type": "selector", "tag": "proxy", "outbounds": ["hk1-tuic-alice"], "default": "hk1-tuic-alice", "interrupt_exist_connections": true},
                {"type": "tuic", "tag": "hk1-tuic-alice", "server": "192.0.2.1", "server_port": 443, "uuid": "00000000-0000-4000-8000-000000000001", "password": "pw", "tls": {"enabled": true, "server_name": "hk.example.invalid"}},
                {"type": "direct", "tag": "direct"}
            ],
            "route": {
                "default_domain_resolver": "dns-direct",
                "rule_set": [
                    {"tag": "geosite-cn", "type": "remote", "format": "binary", "url": format!("{lan_origin}/api/v1/rules/geosite-cn.srs"), "http_client": "rules-http", "update_interval": "1d"},
                    {"tag": "geoip-cn", "type": "remote", "format": "binary", "url": format!("{lan_origin}/api/v1/rules/geoip-cn.srs"), "http_client": "rules-http", "update_interval": "1d"},
                    {"tag": "ads", "type": "remote", "format": "binary", "url": format!("{lan_origin}/api/v1/rules/ads.srs"), "http_client": "rules-http", "update_interval": "1d"}
                ],
                "rules": [
                    {"action": "sniff"},
                    {"protocol": "dns", "action": "hijack-dns"},
                    {"ip_is_private": true, "outbound": "direct"},
                    {"domain_suffix": ["localhost", "local", "lan", "home.arpa"], "outbound": "direct"},
                    {"domain_suffix": ["example.com"], "outbound": "proxy"},
                    {"domain_suffix": ["example.cn"], "outbound": "direct"},
                    {"rule_set": "ads", "action": "reject"},
                    {"rule_set": "geosite-cn", "outbound": "direct"},
                    {"rule_set": "geoip-cn", "outbound": "direct"}
                ],
                "final": "proxy",
                "auto_detect_interface": true
            },
            "experimental": {"cache_file": {"enabled": true}}
        });
        let raw = serde_json::to_vec(&sbm_cn).unwrap();

        // Untrusted import still rejects private LAN rule URLs (SSRF protection).
        let err = analyze_config_bytes(&raw, false).unwrap_err();
        assert_eq!(err.code, ErrorCode::UrlSsrfBlocked);

        // Trusted same-origin SBM portal allows LAN rule URLs and direct domain_resolver.
        let analyzed = analyze_config_bytes_with_trusted_origin(&raw, false, Some(lan_origin)).unwrap();
        assert!(analyzed.can_activate(), "blocking: {:?}", analyzed.blocking_issues);
        assert_eq!(analyzed.remote_rules.len(), 3);
        assert!(analyzed.remote_rules.iter().all(|r| r.can_stage_equivalently));

        // Materializing for both TUN and LocalProxy rewrites rule_set to local snapshots.
        let mut rule_paths = BTreeMap::new();
        for tag in ["geosite-cn", "geoip-cn", "ads"] {
            rule_paths.insert(tag.to_string(), format!("C:\\Rules\\{tag}.srs"));
        }
        for mode in [ProxyMode::Tun, ProxyMode::LocalProxy] {
            let mat = materialize_runtime_config(
                &analyzed,
                &RuntimeMaterializePlan {
                    rule_local_paths: rule_paths.clone(),
                    cache_db_path: "C:\\Cache\\cache.db".into(),
                    clash_api_port: 19095,
                    clash_api_secret: "secret".into(),
                    preferred_node: None,
                    tun_interface_override: None,
                    proxy_mode: mode,
                    routing_mode: LocalProxyRoutingMode::Rule,
                    ip_routing: Default::default(),
                app_routing: Default::default(),
                    local_proxy_port: 3067,
                    enable_tun_ipv6: true,
                    tun_route_excludes: Vec::new(),
                    test_no_tun: false,
                },
            )
            .unwrap();
            assert_eq!(mat.rewritten_rule_count, 3);
            let parsed: Value = serde_json::from_str(&mat.json_text).unwrap();
            assert_eq!(parsed["route"]["rule_set"][0]["type"], "local");
            assert!(parsed["route"]["rule_set"][0].get("http_client").is_none());
        }

        // Different private IP (cloud metadata) must STILL be rejected even with trusted_origin!
        let mut ssrf_cfg = sbm_cn.clone();
        ssrf_cfg["route"]["rule_set"][0]["url"] = Value::from("http://169.254.169.254/latest/meta-data/");
        let ssrf_err = analyze_config_bytes_with_trusted_origin(
            &serde_json::to_vec(&ssrf_cfg).unwrap(),
            false,
            Some(lan_origin),
        )
        .unwrap_err();
        assert_eq!(ssrf_err.code, ErrorCode::UrlSsrfBlocked);

        // An http_client using a detoured (proxied) DNS resolver must still be blocked.
        let mut proxied_dns_cfg = sbm_cn;
        proxied_dns_cfg["http_clients"][0]["domain_resolver"] = Value::from("dns-remote");
        let blocked = analyze_config_bytes_with_trusted_origin(
            &serde_json::to_vec(&proxied_dns_cfg).unwrap(),
            false,
            Some(lan_origin),
        )
        .unwrap();
        assert!(!blocked.can_activate());
    }

    #[test]
    fn tun_materialization_omits_ipv6_when_host_has_no_ipv6_default_route() {
        // 1. IPv4-only TUN profile does NOT get fd00::1/126 injected when enable_tun_ipv6 = false.
        let ipv4_only = analyze_config_bytes(
            include_bytes!("../../../tests/fixtures/valid_minimal.json"),
            false,
        )
        .unwrap();
        let mat_v4 = materialize_runtime_config(
            &ipv4_only,
            &RuntimeMaterializePlan {
                rule_local_paths: BTreeMap::new(),
                cache_db_path: "cache.db".into(),
                clash_api_port: 19097,
                clash_api_secret: "secret".into(),
                preferred_node: None,
                tun_interface_override: None,
                proxy_mode: ProxyMode::Tun,
                routing_mode: LocalProxyRoutingMode::Rule,
                ip_routing: Default::default(),
                app_routing: Default::default(),
                local_proxy_port: 3067,
                enable_tun_ipv6: false,
                tun_route_excludes: Vec::new(),
                test_no_tun: false,
            },
        )
        .unwrap();
        let parsed_v4: Value = serde_json::from_str(&mat_v4.json_text).unwrap();
        assert_eq!(parsed_v4["inbounds"][0]["address"], serde_json::json!(["172.27.88.1/30"]));
        assert_eq!(
            parsed_v4["inbounds"][0]["route_exclude_address"],
            serde_json::json!(["172.27.88.0/30"])
        );
        assert!(mat_v4
            .stripped_fields
            .iter()
            .any(|f| f.contains(TUN_IPV6_SKIPPED_NO_HOST_ROUTE_TAG)));

        // 2. Dual-stack TUN profile has IPv6 addresses & IPv6 route excludes stripped while IPv4 stays intact.
        let mut dual: Value =
            serde_json::from_str(include_str!("../../../tests/fixtures/valid_minimal.json")).unwrap();
        dual["inbounds"][0]["address"] = serde_json::json!(["172.19.0.1/30", "fd00::1/126"]);
        dual["inbounds"][0]["route_exclude_address"] =
            serde_json::json!(["192.0.2.0/24", "fd00::/126"]);
        let analyzed_dual = analyze_config_bytes(dual.to_string().as_bytes(), false).unwrap();
        let mat_dual = materialize_runtime_config(
            &analyzed_dual,
            &RuntimeMaterializePlan {
                rule_local_paths: BTreeMap::new(),
                cache_db_path: "cache.db".into(),
                clash_api_port: 19097,
                clash_api_secret: "secret".into(),
                preferred_node: None,
                tun_interface_override: None,
                proxy_mode: ProxyMode::Tun,
                routing_mode: LocalProxyRoutingMode::Rule,
                ip_routing: Default::default(),
                app_routing: Default::default(),
                local_proxy_port: 3067,
                enable_tun_ipv6: false,
                tun_route_excludes: Vec::new(),
                test_no_tun: false,
            },
        )
        .unwrap();
        let parsed_dual: Value = serde_json::from_str(&mat_dual.json_text).unwrap();
        assert_eq!(
            parsed_dual["inbounds"][0]["address"],
            serde_json::json!(["172.19.0.1/30"])
        );
        let excludes = parsed_dual["inbounds"][0]["route_exclude_address"]
            .as_array()
            .unwrap();
        assert!(excludes.iter().any(|e| e == "192.0.2.0/24"));
        assert!(excludes.iter().any(|e| e == "172.19.0.0/30"));
        assert!(!excludes.iter().any(|e| e.as_str().is_some_and(|s| s.contains(':'))));

        // 3. Synthesized TUN (from a mixed-only config) stays IPv4-only when enable_tun_ipv6 = false.
        let mixed = br#"{
          "inbounds": [{"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 7890}],
          "outbounds": [
            {"type": "selector", "tag": "pick", "outbounds": ["n1"], "default": "n1"},
            {"type": "vless", "tag": "n1", "server": "192.0.2.1", "server_port": 443, "uuid": "00000000-0000-4000-8000-000000000001"},
            {"type": "direct", "tag": "direct"}
          ],
          "route": {"rules": [{"action": "sniff"}], "final": "pick"}
        }"#;
        let analyzed_mixed = analyze_config_bytes(mixed, false).unwrap();
        let mat_synth = materialize_runtime_config(
            &analyzed_mixed,
            &RuntimeMaterializePlan {
                rule_local_paths: BTreeMap::new(),
                cache_db_path: "cache.db".into(),
                clash_api_port: 19097,
                clash_api_secret: "secret".into(),
                preferred_node: None,
                tun_interface_override: None,
                proxy_mode: ProxyMode::Tun,
                routing_mode: LocalProxyRoutingMode::Rule,
                ip_routing: Default::default(),
                app_routing: Default::default(),
                local_proxy_port: 3067,
                enable_tun_ipv6: false,
                tun_route_excludes: Vec::new(),
                test_no_tun: false,
            },
        )
        .unwrap();
        let parsed_synth: Value = serde_json::from_str(&mat_synth.json_text).unwrap();
        assert_eq!(
            parsed_synth["inbounds"][0]["address"],
            serde_json::json!(["172.19.0.1/30"])
        );
        assert_eq!(
            parsed_synth["inbounds"][0]["route_exclude_address"],
            serde_json::json!(["172.19.0.0/30"])
        );

        // 4. Safety guard: a custom IPv6-only TUN without any IPv4 address is left untouched.
        let mut v6_only = dual;
        v6_only["inbounds"][0]["address"] = serde_json::json!(["fd00::1/126"]);
        v6_only["inbounds"][0].as_object_mut().unwrap().remove("route_exclude_address");
        let analyzed_v6_only = analyze_config_bytes(v6_only.to_string().as_bytes(), false).unwrap();
        let mat_v6_only = materialize_runtime_config(
            &analyzed_v6_only,
            &RuntimeMaterializePlan {
                rule_local_paths: BTreeMap::new(),
                cache_db_path: "cache.db".into(),
                clash_api_port: 19097,
                clash_api_secret: "secret".into(),
                preferred_node: None,
                tun_interface_override: None,
                proxy_mode: ProxyMode::Tun,
                routing_mode: LocalProxyRoutingMode::Rule,
                ip_routing: Default::default(),
                app_routing: Default::default(),
                local_proxy_port: 3067,
                enable_tun_ipv6: false,
                tun_route_excludes: Vec::new(),
                test_no_tun: false,
            },
        )
        .unwrap();
        let parsed_v6_only: Value = serde_json::from_str(&mat_v6_only.json_text).unwrap();
        assert_eq!(
            parsed_v6_only["inbounds"][0]["address"],
            serde_json::json!(["fd00::1/126"])
        );
    }

    #[test]
    fn tun_materialization_excludes_host_lan_subnets_unless_overridden_by_proxy_ip_rule() {
        let base = analyze_config_bytes(
            include_bytes!("../../../tests/fixtures/valid_minimal.json"),
            false,
        )
        .unwrap();

        // 1. Adds host LAN subnets, collapses subsets, drops IPv6 ULA on IPv4-only TUN,
        //    and respects user Direct rules.
        let mat = materialize_runtime_config(
            &base,
            &RuntimeMaterializePlan {
                rule_local_paths: BTreeMap::new(),
                cache_db_path: "cache.db".into(),
                clash_api_port: 19097,
                clash_api_secret: "secret".into(),
                preferred_node: None,
                tun_interface_override: None,
                proxy_mode: ProxyMode::Tun,
                routing_mode: LocalProxyRoutingMode::Rule,
                ip_routing: chengliu_contract::IpRouting {
                    rules: vec![chengliu_contract::IpRule {
                        cidr: "192.168.1.50/32".into(),
                        target: chengliu_contract::IpTarget::Direct,
                    }],
                    fallback: None,
                },
                app_routing: Default::default(),
                local_proxy_port: 3067,
                enable_tun_ipv6: false,
                tun_route_excludes: vec![
                    "192.168.1.0/24".into(),
                    "192.168.1.128/25".into(),
                    "192.168.239.0/24".into(),
                    "fd12:3456:789a::/48".into(),
                ],
                test_no_tun: false,
            },
        )
        .unwrap();
        let parsed: Value = serde_json::from_str(&mat.json_text).unwrap();
        let excludes = parsed["inbounds"][0]["route_exclude_address"]
            .as_array()
            .unwrap();
        assert_eq!(
            excludes,
            &vec![
                Value::from("172.27.88.0/30"),
                Value::from("192.168.1.0/24"),
                Value::from("192.168.239.0/24"),
            ]
        );

        // 2. If user explicitly proxies an IP inside 192.168.1.0/24, do NOT exclude that subnet.
        let mat_proxied = materialize_runtime_config(
            &base,
            &RuntimeMaterializePlan {
                rule_local_paths: BTreeMap::new(),
                cache_db_path: "cache.db".into(),
                clash_api_port: 19097,
                clash_api_secret: "secret".into(),
                preferred_node: None,
                tun_interface_override: None,
                proxy_mode: ProxyMode::Tun,
                routing_mode: LocalProxyRoutingMode::Rule,
                ip_routing: chengliu_contract::IpRouting {
                    rules: vec![chengliu_contract::IpRule {
                        cidr: "192.168.1.50".into(),
                        target: chengliu_contract::IpTarget::Proxy,
                    }],
                    fallback: None,
                },
                app_routing: Default::default(),
                local_proxy_port: 3067,
                enable_tun_ipv6: false,
                tun_route_excludes: vec![
                    "192.168.1.0/24".into(),
                    "192.168.239.0/24".into(),
                ],
                test_no_tun: false,
            },
        )
        .unwrap();
        let parsed_proxied: Value = serde_json::from_str(&mat_proxied.json_text).unwrap();
        let proxied_excludes = parsed_proxied["inbounds"][0]["route_exclude_address"]
            .as_array()
            .unwrap();
        assert!(!proxied_excludes.iter().any(|e| e == "192.168.1.0/24"));
        assert!(proxied_excludes.iter().any(|e| e == "192.168.239.0/24"));
    }

    #[test]
    fn tun_materialization_converges_ipv4_dns_sets_bootstrap_resolver_and_avoids_host_tun_subnet_collision() {
        let cfg = br#"{
          "dns": {
            "servers": [
              {"tag": "dns-remote", "type": "https", "server": "1.1.1.1", "detour": "pick"},
              {"tag": "dns-direct", "type": "udp", "server": "223.5.5.5"}
            ],
            "final": "dns-remote",
            "strategy": "prefer_ipv4"
          },
          "inbounds": [{"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 7890}],
          "outbounds": [
            {"type": "selector", "tag": "pick", "outbounds": ["n1"], "default": "n1"},
            {"type": "vless", "tag": "n1", "server": "node.example.com", "server_port": 443, "uuid": "00000000-0000-4000-8000-000000000001"},
            {"type": "direct", "tag": "direct"}
          ],
          "route": {"rules": [{"action": "sniff"}], "final": "pick"}
        }"#;
        let analyzed = analyze_config_bytes(cfg, false).unwrap();
        let mat = materialize_runtime_config(
            &analyzed,
            &RuntimeMaterializePlan {
                rule_local_paths: BTreeMap::new(),
                cache_db_path: "cache.db".into(),
                clash_api_port: 19098,
                clash_api_secret: "secret".into(),
                preferred_node: None,
                tun_interface_override: None,
                proxy_mode: ProxyMode::Tun,
                routing_mode: LocalProxyRoutingMode::Rule,
                ip_routing: Default::default(),
                app_routing: Default::default(),
                local_proxy_port: 3067,
                enable_tun_ipv6: false,
                // Simulate Hyper-V / WSL2 vEthernet owning 172.19.0.0/20!
                tun_route_excludes: vec!["172.19.0.0/20".into(), "192.168.1.0/24".into()],
                test_no_tun: false,
            },
        )
        .unwrap();
        let parsed: Value = serde_json::from_str(&mat.json_text).unwrap();
        // Synthesized TUN avoids colliding with 172.19.0.0/20.
        assert_eq!(
            parsed["inbounds"][0]["address"],
            serde_json::json!(["172.19.254.1/30"])
        );
        // IPv4-only TUN converges dns.strategy from prefer_ipv4 -> ipv4_only.
        assert_eq!(parsed["dns"]["strategy"], "ipv4_only");
        // Missing route.default_domain_resolver is wired to direct DNS server.
        assert_eq!(parsed["route"]["default_domain_resolver"], "dns-direct");

        // When a profile explicitly pins 172.19.0.1/30 and host has 172.19.0.0/20,
        // the overlapping host supernet must not be added to route_exclude_address.
        let mut explicit_tun: Value = serde_json::from_slice(cfg).unwrap();
        explicit_tun["inbounds"] = serde_json::json!([{
            "type": "tun",
            "tag": "tun-in",
            "address": ["172.19.0.1/30"],
            "auto_route": true,
            "strict_route": true
        }]);
        let analyzed_explicit =
            analyze_config_bytes(explicit_tun.to_string().as_bytes(), false).unwrap();
        let mat_explicit = materialize_runtime_config(
            &analyzed_explicit,
            &RuntimeMaterializePlan {
                rule_local_paths: BTreeMap::new(),
                cache_db_path: "cache.db".into(),
                clash_api_port: 19098,
                clash_api_secret: "secret".into(),
                preferred_node: None,
                tun_interface_override: None,
                proxy_mode: ProxyMode::Tun,
                routing_mode: LocalProxyRoutingMode::Rule,
                ip_routing: Default::default(),
                app_routing: Default::default(),
                local_proxy_port: 3067,
                enable_tun_ipv6: false,
                tun_route_excludes: vec!["172.19.0.0/20".into(), "192.168.1.0/24".into()],
                test_no_tun: false,
            },
        )
        .unwrap();
        let parsed_explicit: Value = serde_json::from_str(&mat_explicit.json_text).unwrap();
        let excludes = parsed_explicit["inbounds"][0]["route_exclude_address"]
            .as_array()
            .unwrap();
        assert!(!excludes.iter().any(|e| e == "172.19.0.0/20"));
        assert!(excludes.iter().any(|e| e == "192.168.1.0/24"));
    }
}
