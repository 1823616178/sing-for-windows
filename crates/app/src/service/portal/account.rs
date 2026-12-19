use super::*;
use serde_json::json;

const DAY: i64 = 86_400;
const RENEW_BEFORE: i64 = 7 * DAY;

#[derive(Deserialize, Serialize)]
pub struct Invitation {
    pub invite: String,
}

#[derive(Deserialize, Serialize)]
pub struct Registration {
    pub ok: bool,
    #[serde(default)]
    pub pending: bool,
}

#[derive(Deserialize, Serialize)]
pub struct Ack {
    pub ok: bool,
}

#[derive(Serialize)]
pub struct Logout {
    pub revoked: bool,
}

#[derive(Deserialize, Serialize)]
pub struct Device {
    pub id: String,
    pub current: bool,
    pub name: String,
    pub last: i64,
    pub expires: i64,
}

#[derive(Serialize)]
pub struct Devices {
    pub items: Vec<Device>,
}

#[derive(Deserialize, Serialize)]
pub struct Point {
    pub t: i64,
    pub up: String,
    pub down: String,
}

#[derive(Deserialize, Serialize)]
pub struct Totals {
    pub up: String,
    pub down: String,
    pub total: String,
    pub conns: Option<String>,
}

#[derive(Deserialize, Serialize)]
pub struct ServerUsage {
    pub server_name: String,
    pub up: String,
    pub down: String,
}

#[derive(Deserialize, Serialize)]
pub struct Traffic {
    pub effective_from: i64,
    pub effective_to: i64,
    pub points: Vec<Point>,
    pub summary: Totals,
    pub by_server: Vec<ServerUsage>,
}

impl Portal<'_> {
    pub(super) async fn get<T: serde::de::DeserializeOwned>(
        &self,
        session: &Session,
        path: &str,
    ) -> Result<T, AppError> {
        let bytes = self
            .request(
                session,
                self.client
                    .get(self.endpoint(path))
                    .bearer_auth(&session.access_token),
            )
            .await?;
        serde_json::from_slice(&bytes).map_err(|_| invalid_response())
    }

    async fn devices(&self, session: &Session) -> Result<Devices, AppError> {
        #[derive(Deserialize)]
        #[serde(untagged)]
        enum List {
            Bare(Vec<Device>),
            Wrapped { items: Vec<Device> },
        }
        let items = match self.get(session, "devices").await? {
            List::Bare(rows) | List::Wrapped { items: rows } => rows,
        };
        Ok(Devices { items })
    }
}

impl AppService {
    pub async fn portal_invitation(&self, base: &str) -> Result<Invitation, AppError> {
        let portal = Portal::new(base)?;
        let response = portal
            .client
            .get(portal.endpoint("invitation"))
            .header("Accept", "application/json")
            .header("Cache-Control", "no-store")
            .send()
            .await
            .map_err(network)?;
        match response.status() {
            StatusCode::FORBIDDEN => return Err(error("账号服务尚未开启，请联系管理员")),
            StatusCode::NOT_FOUND => return Err(error("暂无可用邀请码，请稍后再试或联系管理员")),
            _ => (),
        }
        let mut result: Invitation = serde_json::from_slice(&read_response(response, false).await?)
            .map_err(|_| invalid_response())?;
        result.invite = result.invite.trim().to_owned();
        if result.invite.is_empty() || result.invite.chars().count() > 128 {
            return Err(invalid_response());
        }
        Ok(result)
    }

    pub async fn portal_register(
        &self,
        base: &str,
        name: &str,
        password: &str,
        display_name: &str,
        invite: &str,
    ) -> Result<Registration, AppError> {
        let invite = invite.trim();
        if invite.is_empty() || invite.chars().count() > 128 {
            return Err(error("请输入 1–128 个字符的邀请码").with_field("invite"));
        }
        let portal = Portal::new(base)?;
        if password.chars().count() < 9
            || password.len() > 72
            || password.contains(['\0', '\n', '\r'])
        {
            return Err(error("密码至少 9 位，且不能超过 72 字节（中文约 24 个字）"));
        }
        portal.check_status().await?;
        let response = portal
            .client
            .post(portal.endpoint("register"))
            .json(&json!({
                "name": name.trim(), "password": password,
                "display_name": display_name.trim(), "invite": invite,
            }))
            .send()
            .await
            .map_err(network)?;
        match response.status() {
            StatusCode::FORBIDDEN => {
                return Err(
                    error("邀请码无效、已过期或已被使用，请重新获取后再提交").with_field("invite")
                )
            }
            StatusCode::CONFLICT => {
                return Err(error("该用户名已被使用或系统保留，请换一个用户名"))
            }
            StatusCode::BAD_REQUEST => return Err(error("请检查用户名、昵称、密码和邀请码格式")),
            StatusCode::PAYLOAD_TOO_LARGE => {
                return Err(error("服务器注册人数已达上限，请联系管理员"))
            }
            _ => (),
        }
        let result: Registration = serde_json::from_slice(&read_response(response, false).await?)
            .map_err(|_| invalid_response())?;
        if !result.ok {
            return Err(invalid_response());
        }
        Ok(result)
    }

    // A late 401 must never erase a newer login or token rotation.
    pub(super) fn forget_token(&self, id: &str, stale: &Session) -> Result<(), AppError> {
        let mut inner = self.inner.lock().unwrap();
        if !inner.index.profiles.iter().any(|p| p.id == id) {
            return Err(error("配置已被删除"));
        }
        let mut current: Session = self.store.read_portal_session(id)?;
        if current.access_token != stale.access_token {
            return Err(error("登录状态已变更，请重新同步"));
        }
        current.access_token.clear();
        current.expires_ts = 0;
        self.store.write_portal_session(id, &current)?;
        if inner.portal_profile_id.as_deref() == Some(id) {
            inner.portal_profile_id = None;
            drop(inner);
            self.emit_snapshot();
        }
        Ok(())
    }

    // A refresh immediately invalidates the old bearer. Only one reader at a time
    // may rotate it, and logout cannot race a DPAPI write.
    pub(super) async fn portal_context(
        &self,
        id: &str,
    ) -> Result<(Portal<'_>, Session, ProfileSummary), AppError> {
        let _auth = self.portal_auth.lock().await;
        let profile = self.saved_portal_profile(id)?;
        let mut session = self.login_for_profile(&self.inner.lock().unwrap(), id)?;
        let now = Utc::now().timestamp();
        if session.expires_ts <= now {
            self.forget_token(id, &session)?;
            return Err(expired());
        }
        let mut portal = Portal::new(&session.origin)?;
        portal.binding = Some((self, id.to_owned()));
        if session.expires_ts <= now + RENEW_BEFORE {
            let req = portal
                .client
                .post(portal.endpoint("token/refresh"))
                .bearer_auth(&session.access_token)
                .json(&json!({}));
            let result = portal.request(&session, req).await;
            match result {
                Ok(bytes) => {
                    let mut next = portal.decode_session(&session.user_name, &bytes)?;
                    next.server.clone_from(&session.server);
                    next.routing.clone_from(&session.routing);
                    let inner = self.inner.lock().unwrap();
                    let current = self.login_for_profile(&inner, id)?;
                    if current.access_token != session.access_token {
                        return Err(expired());
                    }
                    next.quota_blocked = current.quota_blocked;
                    next.account_block = current.account_block;
                    self.store.write_portal_session(id, &next)?;
                    session = next;
                }
                Err(e) if e.code == ErrorCode::PortalSessionExpired => return Err(e),
                // A transient refresh failure must not block use of a still-valid bearer.
                Err(_) => (),
            }
        }
        Ok((portal, session, profile))
    }

    // The caller holds portal_auth. Stop even an unrelated local proxy, but
    // only erase profiles owned by this identity at this particular origin.
    pub(super) async fn clear_portal_account(
        &self,
        id: &str,
        session: &Session,
    ) -> Result<(), AppError> {
        let operation = {
            let inner = self.inner.lock().unwrap();
            if inner.portal_profile_id.as_deref() != Some(id) {
                return Err(expired());
            }
            inner.coordinator.state().active_operation_id.clone()
        };
        if let Some(op) = operation {
            self.cancel_operation(op).await?;
        }
        let _permit = self.lifecycle.lock().await;
        self.disconnect_locked(None).await?;
        let cleanup = {
            let mut inner = self.inner.lock().unwrap();
            let mut index = inner.index.clone();
            let mut removed = Vec::new();
            let mut hashes = std::collections::HashSet::new();
            index.profiles.retain(|profile| {
                if profile.source_kind != ProfileSourceKind::SbmPortal {
                    return true;
                }
                if profile.id != id
                    && !self
                        .store
                        .read_portal_session::<Session>(&profile.id)
                        .is_ok_and(|s| {
                            s.origin == session.origin && s.user_name == session.user_name
                        })
                {
                    return true;
                }
                removed.push(profile.id.clone());
                for revision in &profile.revisions {
                    hashes.extend(revision.rule_hashes.iter().map(|r| r.sha256.clone()));
                }
                false
            });
            // Reject queued starts until the user explicitly chooses a profile.
            index.active_profile_id = None;
            self.store.save_index(&index)?;
            inner.index = index;
            inner.portal_profile_id = None;
            inner.summaries.retain(|key, _| !removed.contains(key));
            inner
                .previews
                .retain(|_, p| p.source_kind != ProfileSourceKind::SbmPortal);
            inner.staged.retain(|_, p| {
                if p.source_kind != ProfileSourceKind::SbmPortal {
                    return true;
                }
                hashes.extend(p.rule_hashes.iter().map(|r| r.sha256.clone()));
                false
            });
            // Rule binaries are content-addressed and can be shared with local profiles.
            for revision in inner.index.profiles.iter().flat_map(|p| &p.revisions) {
                for rule in &revision.rule_hashes {
                    hashes.remove(&rule.sha256);
                }
            }
            for rule in inner.staged.values().flat_map(|p| &p.rule_hashes) {
                hashes.remove(&rule.sha256);
            }
            inner.clear_live();
            inner.last_error = None;
            recompute_prerequisites(&mut inner);
            self.store.purge_portal_files(&removed, &hashes)
        };
        self.emit_snapshot();
        cleanup
    }

    pub async fn portal_logout(&self, id: &str) -> Result<Logout, AppError> {
        let _auth = self.portal_auth.lock().await;
        let session = self.login_for_profile(&self.inner.lock().unwrap(), id)?;
        if let Err(err) = self.clear_portal_account(id, &session).await {
            // The index may already be published when a locked file fails to
            // delete. Still revoke that detached session, and surface the error.
            if self.inner.lock().unwrap().portal_profile_id.as_deref() != Some(id) {
                self.revoke_portal_sessions(vec![session]).await;
            }
            return Err(err);
        }
        let revoked = session.logout_remote().await;
        Ok(Logout { revoked })
    }

    pub async fn portal_devices(&self, id: &str) -> Result<Devices, AppError> {
        let (portal, session, _) = self.portal_context(id).await?;
        portal.devices(&session).await
    }

    pub async fn portal_revoke_device(&self, id: &str, device: &str) -> Result<Ack, AppError> {
        let (portal, session, _) = self.portal_context(id).await?;
        let list = portal.devices(&session).await?;
        if !list.items.iter().any(|d| !d.current && d.id == device) {
            return Err(error("该设备已下线或属于当前电脑，请刷新列表"));
        }
        let response = portal
            .client
            .post(portal.endpoint("devices"))
            .bearer_auth(&session.access_token)
            .json(&json!({"id":device}))
            .send()
            .await
            .map_err(network)?;
        if response.status() == StatusCode::NOT_FOUND {
            return Err(error("该设备已退出登录，请刷新列表"));
        }
        let ack: Ack = serde_json::from_slice(&portal.read(&session, response).await?)
            .map_err(|_| invalid_response())?;
        if !ack.ok {
            return Err(invalid_response());
        }
        Ok(ack)
    }

    pub async fn portal_traffic(&self, id: &str, days: u32) -> Result<Traffic, AppError> {
        if !matches!(days, 7 | 30) {
            return Err(error("只支持查询最近 7 天或 30 天的流量"));
        }
        let (portal, session, _) = self.portal_context(id).await?;
        // Match the center's UTC+8 daily buckets. Include today even at midnight.
        let now = Utc::now().timestamp();
        let from = (now + 28_800).div_euclid(DAY) * DAY - 28_800 - (i64::from(days) - 1) * DAY;
        let path = format!("traffic?from={from}&to={}&step={DAY}", now + 1);
        portal.get(&session, &path).await
    }
}
