use super::*;

fn node_catalog(config: &AnalyzedConfig) -> portal::NodeCatalog {
    config
        .nodes
        .iter()
        .filter_map(|n| Some((n.tag.clone(), n.portal.clone()?)))
        .collect()
}

// The preferred ID belongs to this login, while selector tags belong to a
// particular revision. A tag reused by a different inbound must not win.
pub(super) fn remap_preference(record: &mut StoredProfileRecord) {
    let Some(rev) = record
        .revisions
        .iter()
        .find(|r| r.revision == record.current_revision)
    else {
        return;
    };
    if let Some(id) = &record.preferred_profile_id {
        record.preferred_node = rev
            .portal_nodes
            .iter()
            .find(|(_, n)| &n.profile_id == id)
            .map(|(tag, _)| tag.clone());
    } else {
        record.preferred_profile_id = record
            .preferred_node
            .as_ref()
            .and_then(|tag| rev.portal_nodes.get(tag))
            .map(|n| n.profile_id.clone());
    }
}

impl AppService {
    /// Commit a staged candidate revision into DPAPI-protected local storage.
    /// Does NOT silently restart an active connection!
    pub fn commit_profile(
        &self,
        staged_id: String,
        profile_name: String,
        expected_revision: Option<u64>,
        activate: bool,
    ) -> Result<ProfileSummary, AppError> {
        self.commit_candidate(staged_id, profile_name, expected_revision, activate, false)
    }

    pub(super) fn commit_candidate(
        &self,
        staged_id: String,
        profile_name: String,
        expected_revision: Option<u64>,
        activate: bool,
        automatic: bool,
    ) -> Result<ProfileSummary, AppError> {
        let mut trimmed_name = profile_name.trim().to_string();
        if trimmed_name.is_empty() {
            return Err(AppError::new(
                ErrorCode::ValidationFailed,
                ErrorStage::Import,
                "配置名称不能为空，请输入名称",
            ));
        }

        let mut inner = self.inner.lock().unwrap();
        let staged = inner.staged.get(&staged_id).cloned().ok_or_else(|| {
            AppError::new(
                ErrorCode::RuleSetConsentStale,
                ErrorStage::Import,
                "配置检查结果已过期，请重新预览并检查",
            )
        })?;

        self.check_login_candidate(&inner, &staged.source_secret)?;
        let now = Utc::now().timestamp_millis();
        let core_version = current_manifest().version.to_string();

        let mut index = inner.index.clone();
        let (profile_id, new_revision) = if let Some(ref tid) = staged.target_profile_id {
            if inner.coordinator.state().active_operation_id.is_some()
                && index.active_profile_id.as_ref() == Some(tid)
            {
                return Err(lifecycle_busy());
            }
            // Recheck consent and the active profile inside the same lock as publication.
            if automatic
                && (!inner.preferences.portal_auto_save
                    || index.active_profile_id.as_ref() != Some(tid)
                    || staged.source_kind != ProfileSourceKind::SbmPortal
                    || !staged.kernel_check_passed)
            {
                return Err(AppError::new(
                    ErrorCode::OperationCancelled,
                    ErrorStage::Import,
                    "自动同步已取消",
                ));
            }
            let existing = index
                .profiles
                .iter_mut()
                .find(|p| p.id == *tid)
                .ok_or_else(|| {
                    AppError::new(
                        ErrorCode::ProfileNotFound,
                        ErrorStage::Import,
                        "要更新的配置已不存在",
                    )
                })?;
            if staged.source_kind == ProfileSourceKind::SbmPortal
                && !matches!(staged.source_secret, Some(SourceSecret::Portal(_)))
            {
                self.ensure_portal_login(&inner, tid)?;
            }
            if automatic {
                trimmed_name.clone_from(&existing.name);
            }
            if let Some(exp) = expected_revision {
                if existing.current_revision != exp {
                    return Err(AppError::new(
                        ErrorCode::RevisionConflict,
                        ErrorStage::Import,
                        "配置刚刚已被修改，请重新预览后再保存",
                    ));
                }
            }
            let next_rev = existing
                .revisions
                .iter()
                .map(|r| r.revision)
                .max()
                .unwrap_or(0)
                .max(existing.current_revision)
                .checked_add(1)
                .ok_or_else(|| {
                    AppError::new(
                        ErrorCode::RevisionConflict,
                        ErrorStage::Storage,
                        "配置版本号已达上限",
                    )
                })?;
            self.store
                .write_raw_config(&existing.id, next_rev, &staged.raw_bytes)?;
            existing.name = trimmed_name.clone();
            existing.source_kind = staged.source_kind;
            existing.source_host = staged.source_host.clone();
            existing.source_is_http = staged.source_is_http;
            existing.current_revision = next_rev;
            existing.updated_at_ms = now;
            if existing.preferred_profile_id.is_none()
                && !staged
                    .analyzed
                    .nodes
                    .iter()
                    .any(|n| Some(&n.tag) == existing.preferred_node.as_ref())
            {
                existing.preferred_node = staged.analyzed.default_node.clone();
            }
            existing.revisions.push(ProfileRevisionRecord {
                revision: next_rev,
                portal_nodes: node_catalog(&staged.analyzed),
                raw_sha256: staged.analyzed.raw_sha256.clone(),
                core_version,
                rules_ready: true,
                check_passed: staged.kernel_check_passed,
                rule_hashes: staged.rule_hashes.clone(),
                created_at_ms: now,
            });
            remap_preference(existing);
            // Keep only current and last_good revisions in index/disk.
            let keep_good = existing.last_good_revision;
            existing
                .revisions
                .retain(|r| r.revision == next_rev || keep_good == Some(r.revision));
            (existing.id.clone(), next_rev)
        } else {
            let pid = format!("prf-{}", Uuid::new_v4().simple());
            self.store.write_raw_config(&pid, 1, &staged.raw_bytes)?;
            index.profiles.push(StoredProfileRecord {
                id: pid.clone(),
                name: trimmed_name.clone(),
                source_kind: staged.source_kind,
                source_host: staged.source_host.clone(),
                source_is_http: staged.source_is_http,
                current_revision: 1,
                last_good_revision: None,
                preferred_node: staged.analyzed.default_node.clone(),
                preferred_profile_id: None,
                revisions: vec![ProfileRevisionRecord {
                    revision: 1,
                    portal_nodes: node_catalog(&staged.analyzed),
                    raw_sha256: staged.analyzed.raw_sha256.clone(),
                    core_version,
                    rules_ready: true,
                    check_passed: staged.kernel_check_passed,
                    rule_hashes: staged.rule_hashes.clone(),
                    created_at_ms: now,
                }],
                updated_at_ms: now,
            });
            remap_preference(index.profiles.last_mut().unwrap());
            (pid, 1)
        };

        if let Some(secret) = &staged.source_secret {
            secret.save(&self.store, &profile_id)?;
        }
        if (activate || index.active_profile_id.is_none())
            && staged.kernel_check_passed
            && inner.coordinator.state().active_session_id.is_none()
        {
            index.active_profile_id = Some(profile_id.clone());
        }
        let rec = index.profiles.iter().find(|p| p.id == profile_id).unwrap();
        let summary = summary_for(rec, &staged.analyzed);
        let keep_good = rec.last_good_revision;
        self.store.save_index(&index)?;
        if matches!(staged.source_secret, Some(SourceSecret::Portal(_))) {
            inner.portal_profile_id = Some(profile_id.clone());
        }
        inner.index = index;
        inner.staged.remove(&staged_id);
        inner.summaries.insert(profile_id.clone(), summary);
        recompute_prerequisites(&mut inner);
        let summary = inner
            .index
            .profiles
            .iter()
            .find(|p| p.id == profile_id)
            .and_then(|rec| saved_summary(&inner, rec))
            .unwrap();
        // Serialize pruning with subsequent commits. Never delete a referenced blob before publication.
        self.store
            .prune_old_revisions(&profile_id, new_revision, keep_good);
        drop(inner);
        self.push_log(LogLevel::Info, Diagnostic::Saved(new_revision));
        self.emit_snapshot();
        Ok(summary)
    }

    /// Save a previewed config as save-only (e.g. when whitelist blocked activation).
    pub fn save_preview_only(
        &self,
        preview_id: String,
        profile_name: String,
    ) -> Result<ProfileSummary, AppError> {
        let trimmed_name = profile_name.trim().to_string();
        if trimmed_name.is_empty() {
            return Err(AppError::new(
                ErrorCode::ValidationFailed,
                ErrorStage::Import,
                "配置名称不能为空，请输入名称",
            ));
        }

        let mut inner = self.inner.lock().unwrap();
        let mut index = inner.index.clone();
        let preview = inner.previews.get(&preview_id).cloned().ok_or_else(|| {
            AppError::new(
                ErrorCode::RuleSetConsentStale,
                ErrorStage::Import,
                "配置预览已过期，请重新导入",
            )
        })?;

        if preview.source_kind == ProfileSourceKind::SbmPortal
            && preview.target_profile_id.is_some()
        {
            return Err(AppError::new(
                ErrorCode::ValidationFailed,
                ErrorStage::Import,
                "账号配置的更新不能另存为新配置，请直接覆盖更新",
            ));
        }
        self.check_login_candidate(&inner, &preview.source_secret)?;
        let now = Utc::now().timestamp_millis();
        let pid = format!("prf-{}", Uuid::new_v4().simple());
        self.store.write_raw_config(&pid, 1, &preview.raw_bytes)?;
        if let Some(secret) = &preview.source_secret {
            secret.save(&self.store, &pid)?;
        }
        index.profiles.push(StoredProfileRecord {
            id: pid.clone(),
            name: trimmed_name.clone(),
            source_kind: preview.source_kind,
            source_host: preview.source_host.clone(),
            source_is_http: preview.source_is_http,
            current_revision: 1,
            last_good_revision: None,
            preferred_node: preview.analyzed.default_node.clone(),
            preferred_profile_id: None,
            revisions: vec![ProfileRevisionRecord {
                revision: 1,
                portal_nodes: node_catalog(&preview.analyzed),
                raw_sha256: preview.analyzed.raw_sha256.clone(),
                core_version: current_manifest().version.to_string(),
                rules_ready: false,
                check_passed: false,
                rule_hashes: Vec::new(),
                created_at_ms: now,
            }],
            updated_at_ms: now,
        });
        remap_preference(index.profiles.last_mut().unwrap());
        self.store.save_index(&index)?;
        if matches!(preview.source_secret, Some(SourceSecret::Portal(_))) {
            inner.portal_profile_id = Some(pid.clone());
        }
        inner.summaries.insert(
            pid.clone(),
            summary_for(index.profiles.last().unwrap(), &preview.analyzed),
        );
        inner.previews.remove(&preview_id);
        inner.index = index;
        let snap = build_snapshot(&inner);
        let summary = snap.profiles.into_iter().find(|p| p.id == pid).unwrap();
        drop(inner);

        self.push_log(
            LogLevel::Warn,
            "配置已仅保存（暂未启用，存在未通过的安全或格式检查项）",
        );
        self.emit_snapshot();
        Ok(summary)
    }

    pub fn rename_profile(
        &self,
        profile_id: String,
        new_name: String,
    ) -> Result<ProfileSummary, AppError> {
        let trimmed = new_name.trim().to_string();
        if trimmed.is_empty() {
            return Err(AppError::new(
                ErrorCode::ValidationFailed,
                ErrorStage::Import,
                "配置名称不能为空，请输入名称",
            ));
        }
        let mut inner = self.inner.lock().unwrap();
        if !inner.summaries.contains_key(&profile_id) {
            return Err(AppError::new(
                ErrorCode::ProfileNotFound,
                ErrorStage::Storage,
                "配置不可读取，可能文件已损坏",
            ));
        }
        let mut index = inner.index.clone();
        let rec = index
            .profiles
            .iter_mut()
            .find(|p| p.id == profile_id)
            .ok_or_else(|| {
                AppError::new(
                    ErrorCode::ProfileNotFound,
                    ErrorStage::Import,
                    "未找到这份配置",
                )
            })?;
        rec.name = trimmed;
        rec.updated_at_ms = Utc::now().timestamp_millis();
        self.store.save_index(&index)?;
        inner.index = index;
        let snap = build_snapshot(&inner);
        let summary = snap
            .profiles
            .into_iter()
            .find(|p| p.id == profile_id)
            .ok_or_else(|| {
                AppError::new(ErrorCode::Storage, ErrorStage::Storage, "配置不可读取")
            })?;
        drop(inner);
        self.emit_snapshot();
        Ok(summary)
    }

    pub async fn activate_profile(
        &self,
        profile_id: String,
        disconnect_if_connected: bool,
    ) -> Result<AppSnapshot, AppError> {
        let active_sid = {
            let inner = self.inner.lock().unwrap();
            let rec = inner
                .index
                .profiles
                .iter()
                .find(|p| p.id == profile_id)
                .ok_or_else(|| {
                    AppError::new(
                        ErrorCode::ProfileNotFound,
                        ErrorStage::Import,
                        "未找到要启用的配置",
                    )
                })?;
            let rev = rec
                .revisions
                .iter()
                .find(|r| r.revision == rec.current_revision);
            let ready = rev
                .map(|r| r.rules_ready && r.check_passed)
                .unwrap_or(false);
            if !ready {
                return Err(AppError::new(
                    ErrorCode::WhitelistBlocked,
                    ErrorStage::Check,
                    "请先对这份配置完成规则下载和可用性检查，再设为当前配置",
                ));
            }
            if inner.coordinator.state().active_operation_id.is_some()
                || inner.coordinator.state().phase == ConnectionPhase::Disconnecting
            {
                return Err(lifecycle_busy());
            }
            if matches!(
                inner.coordinator.state().phase,
                ConnectionPhase::Connected | ConnectionPhase::ControlApiLost
            ) {
                if !disconnect_if_connected {
                    return Err(AppError::new(
                        ErrorCode::Busy,
                        ErrorStage::Disconnect,
                        "当前正在连接中，需要先断开连接才能切换其他配置",
                    ));
                }
                inner.coordinator.state().active_session_id.clone()
            } else {
                None
            }
        };

        if let Some(sid) = active_sid {
            self.disconnect(Some(sid)).await?;
        }

        {
            let mut inner = self.inner.lock().unwrap();
            if inner.coordinator.state().active_session_id.is_some()
                || inner.coordinator.state().recovery_pending
            {
                return Err(lifecycle_busy());
            }
            if !inner
                .summaries
                .get(&profile_id)
                .is_some_and(|p| p.check_passed && p.rules_ready && p.can_activate)
            {
                return Err(AppError::new(
                    ErrorCode::RevisionConflict,
                    ErrorStage::Import,
                    "目标配置已被修改，请重新选择",
                ));
            }
            let mut index = inner.index.clone();
            index.active_profile_id = Some(profile_id);
            self.store.save_index(&index)?;
            inner.index = index;
            recompute_prerequisites(&mut inner);
        }
        self.push_log(LogLevel::Info, "已切换当前使用的配置");
        self.emit_snapshot();
        Ok(self.get_snapshot())
    }

    /// Roll back a profile to its `last_good_revision` (R01).
    pub fn rollback_profile(&self, profile_id: String) -> Result<ProfileSummary, AppError> {
        self.rollback_profile_checked(profile_id, None, None)
    }

    pub fn rollback_profile_checked(
        &self,
        profile_id: String,
        expected_revision: Option<u64>,
        previous_node: Option<String>,
    ) -> Result<ProfileSummary, AppError> {
        let mut inner = self.inner.lock().unwrap();
        let state = inner.coordinator.state();
        if state.cleanup_required || state.recovery_pending || state.active_operation_id.is_some() {
            return Err(lifecycle_busy());
        }
        // Compare under the index lock so a late failure cannot roll back a newer sync.
        if let Some(expected) = expected_revision {
            if state.phase != ConnectionPhase::Failed
                || inner.index.active_profile_id.as_ref() != Some(&profile_id)
                || !inner
                    .index
                    .profiles
                    .iter()
                    .any(|rec| rec.id == profile_id && rec.current_revision == expected)
            {
                return Err(AppError::new(
                    ErrorCode::RevisionConflict,
                    ErrorStage::Import,
                    "配置或连接状态已变化，已取消自动恢复上一版本",
                ));
            }
        }
        let mut index = inner.index.clone();
        if inner.coordinator.state().active_session_id.is_some()
            && index.active_profile_id.as_deref() == Some(profile_id.as_str())
        {
            return Err(AppError::new(
                ErrorCode::Busy,
                ErrorStage::Disconnect,
                "请先断开当前连接，再恢复到上一个可用版本",
            ));
        }
        let rec = index
            .profiles
            .iter_mut()
            .find(|p| p.id == profile_id)
            .ok_or_else(|| {
                AppError::new(
                    ErrorCode::ProfileNotFound,
                    ErrorStage::Import,
                    "未找到这份配置",
                )
            })?;
        let good_rev = rec.last_good_revision.ok_or_else(|| {
            AppError::new(
                ErrorCode::ProfileNotFound,
                ErrorStage::Import,
                "这份配置还没有历史可用版本可以恢复",
            )
        })?;
        if !rec.revisions.iter().any(|r| r.revision == good_rev) {
            return Err(AppError::new(
                ErrorCode::ProfileNotFound,
                ErrorStage::Storage,
                "上一个可用版本的文件已丢失，无法恢复",
            ));
        }
        rec.current_revision = good_rev;
        if previous_node.is_some() {
            rec.preferred_node = previous_node;
            rec.preferred_profile_id = None;
        }
        remap_preference(rec);
        rec.updated_at_ms = Utc::now().timestamp_millis();
        let summary = load_summary(rec, &self.store, self.cfg.allow_loopback_urls_for_tests)?;
        if rec.preferred_profile_id.is_none() {
            rec.preferred_node = summary.preferred_node.clone();
        }
        self.store.save_index(&index)?;
        inner.summaries.insert(profile_id.clone(), summary);
        inner.index = index;
        recompute_prerequisites(&mut inner);
        let snap = build_snapshot(&inner);
        let summary = snap
            .profiles
            .into_iter()
            .find(|p| p.id == profile_id)
            .ok_or_else(|| {
                AppError::new(ErrorCode::Storage, ErrorStage::Storage, "配置不可读取")
            })?;
        drop(inner);

        self.push_log(LogLevel::Info, Diagnostic::RolledBack(good_rev));
        self.emit_snapshot();
        Ok(summary)
    }

    pub async fn deactivate_profile(&self, id: &str) -> Result<AppSnapshot, AppError> {
        let _permit = self.lifecycle.try_lock().map_err(|_| lifecycle_busy())?;
        {
            let mut inner = self.inner.lock().unwrap();
            let state = inner.coordinator.state();
            if state.active_session_id.is_some()
                || state.active_operation_id.is_some()
                || state.recovery_pending
                || inner.running.is_some()
                || !inner.recovery_items.is_empty()
                || matches!(
                    state.phase,
                    ConnectionPhase::Disconnecting
                        | ConnectionPhase::Connected
                        | ConnectionPhase::ControlApiLost
                )
            {
                return Err(lifecycle_busy());
            }
            if inner.index.active_profile_id.as_deref() != Some(id) {
                return Err(AppError::new(
                    ErrorCode::RevisionConflict,
                    ErrorStage::Import,
                    "当前配置已变化，请重新确认",
                ));
            }
            let mut index = inner.index.clone();
            index.active_profile_id = None;
            self.store.save_index(&index)?;
            inner.index = index;
            inner.clear_live();
            recompute_prerequisites(&mut inner);
        }
        self.push_log(LogLevel::Info, "已停用当前配置");
        self.emit_snapshot();
        Ok(self.get_snapshot())
    }

    pub fn delete_profile(&self, profile_id: String) -> Result<AppSnapshot, AppError> {
        let mut inner = self.inner.lock().unwrap();
        let mut index = inner.index.clone();
        if index.active_profile_id.as_deref() == Some(profile_id.as_str()) {
            return Err(AppError::new(
                ErrorCode::ProfileActiveCannotDelete,
                ErrorStage::Import,
                "当前正在使用的配置不能直接删除，请先断开并停用后再删除",
            ));
        }
        let before_len = index.profiles.len();
        index.profiles.retain(|p| p.id != profile_id);
        if index.profiles.len() == before_len {
            return Err(AppError::new(
                ErrorCode::ProfileNotFound,
                ErrorStage::Import,
                "未找到要删除的配置",
            ));
        }
        self.store.save_index(&index)?;
        inner.index = index;
        inner.summaries.remove(&profile_id);
        if inner.portal_profile_id.as_ref() == Some(&profile_id) {
            inner.portal_profile_id = None;
        }
        self.store.delete_profile_files(&profile_id);
        recompute_prerequisites(&mut inner);
        drop(inner);
        self.push_log(LogLevel::Info, "已删除配置及其本地缓存");
        self.emit_snapshot();
        Ok(self.get_snapshot())
    }
}
