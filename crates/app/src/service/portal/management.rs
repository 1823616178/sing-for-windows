use super::*;
use serde_json::{json, Value};

#[derive(Deserialize)]
struct Link {
    active: bool,
    sub_url: Option<String>,
    expires_ts: Option<i64>,
    access_count: Option<u64>,
    max_access_count: Option<u64>,
    generation_count: Option<u64>,
}

fn subscription_url(raw: &str, origin: &str) -> Result<Url, AppError> {
    let url = Url::parse(raw).map_err(|_| invalid_response())?;
    let token = url
        .path()
        .strip_prefix("/api/v1/portal/sub/")
        .ok_or_else(invalid_response)?;
    if url.origin().ascii_serialization() != origin
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || !(32..=128).contains(&token.len())
        || !token
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
    {
        return Err(invalid_response());
    }
    Ok(url)
}

#[derive(Serialize, Deserialize)]
pub struct DnsWhitelist {
    pub revision: String,
    pub domains: Vec<String>,
    pub ip_cidrs: Vec<String>,
}

impl AppService {
    pub async fn portal_dns_whitelist(
        &self,
        id: &str,
        revision: Option<String>,
        domains: Vec<String>,
        ip_cidrs: Vec<String>,
    ) -> Result<DnsWhitelist, AppError> {
        let (portal, session, _) = self.portal_context(id).await?;
        let url = portal.endpoint("dns-whitelist");
        let request = match revision {
            None if domains.is_empty() && ip_cidrs.is_empty() => portal.client.get(url),
            None => return Err(error("请先读取云端白名单")),
            Some(revision) => {
                if revision.parse::<u64>().is_err()
                    || domains.len() > 512
                    || ip_cidrs.len() > 512
                    || domains.iter().any(|s| s.len() > 1024)
                    || ip_cidrs.iter().any(|s| s.len() > 64)
                {
                    return Err(error("白名单格式无效，域名和 IP 各最多 512 条"));
                }
                portal.client.put(url).json(&DnsWhitelist {
                    revision,
                    domains,
                    ip_cidrs,
                })
            }
        };
        let response = request
            .bearer_auth(&session.access_token)
            .header("Accept", "application/json")
            .send()
            .await
            .map_err(network)?;
        match response.status() {
            StatusCode::CONFLICT => {
                return Err(AppError::new(
                    ErrorCode::RevisionConflict,
                    ErrorStage::Import,
                    "其他设备已修改白名单，请重新读取后再保存",
                ))
            }
            StatusCode::NOT_FOUND => {
                return Err(error("当前服务器尚不支持个人直连白名单，请先升级后台"))
            }
            StatusCode::BAD_REQUEST => {
                return Err(error(
                    "请检查域名、IP 或网段格式，域名无需协议、通配符和路径",
                ))
            }
            _ => {}
        }
        let raw = portal.read(&session, response).await?;
        let list: DnsWhitelist = serde_json::from_slice(&raw).map_err(|_| invalid_response())?;
        if list.revision.parse::<u64>().is_err()
            || list.domains.len() > 512
            || list.ip_cidrs.len() > 512
        {
            return Err(invalid_response());
        }
        self.ensure_portal_login(&self.inner.lock().unwrap(), id)?;
        Ok(list)
    }

    pub async fn portal_health(&self, base: &str) -> Result<Value, AppError> {
        let portal = Portal::new(base)?;
        let probe = |path: &str| {
            portal
                .client
                .get(format!("{}{path}", portal.origin))
                .timeout(std::time::Duration::from_secs(5))
        };
        let (health, ready) = tokio::join!(
            read_json(probe("/healthz"), false),
            read_json(probe("/readyz"), false)
        );
        let ok = |r: Result<Vec<u8>, AppError>| {
            r.ok()
                .and_then(|bytes| serde_json::from_slice::<account::Ack>(&bytes).ok())
                .is_some_and(|a| a.ok)
        };
        portal.check_status().await?;
        Ok(json!({"health":ok(health),"ready":ok(ready)}))
    }

    pub async fn portal_profile(&self, id: &str, display: &str) -> Result<account::Ack, AppError> {
        if display.trim().chars().count() > 64 {
            return Err(error("昵称最多 64 个字"));
        }
        let (portal, session, _) = self.portal_context(id).await?;
        let req = portal
            .client
            .put(portal.endpoint("profile"))
            .bearer_auth(&session.access_token)
            .json(&json!({"display_name":display.trim()}));
        let bytes = portal.request(&session, req).await?;
        ack(&bytes)
    }

    pub async fn portal_password(
        &self,
        id: &str,
        old: &str,
        new: &str,
    ) -> Result<account::Ack, AppError> {
        if old.is_empty()
            || new.chars().count() < 9
            || new.len() > 72
            || new.contains(['\0', '\n', '\r'])
        {
            return Err(error(
                "请输入原密码；新密码需至少 9 位，且不超过 72 字节（中文约 24 个字）",
            ));
        }
        let (portal, session, _) = self.portal_context(id).await?;
        let response = portal
            .client
            .put(portal.endpoint("password"))
            .bearer_auth(&session.access_token)
            .json(&json!({"old_password":old,"new_password":new}))
            .send()
            .await
            .map_err(network)?;
        // The password endpoint also uses 401 for an incorrect current password.
        if response.status() == StatusCode::UNAUTHORIZED {
            portal.get::<Value>(&session, "me").await?;
            return Err(error("原密码不正确，请重新输入"));
        }
        let result = ack(&portal.read(&session, response).await?)?;
        let _auth = self.portal_auth.lock().await;
        self.clear_portal_account(id, &session).await?;
        Ok(result)
    }

    pub async fn portal_link(
        &self,
        id: &str,
        operation: &str,
        days: u32,
        max_access: Option<u32>,
        routing: Option<String>,
    ) -> Result<Value, AppError> {
        let (portal, session, _) = self.portal_context(id).await?;
        let url = portal.endpoint("config-link");
        let req = match operation {
            "status" | "copy" => portal.client.get(url),
            "revoke" => portal.client.delete(url),
            "create"
                if (1..=365).contains(&days)
                    && max_access.is_none_or(|v| (1..=100000).contains(&v)) =>
            {
                let routing = normalize_routing(routing)?;
                let mut body = json!({
                    "format": "windows-tun",
                    "protocols": ["tuic", "vless", "hysteria2"],
                    "ttl_seconds": days * 86400,
                    "max_access_count": max_access,
                });
                if let Some(mode) = routing {
                    body["routing"] = json!(mode);
                }
                portal.client.post(url).json(&body)
            }
            _ => return Err(error("请检查订阅链接的有效期（1–365 天）与最大访问次数")),
        };
        // Only update an imported subscription if its encrypted source exactly
        // matches this account's old URL. Never infer ownership from the host.
        let origin = Url::parse(&portal.origin).map_err(|_| invalid_response())?;
        let has_subscriptions = operation == "create"
            && self.inner.lock().unwrap().index.profiles.iter().any(|p| {
                p.source_kind == ProfileSourceKind::RemoteUrl
                    && p.source_host.as_deref() == origin.host_str()
            });
        let old_subscription = if has_subscriptions {
            let current: Link = portal.get(&session, "config-link").await?;
            current
                .sub_url
                .as_deref()
                .map(|raw| subscription_url(raw, &portal.origin))
                .transpose()?
        } else {
            None
        };
        let response = req
            .bearer_auth(&session.access_token)
            .send()
            .await
            .map_err(network)?;
        if response.status() == StatusCode::SERVICE_UNAVAILABLE {
            return Err(error("服务器暂未开启订阅链接功能，请联系管理员"));
        }
        let link: Link = serde_json::from_slice(&portal.read(&session, response).await?)
            .map_err(|_| invalid_response())?;
        if (operation == "create" && !link.active) || (operation == "revoke" && link.active) {
            return Err(invalid_response());
        }
        let mut out = json!({"active":link.active,"expires_ts":link.expires_ts,"access_count":link.access_count,"max_access_count":link.max_access_count,"generation_count":link.generation_count});
        if let Some(previous) = old_subscription {
            let next = subscription_url(
                link.sub_url.as_deref().ok_or_else(invalid_response)?,
                &portal.origin,
            )?;
            let inner = self.inner.lock().unwrap();
            self.ensure_portal_login(&inner, id)?;
            let mut updated = 0;
            for p in inner.index.profiles.iter().filter(|p| {
                p.source_kind == ProfileSourceKind::RemoteUrl
                    && p.source_host.as_deref() == origin.host_str()
            }) {
                if self.store.read_source_url(&p.id)?.as_deref() == Some(previous.as_str()) {
                    self.store.write_source_url(&p.id, next.as_str())?;
                    updated += 1;
                }
            }
            out["updated_subscriptions"] = json!(updated);
        }
        // Return the secret only on explicit copy, never in a snapshot or diagnostics.
        if operation == "copy" {
            if !link.active {
                return Err(error("订阅链接已失效，请刷新后再试"));
            }
            let raw = link.sub_url.ok_or_else(invalid_response)?;
            let url = subscription_url(&raw, &portal.origin)?;
            out["sub_url"] = json!(url.as_str());
        }
        Ok(out)
    }

    pub async fn portal_statistics(&self, id: &str, days: u32) -> Result<Value, AppError> {
        if !matches!(days, 7 | 30) {
            return Err(error("只支持查看最近 7 天或 30 天的统计"));
        }
        let (portal, session, _) = self.portal_context(id).await?;
        let now = Utc::now().timestamp();
        let from = (now + 28800).div_euclid(86400) * 86400 - 28800 - (i64::from(days) - 1) * 86400;
        let response = portal
            .client
            .get(portal.endpoint("statistics"))
            .query(&[("from", from), ("to", now + 1)])
            .bearer_auth(&session.access_token)
            .send()
            .await
            .map_err(network)?;
        if response.status() != StatusCode::NOT_FOUND {
            let body: Value = serde_json::from_slice(&portal.read(&session, response).await?)
                .map_err(|_| invalid_response())?;
            if let Some(current) = metrics(&body["summary"])
                .or_else(|| metrics(&body["current"]))
                .or_else(|| metrics(&body))
                .or_else(|| hourly_metrics(&body["hours"]))
            {
                let start = body["effective_from"]
                    .as_i64()
                    .or_else(|| body["from"].as_i64());
                let previous = metrics(&body["previous"])
                    .or_else(|| decimal(&body["previous"]).map(|total| json!({"total":total})));
                return Ok(json!({
                    "current": current, "previous": previous, "source":"statistics",
                    "effective_from": start, "delayed": body["delayed"] == true,
                    "partial": body["truncated"] == true || start.is_some_and(|v| v > from)
                }));
            }
        }
        // Older centers expose only the documented traffic summary.
        let h = self.portal_traffic(id, days).await?;
        Ok(json!({
            "current": {
                "up": h.summary.up, "down": h.summary.down,
                "conns": h.summary.conns.and_then(|n|decimal(&Value::String(n)))
            },
            "source":"traffic", "partial":h.effective_from > from
        }))
    }
}

pub(super) fn ack(bytes: &[u8]) -> Result<account::Ack, AppError> {
    serde_json::from_slice::<account::Ack>(bytes)
        .ok()
        .filter(|a| a.ok)
        .ok_or_else(invalid_response)
}

fn decimal(field: &Value) -> Option<String> {
    let s = field
        .as_str()
        .map(str::to_owned)
        .or_else(|| field.as_u64().map(|n| n.to_string()))?;
    (!s.is_empty() && s.len() <= 65 && s.bytes().all(|b| b.is_ascii_digit())).then_some(s)
}

fn metrics(v: &Value) -> Option<Value> {
    let count = |key: &str, alias: &str| decimal(v.get(key).or_else(|| v.get(alias))?);
    Some(
        json!({"up":count("up","up_bytes")?,"down":count("down","down_bytes")?,"conns":count("conns","connections")}),
    )
}

fn hourly_metrics(hours: &Value) -> Option<Value> {
    // Sum decimal counters as integers, never via floating point. Missing
    // connection counts must not appear as a partial sum.
    let mut up = 0u128;
    let mut down = 0u128;
    let mut conns = Some(0u128);
    for hour in hours.as_array()? {
        let number = |key: &str| decimal(&hour[key])?.parse::<u128>().ok();
        up = up.checked_add(number("up")?)?;
        down = down.checked_add(number("down")?)?;
        conns = conns.and_then(|n| n.checked_add(number("conns")?));
    }
    Some(
        json!({"up": up.to_string(), "down": down.to_string(), "conns": conns.map(|n|n.to_string())}),
    )
}
