use super::*;

impl AppService {
    pub(super) fn emit_snapshot(&self) {
        let mut inner = self.inner.lock().unwrap();
        let (seq, snap) = {
            inner.seq += 1;
            let seq = inner.seq;
            let snap = build_snapshot(&inner);
            (seq, snap)
        };
        let _ = self.events.send(AppEvent::Snapshot {
            seq,
            observed_at_ms: Utc::now().timestamp_millis(),
            snapshot: Box::new(snap),
        });
    }
}

pub(super) fn load_summary(
    rec: &StoredProfileRecord,
    store: &ProfileStore,
    allow_loopback: bool,
) -> Result<ProfileSummary, AppError> {
    let raw = store.read_raw_config(&rec.id, rec.current_revision)?;
    let trusted_origin = portal_trusted_origin(
        rec.source_kind,
        rec.source_host.as_deref(),
        rec.source_is_http,
    );
    let analyzed = analyze_config_bytes_with_trusted_origin(
        &raw,
        allow_loopback,
        trusted_origin.as_deref(),
    )?;
    if !rec
        .revisions
        .iter()
        .any(|r| r.revision == rec.current_revision && r.raw_sha256 == analyzed.raw_sha256)
    {
        return Err(AppError::new(
            ErrorCode::Storage,
            ErrorStage::Storage,
            "配置摘要与版本记录不符",
        ));
    }
    Ok(summary_for(rec, &analyzed))
}

pub(super) fn summary_for(rec: &StoredProfileRecord, analyzed: &AnalyzedConfig) -> ProfileSummary {
    let rev = rec
        .revisions
        .iter()
        .find(|r| r.revision == rec.current_revision);
    let mut sum = analyzed.to_profile_summary(
        rec.id.clone(),
        rec.name.clone(),
        rec.source_kind,
        rec.source_host.clone(),
        rec.source_is_http,
        rec.current_revision,
        rec.last_good_revision,
        false,
        rev.is_some_and(|r| r.rules_ready),
        rev.is_some_and(|r| r.check_passed),
        rec.preferred_node.clone(),
        None,
        rec.updated_at_ms,
    );
    if let Some(rr) = rev {
        for node in &mut sum.nodes {
            node.portal = rr.portal_nodes.get(&node.tag).cloned();
        }
        let hashes: HashMap<_, _> = rr.rule_hashes.iter().map(|h| (&h.tag, h)).collect();
        for rs in &mut sum.rule_sources {
            if let Some(h) = hashes.get(&rs.tag) {
                rs.sha256 = Some(h.sha256.clone());
                rs.size_bytes = Some(h.size_bytes);
                rs.status = RuleStageStatus::Staged;
            }
        }
    }
    sum
}

pub(super) fn recompute_prerequisites(inner: &mut AppInner) {
    let active = inner.index.active_profile_id.as_ref();
    let valid = active
        .and_then(|id| inner.summaries.get(id))
        .is_some_and(|p| p.rules_ready && p.check_passed && p.can_activate);
    inner
        .coordinator
        .set_prerequisites(inner.core.verified, active.is_some(), valid);
}

pub(super) fn saved_summary(inner: &AppInner, rec: &StoredProfileRecord) -> Option<ProfileSummary> {
    let mut sum = inner.summaries.get(&rec.id)?.clone();
    sum.name.clone_from(&rec.name);
    sum.updated_at_ms = rec.updated_at_ms;
    sum.is_active = inner.index.active_profile_id.as_ref() == Some(&rec.id);
    sum.last_good_revision = rec.last_good_revision;
    sum.has_rollback = rec
        .last_good_revision
        .is_some_and(|r| r != rec.current_revision);
    sum.requires_node_selection =
        rec.preferred_profile_id.is_some() && rec.preferred_node.is_none();
    sum.preferred_node = rec
        .preferred_node
        .clone()
        .filter(|tag| sum.nodes.iter().any(|n| &n.tag == tag))
        .or_else(|| {
            sum.default_node
                .clone()
                .filter(|_| !sum.requires_node_selection)
        });
    let live = sum.is_active
        && inner
            .running
            .as_ref()
            .is_some_and(|r| r.revision == sum.revision);
    for n in &mut sum.nodes {
        n.is_selected = sum.preferred_node.as_ref() == Some(&n.tag);
        n.is_active = live && inner.active_node.as_ref() == Some(&n.tag);
    }
    Some(sum)
}

pub(super) fn build_snapshot(inner: &AppInner) -> AppSnapshot {
    let profiles: Vec<_> = inner
        .index
        .profiles
        .iter()
        .filter_map(|p| saved_summary(inner, p))
        .collect();
    let active = profiles.iter().find(|p| p.is_active);
    let mut running_profile = inner
        .running
        .clone()
        .filter(|r| active.map(|p| p.revision) != Some(r.revision));
    if let Some(r) = &mut running_profile {
        for n in &mut r.nodes {
            n.is_active = inner.active_node.as_ref() == Some(&n.tag);
            n.is_selected = r.preferred_node.as_ref() == Some(&n.tag);
        }
    }
    let preferred_node = running_profile
        .as_ref()
        .or(active)
        .and_then(|p| p.preferred_node.clone());
    let state = inner.coordinator.state();
    AppSnapshot {
        seq: inner.seq,
        operation_id: state.active_operation_id.clone(),
        session_id: state.active_session_id.clone(),
        phase: state.phase,
        reachability: ReachabilityState::Unchecked,
        core: inner.core.clone(),
        active_profile_id: inner.index.active_profile_id.clone(),
        portal_profile_id: inner.portal_profile_id.clone(),
        profiles,
        running_profile,
        active_group: inner.active_group.clone(),
        active_node: inner.active_node.clone(),
        preferred_node,
        active_proxy_mode: inner.active_proxy_mode,
        active_routing_mode: inner.active_routing_mode,
        active_local_proxy_port: inner.active_local_proxy_port,
        active_bypass_local_addresses: inner.active_bypass_local_addresses,
        active_ip_routing: inner.active_ip_routing.clone(),
        active_app_routing: inner.active_app_routing.clone(),
        cleanup_required: state.cleanup_required,
        system_proxy_active: inner.system_proxy_active,
        control_api_healthy: inner.control_api_healthy,
        connected_since_ms: inner.connected_since_ms,
        elapsed_secs: inner.elapsed_secs,
        download_bps: inner.download_bps,
        upload_bps: inner.upload_bps,
        traffic_history: inner.traffic_history.iter().cloned().collect(),
        logs: inner.logs.iter().cloned().collect(),
        startup_diagnostics: inner.startup_diagnostics.iter().cloned().collect(),
        last_error: inner.last_error.clone(),
        recovery_items: inner.recovery_items.clone(),
        recovery_checked_at_ms: inner.recovery_checked_at_ms,
        app_version: inner.app_version.clone(),
        app_update: inner.app_update.clone(),
        preferences: inner.preferences.clone(),
        capabilities: PlatformCapabilities {
            tun_service_installed: inner.tun_service_installed,
            ..PlatformCapabilities::windows_desktop()
        },
    }
}
