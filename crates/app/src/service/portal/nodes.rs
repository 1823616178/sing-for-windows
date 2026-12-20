use super::*;
use chengliu_contract::{NodeSummary, PortalNodeInfo};
use std::collections::HashSet;

pub(in crate::service) type NodeCatalog = BTreeMap<String, PortalNodeInfo>;

fn mismatch() -> AppError {
    error("节点与配置不匹配，请检查所选地区并重新选择节点")
}

impl Overview {
    pub(super) fn catalog(&self) -> Result<NodeCatalog, AppError> {
        self.check_ready()?;
        let mut catalog = NodeCatalog::new();
        let mut ids = HashSet::new();
        for n in self
            .nodes
            .iter()
            .filter(|n| n.selected(self.server.as_deref()) && n.status == "applied")
        {
            // Old servers may not supply identities or a tag. Never infer one from a label.
            let Some(tag) = n.outbound_tag.as_ref().filter(|s| !s.is_empty()) else {
                continue;
            };
            if n.profile_id.is_empty() {
                continue;
            }
            if !ids.insert(&n.profile_id) || catalog.contains_key(tag) {
                return Err(mismatch());
            }
            let server = if n.server_name.is_empty() {
                &n.server_id
            } else {
                &n.server_name
            };
            let display_name = if !n.client_name.trim().is_empty() {
                tag.clone()
            } else if n.inbound_tag.is_empty() {
                server.clone()
            } else {
                format!("{server} · {}", n.inbound_tag)
            };
            catalog.insert(
                tag.clone(),
                PortalNodeInfo {
                    profile_id: n.profile_id.clone(),
                    display_name,
                },
            );
        }
        Ok(catalog)
    }
}

pub(super) fn matches_config(catalog: &NodeCatalog, nodes: &[NodeSummary]) -> bool {
    catalog.is_empty()
        || (nodes.len() == catalog.len() && nodes.iter().all(|n| catalog.contains_key(&n.tag)))
}

impl AppService {
    pub(super) fn take_catalog(&self, id: &str) -> Option<Result<NodeCatalog, AppError>> {
        let mut inner = self.inner.lock().unwrap();
        let (owner, revision, _) = inner.portal_catalog.as_ref()?;
        if owner != id || *revision != inner.summaries.get(id)?.revision {
            return None;
        }
        inner.portal_catalog.take().map(|(_, _, catalog)| catalog)
    }

    // The node list and export are separate HTTP responses. Retry a racing rename once.
    pub(super) async fn verify_catalog(
        &self,
        portal: &Portal<'_>,
        session: &Session,
        raw: &mut Vec<u8>,
        catalog: &mut NodeCatalog,
    ) -> Result<(), AppError> {
        if catalog.is_empty() {
            return Ok(());
        }
        let matches = |bytes: &[u8], map: &NodeCatalog| -> Result<bool, AppError> {
            let config = analyze_config_bytes_with_trusted_origin(
                bytes,
                self.cfg.allow_loopback_urls_for_tests,
                Some(&portal.origin),
            )?;
            Ok(matches_config(map, &config.nodes))
        };
        if !matches(raw, catalog)? {
            *catalog = portal.read_overview(session, false).await?.catalog()?;
            *raw = portal.config(session).await?;
            if catalog.is_empty() || !matches(raw, catalog)? {
                return Err(mismatch());
            }
        }
        Ok(())
    }

    // 304 may still carry a new display name in /nodes, or be the first sync
    // after upgrading a client which stored only the selector tag.
    pub(super) fn update_catalog(
        &self,
        id: &str,
        revision: u64,
        catalog: NodeCatalog,
    ) -> Result<(), AppError> {
        if catalog.is_empty() {
            return Ok(());
        }
        let mut inner = self.inner.lock().unwrap();
        self.ensure_portal_login(&inner, id)?;
        if inner.summaries.get(id).is_some_and(|p| {
            p.revision == revision && p.nodes.iter().all(|n| n.portal.as_ref() == catalog.get(&n.tag))
        }) {
            return Ok(());
        }
        let mut index = inner.index.clone();
        let record = index
            .profiles
            .iter_mut()
            .find(|p| p.id == id && p.current_revision == revision)
            .ok_or_else(mismatch)?;
        let rev = record
            .revisions
            .iter_mut()
            .find(|r| r.revision == revision)
            .ok_or_else(mismatch)?;
        rev.portal_nodes = catalog.clone();
        profiles::remap_preference(record);
        self.store.save_index(&index)?;
        inner.index = index;
        if let Some(summary) = inner.summaries.get_mut(id) {
            for node in &mut summary.nodes {
                node.portal = catalog.get(&node.tag).cloned();
            }
        }
        if let Some(running) = inner
            .running
            .as_mut()
            .filter(|p| p.id == id && p.revision == revision)
        {
            for node in &mut running.nodes {
                node.portal = catalog.get(&node.tag).cloned();
            }
        }
        drop(inner);
        self.emit_snapshot();
        Ok(())
    }
}
