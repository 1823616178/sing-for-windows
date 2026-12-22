use super::*;

// Keep failed repairs visible even if a partial netsh update removed the
// injected address before the remaining DNS servers could be restored.
pub(super) fn repair_after_exit(
    items: &mut Vec<RecoveryItem>,
    baseline: &NetworkBaseline,
    name: Option<&str>,
    luid: Option<u64>,
    dns: &[String],
) {
    if baseline.adapters.is_empty() {
        return;
    }
    if let Err(error) = repair_owned_network_residuals(baseline, name, luid, dns) {
        items.push(RecoveryItem {
            category: "network".into(),
            identifier: "repair".into(),
            description: error.user_message,
            owned_by_session: false,
            modified_externally: true,
        });
    }
}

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

        // Restore Windows system proxy BEFORE stopping sing-box so browsers stop sending
        // traffic to the closing loopback port immediately.
        let mut residual_items = Vec::new();
        if let Some(ref applied) = sess.ledger.system_proxy {
            if SystemProxyManager::windows().restore(applied).is_err() {
                residual_items.push(RecoveryItem {
                    category: "system_proxy".to_string(),
                    identifier: applied.proxy_server.clone(),
                    description: "断开时未能自动恢复 Windows 系统代理，请核查系统代理设置"
                        .to_string(),
                    owned_by_session: true,
                    modified_externally: false,
                });
            }
        }

        let graceful = sess.process.stop(GRACEFUL_STOP_TIMEOUT);
        if sess.process.is_alive() {
            residual_items.push(RecoveryItem {
                category: "process".to_string(),
                identifier: format!("pid:{}", sess.process.pid()),
                description: "断开后内核进程未能完全退出，请核查系统进程与网络状态".to_string(),
                owned_by_session: true,
                modified_externally: false,
            });
        }

        // Promptly remove plaintext runtime config & session directory.
        let _ = fs::remove_file(&sess.runtime_config_path);
        remove_dir_forcing_writable(&sess.session_dir);

        // Poll briefly for Wintun interface, routes, and DNS teardown to finish cleanly.
        if sess.proxy_mode == ProxyMode::Tun && !sess.test_no_tun {
            if !sess.process.is_alive() {
                repair_after_exit(
                    &mut residual_items,
                    &sess.baseline,
                    sess.adapter_name.as_deref(),
                    sess.adapter_luid,
                    &sess.tun_dns_servers,
                );
            }
            let mut tun_res = wait_network_restored(
                &sess.baseline,
                sess.adapter_name.as_deref(),
                sess.adapter_luid,
                &sess.tun_dns_servers,
                NETWORK_TEARDOWN_WAIT,
            )
            .unwrap_or_else(|_| {
                vec![RecoveryItem {
                    category: "network".to_string(),
                    identifier: "verify".to_string(),
                    description: "断开后未能核查 Windows 网络状态，请人工核对".to_string(),
                    owned_by_session: false,
                    modified_externally: false,
                }]
            });
            let tun_clean = tun_res.is_empty();
            residual_items.append(&mut tun_res);
            // Allow Windows NDIS/Wintun PnP teardown to settle briefly before a
            // rapid rule-switch reconnect reopens the same TUN adapter name.
            if tun_clean {
                crate::win_net::flush_windows_dns_cache();
                std::thread::sleep(TUN_POST_TEARDOWN_SETTLE);
            }
        }

        if sess.session_dir.try_exists().unwrap_or(true) {
            residual_items.push(RecoveryItem {
                category: "storage".into(),
                identifier: "session".into(),
                description: "未能删除临时会话目录".into(),
                owned_by_session: true,
                modified_externally: false,
            });
        }
        if residual_items.is_empty() && self.remove_ledger().is_err() {
            residual_items.push(RecoveryItem {
                category: if sess.proxy_mode == ProxyMode::Tun {
                    "tun_ledger"
                } else {
                    "ledger"
                }
                .into(),
                identifier: "recovery.json".into(),
                description: "未能删除恢复记录文件".into(),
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
        use windows::Win32::Foundation::{ERROR_LOCK_VIOLATION, ERROR_SHARING_VIOLATION};
        let file = self.protected_root.join("session.lock");
        let started = Instant::now();
        loop {
            reject_reparse_points(&file)?;
            let result = fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(false)
                .share_mode(0)
                .open(&file);
            match result {
                Ok(lease) => return Ok(lease),
                Err(error) => {
                    let code = error.raw_os_error();
                    let occupied = code == Some(ERROR_SHARING_VIOLATION.0 as i32)
                        || code == Some(ERROR_LOCK_VIOLATION.0 as i32);
                    if !occupied || started.elapsed() >= Duration::from_secs(6) {
                        return Err(AppError::new(
                            ErrorCode::Busy,
                            ErrorStage::Recovery,
                            "另一个助手正在使用会话目录或目录不可写",
                        )
                        .retryable(true));
                    }
                    std::thread::sleep(Duration::from_millis(50));
                }
            }
        }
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
        // Restore network access even if a locked file prevents directory cleanup.
        let mut items = Vec::new();
        if let Some(ref applied) = ledger.system_proxy {
            if proxy_guard::restore_orphan(applied).is_err() {
                items.push(RecoveryItem {
                    category: "system_proxy".into(),
                    identifier: applied.proxy_server.clone(),
                    description: "未能恢复 Windows 系统代理，请重新检查".into(),
                    owned_by_session: true,
                    modified_externally: false,
                });
            }
        }
        if sdir.exists() {
            remove_dir_forcing_writable(&sdir);
        }
        if sdir.try_exists().unwrap_or(true) {
            items.push(RecoveryItem {
                category: "storage".into(),
                identifier: "session".into(),
                description: "上次会话临时目录仍被占用，未能清理".into(),
                owned_by_session: true,
                modified_externally: false,
            });
        }
        if ledger.proxy_mode == ProxyMode::Tun {
            let baseline = ledger.network_baseline.clone().unwrap_or_default();
            repair_after_exit(
                &mut items,
                &baseline,
                ledger.adapter_name.as_deref(),
                ledger.adapter_luid,
                &ledger.tun_dns_servers,
            );
            match wait_network_restored(
                &baseline,
                ledger.adapter_name.as_deref(),
                ledger.adapter_luid,
                &ledger.tun_dns_servers,
                NETWORK_TEARDOWN_WAIT,
            ) {
                Ok(mut net_items) => items.append(&mut net_items),
                Err(_) => items.push(RecoveryItem {
                    category: "network".into(),
                    identifier: "verify".into(),
                    description: "恢复期间未能核查 Windows 网卡、路由或 DNS 状态".into(),
                    owned_by_session: false,
                    modified_externally: false,
                }),
            }
        }
        if items.is_empty() && self.remove_ledger().is_err() {
            items.push(RecoveryItem {
                category: if ledger.proxy_mode == ProxyMode::Tun {
                    "tun_ledger"
                } else {
                    "ledger"
                }
                .into(),
                identifier: "recovery.json".into(),
                description: "未能删除恢复记录文件".into(),
                owned_by_session: true,
                modified_externally: false,
            });
        }
        HelperResponse::RecoveryReport {
            pending: !items.is_empty(),
            checked_at_ms: now,
            items,
        }
    }

    pub(super) fn write_ledger(&self, ledger: &RecoveryLedger) -> Result<(), AppError> {
        persist_ledger(&self.protected_root, ledger)
    }

    pub(super) fn remove_ledger(&self) -> std::io::Result<()> {
        let p = self.ledger_path();
        if p.exists() {
            fs::remove_file(p)?;
        }
        Ok(())
    }
}

pub(super) fn persist_ledger(root: &Path, ledger: &RecoveryLedger) -> Result<(), AppError> {
    use std::io::Write;
    let persist = || -> std::io::Result<()> {
        let mut tmp = tempfile::NamedTempFile::new_in(root)?;
        tmp.write_all(&serde_json::to_vec_pretty(ledger)?)?;
        tmp.as_file().sync_all()?;
        tmp.persist(root.join("recovery.json"))?;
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn legacy_ledger_requires_tun_verification() {
        let old = serde_json::json!({"session_id":"s","profile_id":"p","revision":1,
            "kernel_pid":0,"adapter_name":"ChengliuTun","adapter_luid":123,
            "session_dir":"sessions/s","started_at_ms":0});
        let ledger: RecoveryLedger = serde_json::from_value(old).unwrap();
        assert_eq!(ledger.proxy_mode, ProxyMode::Tun);
        assert!(ledger.system_proxy.is_none());
        assert!(ledger.tun_dns_servers.is_empty());
        assert!(ledger.network_baseline.is_none());
    }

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

    #[tokio::test]
    async fn recovery_waits_for_a_finishing_helper() {
        let dir = tempfile::tempdir().unwrap();
        let owner = HelperController::new(dir.path().into()).unwrap();
        let mut other = HelperController::new(dir.path().into()).unwrap();
        let lease = owner.acquire_lease().unwrap();
        let release = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(150));
            drop(lease);
        });
        let response = other.handle_request(HelperRequest::CheckRecovery).await;
        release.join().unwrap();
        assert!(matches!(
            response,
            HelperResponse::RecoveryReport { pending: false, .. }
        ));
    }
}
