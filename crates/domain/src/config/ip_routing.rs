use super::materialize::is_leading_infra_route_rule;
use chengliu_contract::{AppError, ErrorCode, ErrorStage, IpRouting, IpRule, IpTarget};
use ipnet::IpNet;
use serde_json::{json, Map, Value};
use std::{collections::HashSet, net::IpAddr};

fn invalid(message: &str) -> AppError {
    AppError::new(ErrorCode::ValidationFailed, ErrorStage::Validate, message)
        .with_field("ip_routing")
}

/// Validate both when saving preferences and at the helper trust boundary.
pub fn normalize_ip_routing(input: &IpRouting) -> Result<IpRouting, AppError> {
    if input.rules.len() > 1024 {
        return Err(invalid("最多可添加 1024 条 IP 分流规则"));
    }
    if input.rules.is_empty() && input.fallback.is_some() {
        return Err(invalid("请先添加 IP 规则，或将其余流量设为跟随配置"));
    }
    let mut seen = HashSet::new();
    let mut rules = Vec::with_capacity(input.rules.len());
    for (i, rule) in input.rules.iter().enumerate() {
        let text = rule.cidr.trim();
        let net = text
            .parse::<IpNet>()
            .ok()
            .or_else(|| text.parse::<IpAddr>().ok().map(IpNet::from))
            .filter(|net| net.trunc() == *net)
            .ok_or_else(|| {
                invalid(&format!(
                    "第 {} 条规则需要有效的 IP 或 CIDR 网段起始地址",
                    i + 1
                ))
            })?;
        if !seen.insert(net) {
            return Err(invalid(&format!("第 {} 条 IP 分流规则重复", i + 1)));
        }
        rules.push(IpRule {
            cidr: net.to_string(),
            target: rule.target,
        });
    }
    Ok(IpRouting {
        rules,
        fallback: input.fallback,
    })
}

// Reuse an actual direct outbound, never infer its type from its name.
fn direct_tag(outbounds: &mut Vec<Value>) -> String {
    if let Some(tag) = outbounds
        .iter()
        .find(|o| o["type"] == "direct" && o.get("detour").is_none())
        .and_then(|o| o["tag"].as_str())
    {
        return tag.to_owned();
    }
    let mut tag = "chengliu-direct".to_owned();
    while outbounds.iter().any(|o| o["tag"] == tag) {
        tag.push('_');
    }
    outbounds.push(json!({"type":"direct", "tag":tag}));
    tag
}

pub(super) fn apply(
    root: &mut Map<String, Value>,
    selector: &str,
    settings: &IpRouting,
) -> Result<(), AppError> {
    let settings = normalize_ip_routing(settings)?;
    if settings.rules.is_empty() {
        return Ok(());
    }
    let needs_direct = settings.fallback == Some(IpTarget::Direct)
        || settings.rules.iter().any(|r| r.target == IpTarget::Direct);
    let direct = if needs_direct {
        direct_tag(
            root.get_mut("outbounds")
                .and_then(Value::as_array_mut)
                .ok_or_else(|| invalid("当前配置缺少出站列表"))?,
        )
    } else {
        String::new()
    };
    let outbound = |target| match target {
        IpTarget::Proxy => selector,
        IpTarget::Direct => direct.as_str(),
    };
    let route = root
        .entry("route")
        .or_insert_with(|| json!({}))
        .as_object_mut()
        .ok_or_else(|| invalid("当前配置的路由格式不正确"))?;
    if let Some(target) = settings.fallback {
        route.insert("final".into(), json!(outbound(target)));
    }
    let rules = route
        .entry("rules")
        .or_insert_with(|| json!([]))
        .as_array_mut()
        .ok_or_else(|| invalid("当前配置的路由规则格式不正确"))?;
    let index = rules
        .iter()
        .take_while(|r| is_leading_infra_route_rule(r))
        .count();
    // An explicit whitelist must not fall through to broad subscription rules
    // before reaching route.final. Only the in-memory runtime copy changes.
    if settings.fallback.is_some() {
        rules.truncate(index);
    }
    rules.splice(
        index..index,
        settings
            .rules
            .iter()
            .map(|r| json!({"ip_cidr":[r.cidr], "outbound":outbound(r.target)})),
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use chengliu_contract::IpTarget::{Direct, Proxy};

    fn settings(fallback: Option<IpTarget>) -> IpRouting {
        IpRouting {
            rules: vec![
                IpRule {
                    cidr: "203.0.113.10".into(),
                    target: Direct,
                },
                IpRule {
                    cidr: "203.0.113.0/24".into(),
                    target: Proxy,
                },
                IpRule {
                    cidr: "2001:0db8::/32".into(),
                    target: Direct,
                },
            ],
            fallback,
        }
    }

    #[test]
    fn invalid_or_ambiguous_networks_are_rejected() {
        for text in [
            "example.com",
            "127.1",
            "1.2.3.4/33",
            "1.2.3.4/24",
            "::1/64",
            "203.0.113.10/32",
        ] {
            let mut input = settings(None);
            input.rules[1].cidr = text.into();
            assert!(normalize_ip_routing(&input).is_err(), "{text}");
        }
        assert!(normalize_ip_routing(&IpRouting {
            rules: vec![],
            fallback: Some(Proxy)
        })
        .is_err());
        let mut input = settings(None);
        input.rules[1].cidr = "::1".into();
        assert_eq!(
            normalize_ip_routing(&input).unwrap().rules[1].cidr,
            "::1/128"
        );
    }

    #[test]
    fn preserve_infrastructure_and_apply_first_match_before_profile_routes() {
        let original = json!({
            "outbounds":[{"type":"direct","tag":"本地"},{"type":"selector","tag":"节点"}],
            "route":{"rules":[
                {"action":"sniff"}, {"protocol":"dns","action":"hijack-dns"},
                {"ip_is_private":true,"outbound":"本地"},
                {"ip_cidr":["0.0.0.0/0"],"action":"reject"}
            ],"final":"other"}
        });
        for (fallback, expected) in [
            (None, "other"),
            (Some(Direct), "本地"),
            (Some(Proxy), "节点"),
        ] {
            let mut root = original.clone();
            apply(root.as_object_mut().unwrap(), "节点", &settings(fallback)).unwrap();
            let rules = root["route"]["rules"].as_array().unwrap();
            assert_eq!(
                &rules[..3],
                &original["route"]["rules"].as_array().unwrap()[..3]
            );
            assert_eq!(
                rules[3],
                json!({"ip_cidr":["203.0.113.10/32"],"outbound":"本地"})
            );
            assert_eq!(
                rules[4],
                json!({"ip_cidr":["203.0.113.0/24"],"outbound":"节点"})
            );
            assert_eq!(rules[5]["ip_cidr"][0], "2001:db8::/32");
            assert_eq!(root["route"]["final"], expected);
            assert_eq!(root["outbounds"], original["outbounds"]);
            if fallback.is_none() {
                assert_eq!(rules[6], original["route"]["rules"][3]);
            } else {
                assert_eq!(rules.len(), 6);
            }
        }
    }

    #[test]
    fn direct_outbound_cannot_collide_with_an_existing_tag() {
        let mut root = json!({"outbounds":[{"type":"selector","tag":"chengliu-direct"}]});
        apply(
            root.as_object_mut().unwrap(),
            "chengliu-direct",
            &settings(Some(Direct)),
        )
        .unwrap();
        assert_eq!(
            root["outbounds"][1],
            json!({"type":"direct","tag":"chengliu-direct_"})
        );
        assert_eq!(root["route"]["final"], "chengliu-direct_");
        assert_eq!(root["route"]["rules"][1]["outbound"], "chengliu-direct");
    }
}
