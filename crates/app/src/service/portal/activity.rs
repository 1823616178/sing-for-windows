use super::*;
use serde_json::json;
use std::time::Duration;

#[derive(Deserialize, Serialize)]
struct Entry {
    action: String,
    ts: i64,
}

// Forward only the account activity fields. Never forward raw SSE or error bodies.
fn snapshot(raw: &[u8], live: bool) -> Result<String, AppError> {
    let rows: Vec<Entry> = serde_json::from_slice(raw).map_err(|_| invalid_response())?;
    if rows.len() > 30
        || rows.iter().any(|e| {
            !(0..=253402300799).contains(&e.ts)
                || e.action.is_empty()
                || e.action.len() > 48
                || !e
                    .action
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_')
        })
    {
        return Err(invalid_response());
    }
    Ok(json!({"live":live,"items":rows}).to_string())
}

impl AppService {
    pub async fn portal_activity(
        &self,
        id: &str,
        mut send: impl FnMut(String) -> bool,
    ) -> Result<(), AppError> {
        let (portal, session, _) = self.portal_context(id).await?;
        let response = portal
            .client
            .get(portal.endpoint("events"))
            .bearer_auth(&session.access_token)
            .header("Accept", "text/event-stream, application/json")
            .timeout(Duration::from_secs(310))
            .send();
        let mut response = tokio::time::timeout(DEFAULT_FETCH_TIMEOUT, response)
            .await
            .map_err(|_| error("获取账号记录超时，请重试").retryable(true))?
            .map_err(|e| network(e).retryable(true))?;
        if response.status() != StatusCode::OK
            || !response
                .headers()
                .get("content-type")
                .and_then(|v| v.to_str().ok())
                .is_some_and(|v| v.split(';').next() == Some("text/event-stream"))
        {
            let bytes = portal.read(&session, response).await?;
            send(snapshot(&bytes, false)?);
            return Ok(());
        }

        // This endpoint emits a single JSON data line per snapshot. A heartbeat
        // also checks that the Dart subscriber is still listening.
        let mut line = Vec::new();
        while let Some(chunk) = tokio::time::timeout(Duration::from_secs(20), response.chunk())
            .await
            .map_err(|_| error("账号记录连接超时").retryable(true))?
            .map_err(|e| network(e).retryable(true))?
        {
            for b in chunk {
                if b != b'\n' {
                    if line.len() >= 64 * 1024 {
                        return Err(invalid_response());
                    }
                    line.push(b);
                    continue;
                }
                if let Some(data) = line.strip_prefix(b"data:") {
                    if !send(snapshot(data, true)?) {
                        return Ok(());
                    }
                } else if line.starts_with(b":") && !send(String::new()) {
                    return Ok(());
                }
                line.clear();
            }
        }
        Ok(())
    }

    pub async fn portal_rotate(&self, id: &str, password: &str) -> Result<account::Ack, AppError> {
        if password.is_empty() || password.len() > 72 {
            return Err(error("请输入当前登录密码"));
        }
        let (portal, session, _) = self.portal_context(id).await?;
        let response = portal
            .client
            .post(portal.endpoint("rotate"))
            .bearer_auth(&session.access_token)
            .json(&json!({"password":password}))
            .send()
            .await
            .map_err(|_| error("未能确认密钥重置结果，请先查看账号记录与节点状态，避免重复操作"))?;
        match response.status() {
            StatusCode::FORBIDDEN => return Err(error("密码不正确或账号状态异常，请核对后重试")),
            StatusCode::CONFLICT => return Err(error("请等所有节点恢复正常可用后再重置密钥")),
            _ => (),
        }
        let result = management::ack(&portal.read(&session, response).await?)?;
        // Do not allow pre-rotation candidates for the same account to be published.
        let mut inner = self.inner.lock().unwrap();
        let same = |other: &Session| {
            other.origin == session.origin && other.user_name == session.user_name
        };
        let ids: Vec<_> = inner
            .index
            .profiles
            .iter()
            .filter(|p| {
                p.source_kind == ProfileSourceKind::SbmPortal
                    && self
                        .store
                        .read_portal_session::<Session>(&p.id)
                        .is_ok_and(|s| same(&s))
            })
            .map(|p| p.id.clone())
            .collect();
        let stale = |source: &Option<SourceSecret>, target: &Option<String>| {
            matches!(source, Some(SourceSecret::Portal(s)) if same(s))
                || target.as_ref().is_some_and(|t| ids.contains(t))
        };
        inner
            .previews
            .retain(|_, p| !stale(&p.source_secret, &p.target_profile_id));
        inner
            .staged
            .retain(|_, p| !stale(&p.source_secret, &p.target_profile_id));
        Ok(result)
    }
}
