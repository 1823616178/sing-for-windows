use super::*;
use sha2::{Digest, Sha256};

// Explicit response fields keep endpoint metadata, raw profiles and credentials out of Dart.
#[derive(Serialize, Deserialize)]
pub struct Account {
    pub user_name: String,
    pub display_name: String,
    #[serde(default)]
    pub announcement: String,
    #[serde(default)]
    pub groups: Vec<String>,
    pub limit_bytes: String,
    pub used_bytes: String,
    pub remaining_bytes: Option<String>,
    pub expires_ts: Option<i64>,
    pub period_end_ts: Option<i64>,
    pub recommended_server: Option<String>,
    pub config_ready: Option<bool>,
    pub config_blocked_reason: Option<String>,
}

#[derive(Serialize, Deserialize)]
pub struct Node {
    pub server_id: String,
    pub server_name: String,
    pub outbound_tag: Option<String>,
    pub inbound_tag: String,
    pub protocol: String,
    pub enabled: bool,
    pub status: String,
}

#[derive(Deserialize)]
struct Nodes {
    config_ready: Option<bool>,
    config_blocked_reason: Option<String>,
    items: Vec<Node>,
}

#[derive(Serialize)]
pub struct Overview {
    pub server: Option<String>,
    pub account: Account,
    pub nodes: Vec<Node>,
}

#[derive(Serialize, PartialEq, Debug)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum SyncResult {
    Unchanged,
    Review,
    Saved,
}

impl Overview {
    pub(super) fn check_ready(&self) -> Result<(), AppError> {
        let reason = match self.account.config_blocked_reason.as_deref() {
            Some("disabled" | "retiring" | "retired") => "账号已停用，请联系管理员",
            Some("expired") => "账号已到期，请续期后重试",
            Some("quota") => "本期流量已用完",
            Some("no_profiles") => "尚未分配节点，请联系管理员确认用户组授权",
            Some("node_pending") => "节点正在发布，请稍后重试",
            Some("node_stale") => "节点回执过期，请联系管理员",
            Some("node_failed") => "节点发布失败，请联系管理员",
            _ if self.account.config_ready == Some(false) => "中心暂未准备好可下载配置",
            _ if !self.nodes.iter().any(|n| {
                n.enabled
                    && n.status == "applied"
                    && matches!(n.protocol.as_str(), "tuic" | "vless" | "hysteria2")
                    && self.server.as_ref().is_none_or(|s| s == &n.server_id)
            }) =>
            {
                "没有已生效且兼容的节点，请检查用户组授权和发布状态"
            }
            _ => return Ok(()),
        };
        Err(error(reason))
    }
}
impl Portal<'_> {
    pub(super) async fn overview(&self, session: &Session) -> Result<Overview, AppError> {
        let mut account: Account = self.get(session, "me").await?;
        if account.user_name != session.user_name {
            return Err(invalid_response());
        }
        let nodes: Nodes = self.get(session, "nodes").await?;
        if nodes.config_ready == Some(false) || account.config_ready.is_none() {
            account.config_ready = nodes.config_ready;
        }
        if account.config_blocked_reason.is_none() {
            account.config_blocked_reason = nodes.config_blocked_reason;
        }
        Ok(Overview {
            account,
            nodes: nodes.items,
            server: session.server.clone(),
        })
    }
}

impl AppService {
    pub(super) fn saved_portal_profile(&self, id: &str) -> Result<ProfileSummary, AppError> {
        // Resolve only an indexed SBM profile before touching any file path.
        let profile = {
            let inner = self.inner.lock().unwrap();
            inner
                .index
                .profiles
                .iter()
                .find(|p| p.id == id && p.source_kind == ProfileSourceKind::SbmPortal)
                .and_then(|rec| saved_summary(&inner, rec))
                .ok_or_else(|| error("未找到 SBM 配置"))?
        };
        Ok(profile)
    }

    pub async fn portal_overview(&self, id: &str) -> Result<Overview, AppError> {
        let (portal, session, _) = self.portal_context(id).await?;
        portal.overview(&session).await
    }

    pub async fn sync_portal_config(
        &self,
        id: &str,
        revision: u64,
    ) -> Result<SyncResult, AppError> {
        let (portal, session, profile) = self.portal_context(id).await?;
        if profile.revision != revision {
            return Err(error("配置版本已变化，请重新同步"));
        }
        let response = portal
            .config_request(&session)
            .header("Accept", "application/json")
            .header("If-None-Match", format!("\"{}\"", profile.raw_sha256))
            .send()
            .await
            .map_err(network)?;
        if response.status() == StatusCode::NOT_MODIFIED {
            return Ok(SyncResult::Unchanged);
        }
        let raw = portal.read(&session, response).await?;
        if hex::encode(Sha256::digest(&raw)) == profile.raw_sha256 {
            return Ok(SyncResult::Unchanged);
        }

        {
            let inner = self.inner.lock().unwrap();
            if !inner.preferences.portal_auto_save
                || !inner.core.verified
                || inner.index.active_profile_id.as_deref() != Some(id)
                || !profile.check_passed
                // A deliberate rollback stays pinned until the next manual update.
                || inner.index.profiles.iter().any(|p| p.id == id && p.revisions.iter().any(|r| r.revision > revision))
            {
                return Ok(SyncResult::Review);
            }
        }
        // Only allow outbound-only changes. New TUN, DNS, routing, or rule sources need consent.
        let mut next = analyze_config_bytes(&raw, self.cfg.allow_loopback_urls_for_tests)?;
        if !next.can_activate() || !next.remote_rules.is_empty() || next.nodes.is_empty() {
            return Ok(SyncResult::Review);
        }
        let prior = self.store.read_raw_config(id, revision)?;
        let mut current = analyze_config_bytes(&prior, self.cfg.allow_loopback_urls_for_tests)?;
        if next.root == current.root {
            return Ok(SyncResult::Unchanged);
        }
        current.root.remove("outbounds");
        next.root.remove("outbounds");
        if next.root != current.root {
            return Ok(SyncResult::Review);
        }
        let preview = self.create_preview(
            raw,
            profile.name.clone(),
            ProfileSourceKind::SbmPortal,
            None,
            profile.source_host,
            false,
            Some(id.to_owned()),
        )?;
        let staged = self
            .stage_rules(preview.preview_id.clone(), preview.raw_sha256, false)
            .await;
        let staged = staged.inspect_err(|_| {
            self.inner
                .lock()
                .unwrap()
                .previews
                .remove(&preview.preview_id);
        })?;
        let result = self.commit_candidate(
            staged.staged_id.clone(),
            profile.name,
            Some(revision),
            false,
            true,
        );
        if let Err(err) = result {
            self.inner.lock().unwrap().staged.remove(&staged.staged_id);
            return Err(err);
        }
        Ok(SyncResult::Saved)
    }
}
