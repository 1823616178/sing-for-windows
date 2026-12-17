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

impl AppService {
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
            return Err(error("昵称最多 64 个字符"));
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
                "填写原密码，新密码至少 9 个字符，最多 72 个 UTF-8 字节",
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
        let mut inner = self.inner.lock().unwrap();
        let mut cleared_ids = Vec::new();
        for profile in &inner.index.profiles {
            if profile.source_kind != ProfileSourceKind::SbmPortal {
                continue;
            }
            let Ok(mut saved) = self.store.read_portal_session::<Session>(&profile.id) else {
                continue;
            };
            if saved.origin == session.origin && saved.user_name == session.user_name {
                saved.access_token.clear();
                saved.expires_ts = 0;
                self.store.write_portal_session(&profile.id, &saved)?;
                cleared_ids.push(profile.id.clone());
            }
        }
        let same = |s: &Option<SourceSecret>, target: &Option<String>| {
            matches!(s, Some(SourceSecret::Portal(p)) if p.origin == session.origin && p.user_name == session.user_name)
                || target.as_ref().is_some_and(|tid| cleared_ids.contains(tid))
        };
        inner
            .previews
            .retain(|_, p| !same(&p.source_secret, &p.target_profile_id));
        inner
            .staged
            .retain(|_, p| !same(&p.source_secret, &p.target_profile_id));
        if inner
            .portal_profile_id
            .as_ref()
            .is_some_and(|id| cleared_ids.contains(id))
        {
            inner.portal_profile_id = None;
            drop(inner);
            self.emit_snapshot();
        }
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
            _ => return Err(error("请检查订阅有效期与访问次数")),
        };
        let response = req
            .bearer_auth(&session.access_token)
            .send()
            .await
            .map_err(network)?;
        if response.status() == StatusCode::SERVICE_UNAVAILABLE {
            return Err(error("订阅服务不可用，请检查中心是否已启用 FTP"));
        }
        let link: Link = serde_json::from_slice(&portal.read(&session, response).await?)
            .map_err(|_| invalid_response())?;
        if (operation == "create" && !link.active) || (operation == "revoke" && link.active) {
            return Err(invalid_response());
        }
        let mut out = json!({"active":link.active,"expires_ts":link.expires_ts,"access_count":link.access_count,"max_access_count":link.max_access_count,"generation_count":link.generation_count});
        // Return the secret only on explicit copy, never in a snapshot or diagnostics.
        if operation == "copy" {
            if !link.active {
                return Err(error("订阅链接已失效，请刷新"));
            }
            let raw = link.sub_url.ok_or_else(invalid_response)?;
            let url = Url::parse(&raw).map_err(|_| invalid_response())?;
            let token = url
                .path()
                .strip_prefix("/api/v1/portal/sub/")
                .ok_or_else(invalid_response)?;
            if url.origin().ascii_serialization() != portal.origin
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
            out["sub_url"] = json!(url.as_str());
        }
        Ok(out)
    }

    pub async fn portal_statistics(&self, id: &str, days: u32) -> Result<Value, AppError> {
        if !matches!(days, 7 | 30) {
            return Err(error("仅支持 7 天或 30 天"));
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
