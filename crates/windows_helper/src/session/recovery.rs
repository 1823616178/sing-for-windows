use super::*;

impl HelperController {
    /// Stop the active session (or clean up on pipe disconnect) and verify network restoration.
    pub fn stop_active_session(&mut self, expected_session_id: Option<&str>) -> HelperResponse {
        let Some(sess) = self.active.as_ref() else {
            return HelperResponse::SessionStopped {
                session_id: expected_session_id.unwrap_or_default().to_string(),
                graceful: true,
                network_clean: true,
                residual_items: Vec::new(),
            };
        };

        if let Some(exp) = expected_session_id {
            if sess.session_id != exp {
                return HelperResponse::Error {
                    error: AppError::new(
                        ErrorCode::OperationCancelled,
                        ErrorStage::Disconnect,
                        "会话标识不匹配，忽略过期的断开请求",
                    ),
                };
            }
        }

        let sess = self.active.take().unwrap();
        let _ = sess.traffic_shutdown.send(true);
        let graceful = sess.process.stop(GRACEFUL_STOP_TIMEOUT);

        // Promptly remove plaintext runtime config & session directory.
        let _ = fs::remove_file(&sess.runtime_config_path);
        remove_dir_forcing_writable(&sess.session_dir);

        // Give Windows a brief moment to tear down Wintun interface after kernel exit.
        if !sess.test_no_tun {
            std::thread::sleep(Duration::from_millis(350));
        }

        let residual_items = if sess.test_no_tun {
            Vec::new()
        } else {
            verify_network_restored(
                &sess.baseline,
                sess.adapter_name.as_deref(),
                sess.adapter_luid,
            )
            .unwrap_or_else(|_| {
                vec![RecoveryItem {
                    category: "network".to_string(),
                    identifier: "verify".to_string(),
                    description: "断开后未能核查 Windows 网络状态，请人工核对".to_string(),
                    owned_by_session: false,
                    modified_externally: false,
                }]
            })
        };

        let mut residual_items = residual_items;
        if sess.session_dir.try_exists().unwrap_or(true)
            || (residual_items.is_empty() && self.remove_ledger().is_err())
        {
            residual_items.push(RecoveryItem {
                category: "storage".into(),
                identifier: "session".into(),
                description: "未能删除会话目录或恢复记录".into(),
                owned_by_session: true,
                modified_externally: false,
            });
        }
        let network_clean = residual_items.is_empty();

        HelperResponse::SessionStopped {
            session_id: sess.session_id,
            graceful,
            network_clean,
            residual_items,
        }
    }

    /// A second GUI/helper must never collect a live session as stale.
    pub(super) fn acquire_lease(&self) -> Result<fs::File, AppError> {
        use std::os::windows::fs::OpenOptionsExt;
        let file = self.protected_root.join("session.lock");
        reject_reparse_points(&file)?;
        fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .share_mode(0)
            .open(file)
            .map_err(|_| {
                AppError::new(
                    ErrorCode::Busy,
                    ErrorStage::Recovery,
                    "另一个助手正在使用会话目录或目录不可写",
                )
            })
    }

    pub(super) fn check_recovery_ledger(&self) -> HelperResponse {
        let now = Utc::now().timestamp_millis();
        let path = self.ledger_path();
        if matches!(path.try_exists(), Ok(false)) {
            return HelperResponse::RecoveryReport {
                pending: false,
                checked_at_ms: now,
                items: Vec::new(),
            };
        }

        let unknown = || HelperResponse::RecoveryReport {
            pending: true,
            checked_at_ms: now,
            items: vec![RecoveryItem {
                category: "ledger".into(),
                identifier: "recovery.json".into(),
                description: "无法确认上次会话是否已清理，请核查网络状态和恢复记录".into(),
                owned_by_session: true,
                modified_externally: false,
            }],
        };
        let Some(ledger) = fs::read(&path)
            .ok()
            .and_then(|b| serde_json::from_slice::<RecoveryLedger>(&b).ok())
        else {
            return unknown();
        };
        let Ok(sid) = sanitize_path_component(&ledger.session_id) else {
            return unknown();
        };
        let sdir = self.sessions_dir().join(sid);
        if sdir != Path::new(&ledger.session_dir) || reject_reparse_points(&sdir).is_err() {
            return unknown();
        }
        if sdir.exists() {
            remove_dir_forcing_writable(&sdir);
        }
        if sdir.try_exists().unwrap_or(true) {
            return unknown();
        }
        let Ok(items) = verify_network_restored(
            &NetworkBaseline::default(),
            ledger.adapter_name.as_deref(),
            ledger.adapter_luid,
        ) else {
            return unknown();
        };
        if items.is_empty() && self.remove_ledger().is_err() {
            return unknown();
        }
        HelperResponse::RecoveryReport {
            pending: !items.is_empty(),
            checked_at_ms: now,
            items,
        }
    }

    pub(super) fn write_ledger(&self, ledger: &RecoveryLedger) -> Result<(), AppError> {
        use std::io::Write;
        let persist = || -> std::io::Result<()> {
            let mut tmp = tempfile::NamedTempFile::new_in(&self.protected_root)?;
            tmp.write_all(&serde_json::to_vec_pretty(ledger)?)?;
            tmp.as_file().sync_all()?;
            tmp.persist(self.ledger_path())?;
            Ok(())
        };
        persist().map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Recovery,
                "无法原子更新恢复记录",
            )
        })
    }

    pub(super) fn remove_ledger(&self) -> std::io::Result<()> {
        let p = self.ledger_path();
        if p.exists() {
            fs::remove_file(p)?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recovery_does_not_discard_unreadable_ledger() {
        let dir = tempfile::tempdir().unwrap();
        let controller = HelperController::new(dir.path().into()).unwrap();
        fs::write(controller.ledger_path(), b"{").unwrap();
        assert!(matches!(
            controller.check_recovery_ledger(),
            HelperResponse::RecoveryReport { pending: true, .. }
        ));
        assert_eq!(fs::read(controller.ledger_path()).unwrap(), b"{");
    }

    #[tokio::test]
    async fn second_helper_cannot_recover_a_live_session() {
        let dir = tempfile::tempdir().unwrap();
        let owner = HelperController::new(dir.path().into()).unwrap();
        let mut other = HelperController::new(dir.path().into()).unwrap();
        let lease = owner.acquire_lease().unwrap();
        assert!(matches!(
            other.handle_request(HelperRequest::CheckRecovery).await,
            HelperResponse::Error {
                error: AppError {
                    code: ErrorCode::Busy,
                    ..
                }
            }
        ));
        drop(lease);
        assert!(matches!(
            other.handle_request(HelperRequest::CheckRecovery).await,
            HelperResponse::RecoveryReport { pending: false, .. }
        ));
    }
}
