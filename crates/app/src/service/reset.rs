use super::*;
use chengliu_contract::ClearAllDataResult;
use std::collections::HashSet;

impl AppService {
    /// Disconnect any active session, revoke SBM portal tokens (best-effort),
    /// delete all saved profiles/nodes/tokens/caches/logs/diagnostics, and reset
    /// user preferences to defaults. Optionally deletes the downloaded sing-box core too.
    pub async fn clear_all_data(&self, clear_core: bool) -> Result<ClearAllDataResult, AppError> {
        let _auth = self.portal_auth.lock().await;

        let operation = {
            let inner = self.inner.lock().unwrap();
            inner.coordinator.state().active_operation_id.clone()
        };
        if let Some(op) = operation {
            self.cancel_operation(op).await?;
        }

        let (active_portal_session, extra_sessions, cleanup_result) = {
            let _permit = self.lifecycle.lock().await;
            self.disconnect_locked(None).await?;

            // Collect profile IDs and valid portal sessions before wiping disk.
            let (profile_ids, active_portal_session, extra_sessions) = {
                let mut inner = self.inner.lock().unwrap();
                let profile_ids: Vec<String> =
                    inner.index.profiles.iter().map(|p| p.id.clone()).collect();
                let mut seen_tokens = HashSet::new();
                let mut active_session = None;
                let mut extras = Vec::new();
                for sess in inner.pending_portal_revocations.drain(..) {
                    if sess.valid() && seen_tokens.insert(sess.token().to_string()) {
                        extras.push(sess);
                    }
                }
                if let Some(login) = &inner.waiting_login {
                    extras.push(login.session.clone());
                    seen_tokens.insert(login.session.token().to_string());
                }

                if let Some(ref pid) = inner.portal_profile_id {
                    if let Ok(sess) = self.store.read_portal_session::<portal::Session>(pid) {
                        if sess.valid() && seen_tokens.insert(sess.token().to_string()) {
                            active_session = Some(sess);
                        }
                    }
                }
                for rec in &inner.index.profiles {
                    if rec.source_kind != ProfileSourceKind::SbmPortal {
                        continue;
                    }
                    if inner.portal_profile_id.as_deref() == Some(rec.id.as_str()) {
                        continue;
                    }
                    if let Ok(sess) = self.store.read_portal_session::<portal::Session>(&rec.id) {
                        if sess.valid() && seen_tokens.insert(sess.token().to_string()) {
                            extras.push(sess);
                        }
                    }
                }
                for secret in inner
                    .previews
                    .values()
                    .map(|p| &p.source_secret)
                    .chain(inner.staged.values().map(|s| &s.source_secret))
                {
                    if let Some(SourceSecret::Portal(sess)) = secret {
                        if sess.valid() && seen_tokens.insert(sess.token().to_string()) {
                            extras.push(sess.clone());
                        }
                    }
                }
                (profile_ids, active_session, extras)
            };

            // Best-effort purge of protected TUN caches (zero-UAC via verified TUN service if installed).
            self.runtime.purge_protected_caches(&profile_ids).await;

            let cleanup_result = {
                let mut history = self.startup_failures.lock().unwrap();
                let mut inner = self.inner.lock().unwrap();
                let keep_recovery = self.store.has_local_recovery_ledger()
                    || inner.coordinator.state().recovery_pending;
                let disk_res = self.store.purge_all_data(clear_core, keep_recovery);

                history.clear();
                inner.index = StoredIndex::default();
                inner.portal_profile_id = None;
                inner.summaries.clear();
                inner.previews.clear();
                inner.waiting_login = None;
                inner.staged.clear();
                inner.preferences = UserPreferences::default();
                inner.clear_live();
                inner.logs.clear();
                inner.startup_diagnostics.clear();
                inner.last_error = None;
                inner.app_update =
                    AppUpdateInfo::idle(inner.app_version.clone(), self.default_release_page_url());
                if !keep_recovery {
                    inner.recovery_items.clear();
                    inner.recovery_checked_at_ms = None;
                }
                if clear_core {
                    let bundled_dir = self.bundled_core_dir();
                    inner.core = inspect_core_with_bundled(
                        current_manifest(),
                        &self.store.cores_dir(),
                        bundled_dir.as_deref(),
                    );
                }
                recompute_prerequisites(&mut inner);
                disk_res
            };

            self.emit_snapshot();
            (active_portal_session, extra_sessions, cleanup_result)
        };

        // Always revoke collected remote portal sessions after local erasure, even if a locked
        // local cache file caused a partial cleanup error.
        let had_portal_session = active_portal_session.is_some();
        let mut portal_revoked = match active_portal_session {
            Some(sess) => sess.logout_remote().await,
            None => true,
        };
        for sess in extra_sessions {
            portal_revoked &= self.revoke_portal_sessions(vec![sess]).await;
        }

        cleanup_result?;

        Ok(ClearAllDataResult {
            snapshot: self.get_snapshot(),
            had_portal_session,
            portal_revoked,
        })
    }
}
