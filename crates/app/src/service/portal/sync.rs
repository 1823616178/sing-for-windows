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
    pub unread_announcements: Option<usize>,
    #[serde(default)]
    pub groups: Vec<String>,
    pub limit_bytes: String,
    pub used_bytes: String,
    pub remaining_bytes: Option<String>,
    pub expires_ts: Option<i64>,
    pub period_end_ts: Option<i64>,
    pub recommended_server: Option<String>,
    #[serde(skip_serializing)]
    effective_reason: Option<String>,
    pub config_ready: Option<bool>,
    pub config_blocked_reason: Option<String>,
    #[serde(default)]
    pub routing: Option<String>,
    #[serde(default)]
    pub rules_ready: Option<bool>,
    #[serde(default)]
    pub routing_revision: Option<String>,
    pub dns_whitelist_revision: Option<String>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct RuleFileMeta {
    pub tag: String,
    #[serde(default)]
    pub path: String,
    pub sha256: String,
    pub bytes: u64,
    pub updated_ts: i64,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct RulesManifest {
    #[serde(default)]
    pub files: Vec<RuleFileMeta>,
    pub success_ts: Option<i64>,
}

#[derive(Serialize, Deserialize)]
pub struct Node {
    #[serde(default)]
    pub profile_id: String,
    #[serde(default)]
    pub client_name: String,
    pub server_id: String,
    #[serde(default)]
    pub server_name: String,
    pub outbound_tag: Option<String>,
    #[serde(default)]
    pub inbound_tag: String,
    pub protocol: String,
    pub enabled: bool,
    pub status: String,
}

impl Node {
    pub(super) fn selected(&self, server: Option<&str>) -> bool {
        self.enabled
            && matches!(self.protocol.as_str(), "tuic" | "vless" | "hysteria2")
            && server.is_none_or(|id| id == self.server_id)
    }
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
    pub routing: Option<String>,
    pub rules_manifest: Option<RulesManifest>,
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

impl Account {
    fn block(&self) -> Option<AccountBlock> {
        AccountBlock::parse(self.config_blocked_reason.as_deref())
    }

    // Missing readiness fields, unknown denials and empty node responses
    // cannot revoke a previously confirmed account restriction.
    fn confirmed_restored(&self, nodes: &Nodes, server: Option<&str>) -> bool {
        let allowed = |reason: Option<&str>| {
            matches!(
                reason,
                None | Some("node_pending" | "node_stale" | "node_failed" | "rollback_failed")
            )
        };
        allowed(self.config_blocked_reason.as_deref())
            && allowed(nodes.config_blocked_reason.as_deref())
            && self
                .effective_reason
                .as_deref()
                .is_none_or(|r| r == "enabled")
            && (self.config_ready == Some(true)
                || self.effective_reason.as_deref() == Some("enabled"))
            && nodes
                .items
                .iter()
                .any(|n| n.selected(server) && n.status == "applied")
    }
}

impl Overview {
    pub(super) fn available_servers(&self) -> BTreeMap<String, String> {
        let mut servers = BTreeMap::new();
        for node in self.nodes.iter().filter(|n| n.selected(None)) {
            if node.status == "applied" && node.server_id != "all" {
                servers.insert(node.server_id.clone(), node.server_name.clone());
            }
        }
        for node in self
            .nodes
            .iter()
            .filter(|n| n.selected(None) && n.status != "applied")
        {
            servers.remove(&node.server_id);
        }
        servers
    }

    pub(super) fn check_ready(&self) -> Result<(), AppError> {
        let effective_routing = self
            .routing
            .as_deref()
            .or(self.account.routing.as_deref())
            .unwrap_or("global");
        if effective_routing == "cn" && self.account.rules_ready == Some(false) {
            return Err(error(
                "服务器分流规则尚未准备好，请联系管理员更新，或先切换为「全局代理」",
            ));
        }
        let reason = match self.account.config_blocked_reason.as_deref() {
            Some("disabled" | "retiring" | "retired") => "账号已被停用，请联系管理员",
            Some("expired") => "账号已到期，请续费后再试",
            Some("quota") => "本期可用流量已用完",
            Some("no_profiles") => "账号尚未分配可用节点，请联系管理员",
            Some("node_pending") => "节点正在下发配置，请稍后再试",
            Some("node_stale") => "节点状态同步超时，请联系管理员检查",
            Some("node_failed") => "节点配置异常，请联系管理员检查",
            Some("rollback_failed") => "节点配置回滚失败，请联系管理员检查",
            Some(_) => "服务器暂不允许导出配置，请检查账号状态",
            _ if self.account.config_ready == Some(false) => "服务器暂未准备好可用配置，请稍后重试",
            _ if !self
                .nodes
                .iter()
                .any(|n| n.selected(self.server.as_deref()) && n.status == "applied") =>
            {
                "当前没有可用节点，请联系管理员检查账号权限或节点状态"
            }
            _ => return Ok(()),
        };
        if self.server.is_none()
            && matches!(
                self.account.config_blocked_reason.as_deref(),
                Some("node_pending" | "node_stale" | "node_failed" | "rollback_failed")
            )
        {
            let ids = self
                .available_servers()
                .into_keys()
                .take(5)
                .collect::<Vec<_>>();
            if !ids.is_empty() {
                return Err(error(&format!(
                    "{reason}。如需先连接，可在登录时点「仅选单个地区」并填写：{}",
                    ids.join("、")
                )));
            }
        }
        Err(error(reason))
    }
}
impl Portal<'_> {
    pub(super) async fn rules_manifest(&self) -> Option<RulesManifest> {
        let resp = self
            .client
            .get(format!("{}/api/v1/rules/manifest", self.origin))
            .header("Accept", "application/json")
            .timeout(std::time::Duration::from_secs(5))
            .send()
            .await
            .ok()?;
        if resp.status() != StatusCode::OK {
            return None;
        }
        let bytes = read_response(resp, false).await.ok()?;
        serde_json::from_slice::<RulesManifest>(&bytes).ok()
    }

    pub(super) async fn overview(&self, session: &Session) -> Result<Overview, AppError> {
        self.read_overview(session, true).await
    }

    async fn account(&self, session: &Session) -> Result<Account, AppError> {
        let mut account: Account = self.get(session, "me").await?;
        if account.user_name != session.user_name {
            return Err(invalid_response());
        }
        if AccountBlock::parse(account.effective_reason.as_deref()).is_some() {
            account
                .config_blocked_reason
                .clone_from(&account.effective_reason);
            account.config_ready = Some(false);
        }
        Ok(account)
    }

    async fn apply_block(
        &self,
        session: &Session,
        block: Option<AccountBlock>,
    ) -> Result<(), AppError> {
        let Some((svc, id)) = &self.binding else {
            return Ok(());
        };
        // A late response must never stop a new login or a different profile.
        // Re-read the encrypted session so routing changes are not overwritten.
        let (running, saved) = {
            let inner = svc.inner.lock().unwrap();
            let mut current = svc.login_for_profile(&inner, id)?;
            if current.access_token != session.access_token {
                return Err(expired());
            }
            let saved = if current.block() != block {
                current.account_block = block;
                current.quota_blocked = block == Some(AccountBlock::Quota);
                svc.store.write_portal_session(id, &current)
            } else {
                Ok(())
            };
            (
                block.is_some() && inner.running.as_ref().is_some_and(|p| &p.id == id),
                saved,
            )
        };
        if running {
            let _permit = svc.lifecycle.lock().await;
            let sid = {
                let inner = svc.inner.lock().unwrap();
                if inner.running.as_ref().is_some_and(|p| &p.id == id)
                    && svc
                        .login_for_profile(&inner, id)
                        .is_ok_and(|s| s.access_token == session.access_token)
                {
                    inner.coordinator.state().active_session_id.clone()
                } else {
                    None
                }
            };
            if let Some(sid) = sid {
                svc.push_log(LogLevel::Warn, "服务器已限制该账号，正在断开连接");
                svc.disconnect_locked(Some(sid)).await?;
            }
        }
        saved
    }

    pub(super) async fn read_overview(
        &self,
        session: &Session,
        include_rules: bool,
    ) -> Result<Overview, AppError> {
        // Serialize account decisions with connection checks. Apply a denial
        // immediately, even if the separate nodes request subsequently fails.
        let guard = match &self.binding {
            Some((svc, _)) => Some(svc.portal_quota.lock().await),
            None => None,
        };
        let mut account = self.account(session).await?;
        let block = account.block();
        if block.is_some() {
            self.apply_block(session, block).await?;
        }
        let nodes: Nodes = match self.get(session, "nodes").await {
            Ok(nodes) => nodes,
            Err(e) if block.is_some() && e.code != ErrorCode::PortalSessionExpired => Nodes {
                config_ready: Some(false),
                config_blocked_reason: account.config_blocked_reason.clone(),
                items: vec![],
            },
            Err(e) => return Err(e),
        };
        if block.is_none() {
            let decision = AccountBlock::parse(nodes.config_blocked_reason.as_deref());
            if decision.is_some() || account.confirmed_restored(&nodes, session.server.as_deref()) {
                self.apply_block(session, decision).await?;
            }
        }
        drop(guard);
        if nodes.config_ready == Some(false) || account.config_ready.is_none() {
            account.config_ready = nodes.config_ready;
        }
        // Both endpoints report account-wide readiness. Export checks node
        // receipts only for the requested server and protocols. Keep account
        // restrictions and unknown denials intact, even across racing reads.
        let node_issue = |r: &str| {
            matches!(
                r,
                "node_pending" | "node_stale" | "node_failed" | "rollback_failed"
            )
        };
        if (block.is_none()
            && AccountBlock::parse(nodes.config_blocked_reason.as_deref()).is_some())
            || account.config_blocked_reason.is_none()
            || (account
                .config_blocked_reason
                .as_deref()
                .is_some_and(node_issue)
                && nodes.config_blocked_reason.as_deref().is_some_and(|r| {
                    !node_issue(r)
                        || (r != "node_pending"
                            && account.config_blocked_reason.as_deref() == Some("node_pending"))
                }))
        {
            account.config_blocked_reason = nodes.config_blocked_reason;
        }
        let selected = |n: &&Node| n.selected(session.server.as_deref());
        let mut scoped = nodes.items.iter().filter(selected).peekable();
        let has_targets = scoped.peek().is_some();
        let mut issue = None;
        for n in scoped {
            match n.status.as_str() {
                "applied" => (),
                "rollback_failed" => {
                    issue = Some("rollback_failed");
                    break;
                }
                "failed" => issue = Some("node_failed"),
                "stale" if issue != Some("node_failed") => issue = Some("node_stale"),
                "pending" if issue.is_none() => issue = Some("node_pending"),
                _ if issue.is_none() => issue = Some("node_failed"),
                _ => (),
            }
        }
        if account
            .config_blocked_reason
            .as_deref()
            .is_none_or(node_issue)
        {
            if let Some(reason) = issue {
                if reason != "node_pending" || account.config_blocked_reason.is_none() {
                    account.config_blocked_reason = Some(reason.into());
                }
                account.config_ready = Some(false);
            } else if has_targets
                && session.server.is_some()
                && account
                    .config_blocked_reason
                    .as_deref()
                    .is_some_and(node_issue)
            {
                account.config_ready = Some(true);
                account.config_blocked_reason = None;
            }
        }
        let rules_manifest =
            if include_rules && account.rules_ready == Some(true) && account.block().is_none() {
                self.rules_manifest().await
            } else {
                None
            };
        Ok(Overview {
            account,
            nodes: nodes.items,
            server: session.server.clone(),
            routing: session.routing.clone(),
            rules_manifest,
        })
    }
}

impl AppService {
    pub(in crate::service) async fn check_portal_quota(&self, id: &str) -> Result<(), AppError> {
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(3);
        // Bound the mutex wait so an in-flight overview/readiness request interrupted
        // by TUN teardown cannot stall connect() for 15–30s. The last confirmed denial
        // is still enforced under `self.inner` before launching the kernel.
        let Ok(_guard) = tokio::time::timeout(
            std::time::Duration::from_millis(800),
            self.portal_quota.lock(),
        )
        .await
        else {
            return Ok(());
        };
        let (portal, session, _) = self.portal_context(id).await?;
        // A transient failure is not a quota decision. The last confirmed
        // denial is checked again under the lifecycle lock before starting.
        let check = async {
            let account = portal.account(&session).await?;
            if let Some(denial) = account.block() {
                return Ok::<_, AppError>(Some(denial));
            }
            if let Some(previous) = session.block() {
                let nodes: Nodes = portal.get(&session, "nodes").await?;
                if !account.confirmed_restored(&nodes, session.server.as_deref()) {
                    return Ok(AccountBlock::parse(nodes.config_blocked_reason.as_deref())
                        .or(Some(previous)));
                }
            }
            Ok(None)
        };
        if let Ok(Ok(block)) = tokio::time::timeout_at(deadline, check).await {
            portal.apply_block(&session, block).await?;
        }
        Ok(())
    }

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
                .ok_or_else(|| error("未找到已登录的账号配置"))?
        };
        Ok(profile)
    }

    pub async fn portal_overview(&self, id: &str) -> Result<Overview, AppError> {
        let (portal, session, profile) = self.portal_context(id).await?;
        let overview = portal.overview(&session).await?;
        let catalog = overview.catalog();
        self.inner.lock().unwrap().portal_catalog =
            Some((id.to_owned(), profile.revision, catalog));
        Ok(overview)
    }

    pub async fn portal_readiness(&self, id: &str) -> Result<Overview, AppError> {
        let (portal, session, _) = self.portal_context(id).await?;
        portal.read_overview(&session, false).await
    }

    fn saved_rule_hashes(&self, id: &str, revision: u64) -> Vec<RuleHashEntry> {
        let inner = self.inner.lock().unwrap();
        inner
            .index
            .profiles
            .iter()
            .find(|p| p.id == id)
            .and_then(|p| p.revisions.iter().find(|r| r.revision == revision))
            .map(|r| r.rule_hashes.clone())
            .unwrap_or_default()
    }

    async fn rules_manifest_changed(&self, portal: &Portal<'_>, id: &str, revision: u64) -> bool {
        let saved = self.saved_rule_hashes(id, revision);
        if saved.is_empty() {
            return false;
        }
        let Some(manifest) = portal.rules_manifest().await else {
            return false;
        };
        saved.iter().any(|rh| {
            manifest
                .files
                .iter()
                .find(|f| f.tag == rh.tag)
                .is_some_and(|f| f.sha256 != rh.sha256)
        })
    }

    pub async fn sync_portal_config(
        &self,
        id: &str,
        revision: u64,
    ) -> Result<SyncResult, AppError> {
        self.sync_portal_config_inner(id, revision)
            .await
            .inspect_err(|err| {
                self.push_log(LogLevel::Warn, Diagnostic::PortalSyncFailure(err.code))
            })
    }

    async fn sync_portal_config_inner(
        &self,
        id: &str,
        revision: u64,
    ) -> Result<SyncResult, AppError> {
        let (portal, session, profile) = self.portal_context(id).await?;
        if profile.revision != revision {
            return Err(error("配置已更新，请重新同步"));
        }
        let mut catalog = match self.take_catalog(id) {
            Some(catalog) => catalog?,
            None if profile.nodes.iter().any(|n| n.portal.is_some()) => {
                portal.read_overview(&session, false).await?.catalog()?
            }
            None => NodeCatalog::new(),
        };
        if catalog.is_empty() && profile.nodes.iter().any(|n| n.portal.is_some()) {
            return Err(error("无法确认出站名称，请刷新节点列表并重新选择"));
        }
        let response = portal
            .config_request(&session)
            .header("Accept", "application/json")
            .header("If-None-Match", format!("\"{}\"", profile.raw_sha256))
            .send()
            .await
            .map_err(network)?;
        let cached = response.status() == StatusCode::NOT_MODIFIED;
        let mut raw = if cached {
            Vec::new()
        } else {
            portal.read_config(&session, response).await?
        };
        if cached || hex::encode(Sha256::digest(&raw)) == profile.raw_sha256 {
            if nodes::matches_config(&catalog, &profile.nodes) {
                self.update_catalog(id, revision, catalog)?;
                return Ok(
                    if self.rules_manifest_changed(&portal, id, revision).await {
                        SyncResult::Review
                    } else {
                        SyncResult::Unchanged
                    },
                );
            }
            raw = self.store.read_raw_config(id, revision)?;
        }
        self.verify_catalog(&portal, &session, &mut raw, &mut catalog)
            .await?;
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
        let mut next = analyze_config_bytes_with_trusted_origin(
            &raw,
            self.cfg.allow_loopback_urls_for_tests,
            Some(&portal.origin),
        )?;
        if !next.can_activate() || !next.remote_rules.is_empty() || next.nodes.is_empty() {
            return Ok(SyncResult::Review);
        }
        let prior = self.store.read_raw_config(id, revision)?;
        let mut current = analyze_config_bytes_with_trusted_origin(
            &prior,
            self.cfg.allow_loopback_urls_for_tests,
            Some(&portal.origin),
        )?;
        if next.root == current.root {
            self.update_catalog(id, revision, catalog)?;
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
            profile.source_is_http,
            Some(id.to_owned()),
            Some(&catalog),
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
