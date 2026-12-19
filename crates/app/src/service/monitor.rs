use super::*;
use std::time::Duration;

impl AppService {
    async fn finish_lost_session(&self, session_id: &str, error: AppError) {
        let mode = self
            .inner
            .lock()
            .unwrap()
            .active_proxy_mode
            .unwrap_or(ProxyMode::LocalProxy);
        let stop = self
            .runtime
            .stop_session(session_id, "unexpected_exit")
            .await;
        let (clean, residuals) = match stop {
            Ok(info) => (
                info.network_clean && info.residual_items.is_empty(),
                info.residual_items,
            ),
            // The pipe is gone. Check the journal after dropping the dead helper,
            // without prompting for elevation from the background monitor.
            Err(_) if mode == ProxyMode::LocalProxy => match self.runtime.check_recovery().await {
                Ok((pending, _, items)) => (!pending && items.is_empty(), items),
                Err(_) => (false, vec![]),
            },
            Err(_) => (false, vec![]),
        };
        {
            let mut inner = self.inner.lock().unwrap();
            inner.clear_live();
            inner.recovery_items = if !clean && residuals.is_empty() {
                vec![fallback_cleanup_item(mode)]
            } else {
                residuals
            };
            inner.coordinator.mark_failed(None, true);
            inner.coordinator.mark_cleanup_finished(clean);
            inner.last_error = Some(error);
        }
        self.emit_snapshot();
    }

    pub(super) async fn poll_active_session(self: Arc<Self>, session_id: String) {
        let mut interval = tokio::time::interval(Duration::from_secs(1));
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

        loop {
            interval.tick().await;
            let _permit = self.lifecycle.lock().await;
            let still_active = {
                let inner = self.inner.lock().unwrap();
                inner.coordinator.state().active_session_id.as_deref() == Some(session_id.as_str())
                    && matches!(
                        inner.coordinator.state().phase,
                        ConnectionPhase::Connected | ConnectionPhase::ControlApiLost
                    )
            };
            if !still_active {
                break;
            }

            match self.runtime.poll_status(&session_id).await {
                Ok(status) => {
                    self.push_kernel_lines_with_levels(
                        &status.recent_log_lines,
                        &status.recent_logs,
                    );
                    if status.dropped_log_lines > 0 {
                        self.push_log(
                            LogLevel::Warn,
                            Diagnostic::KernelLinesDropped(status.dropped_log_lines),
                        );
                    }
                    if !status.alive {
                        self.push_log(
                            LogLevel::Error,
                            Diagnostic::KernelExited(
                                status.exit_code,
                                status.recent_error_kinds.clone(),
                            ),
                        );
                        self.finish_lost_session(
                            &session_id,
                            AppError::new(
                                ErrorCode::KernelExited,
                                ErrorStage::ControlApi,
                                "代理核心异常退出，已自动清理网络设置",
                            ),
                        )
                        .await;
                        break;
                    }

                    let now = Utc::now().timestamp_millis();
                    let session_healthy = status.control_api_healthy && status.network_healthy;
                    let mut phase_changed = false;
                    let mut tick_event = None;
                    {
                        let mut inner = self.inner.lock().unwrap();
                        inner.elapsed_secs = status.elapsed_secs;
                        if let Some(node) = status.active_node {
                            if !node.is_empty() {
                                if inner.active_node.as_ref() != Some(&node) {
                                    phase_changed = true;
                                }
                                inner.active_node = Some(node);
                            }
                        }
                        if let Some(mode) = status.routing_mode {
                            if inner.active_routing_mode != Some(mode) {
                                phase_changed = true;
                                inner.active_routing_mode = Some(mode);
                            }
                        }
                        if inner.system_proxy_active != status.system_proxy_active {
                            phase_changed = true;
                            inner.system_proxy_active = status.system_proxy_active;
                        }
                        if session_healthy {
                            if inner.coordinator.state().phase == ConnectionPhase::ControlApiLost {
                                inner.coordinator.mark_control_api_recovered(&session_id);
                                phase_changed = true;
                            }
                            inner.control_api_healthy = true;
                            let observed = status.traffic_observed_at_ms.unwrap_or(now);
                            let sample = status
                                .download_bps
                                .zip(status.upload_bps)
                                .filter(|_| now.saturating_sub(observed) < 3000);
                            let previous = inner.traffic_history.back().map(|p| p.timestamp_ms);
                            if let Some((dl, ul)) = sample {
                                inner.download_bps = Some(dl);
                                inner.upload_bps = Some(ul);
                                if previous != Some(observed) {
                                    inner.traffic_history.retain(|p| {
                                        p.timestamp_ms <= observed
                                            && observed.saturating_sub(p.timestamp_ms) < 60_000
                                    });
                                    if inner.traffic_history.len() >= MAX_TRAFFIC_POINTS {
                                        inner.traffic_history.pop_front();
                                    }
                                    inner.traffic_history.push_back(TrafficPoint {
                                        timestamp_ms: observed,
                                        download_bps: dl,
                                        upload_bps: ul,
                                    });
                                    inner.seq += 1;
                                    tick_event = Some(AppEvent::TrafficTick {
                                        seq: inner.seq,
                                        session_id: session_id.clone(),
                                        observed_at_ms: observed,
                                        download_bps: dl,
                                        upload_bps: ul,
                                        elapsed_secs: status.elapsed_secs,
                                    });
                                }
                            } else {
                                phase_changed |= inner.download_bps.is_some();
                                inner.download_bps = None;
                                inner.upload_bps = None;
                            }
                        } else {
                            if inner.coordinator.state().phase == ConnectionPhase::Connected {
                                inner.coordinator.mark_control_api_lost(&session_id);
                                phase_changed = true;
                            }
                            inner.control_api_healthy = false;
                            inner.download_bps = None;
                            inner.upload_bps = None;
                        }
                    }
                    if phase_changed {
                        if !status.network_healthy {
                            self.push_log(
                                LogLevel::Warn,
                                "检测到全局网卡（TUN）、路由或 DNS 异常，已暂停测速和切换节点",
                            );
                        } else if !status.control_api_healthy {
                            self.push_log(
                                LogLevel::Warn,
                                "与代理核心暂时失去联系，网速展示已暂停，请点击「重新同步」或「断开连接」",
                            );
                        }
                        self.emit_snapshot();
                    } else if let Some(ev) = tick_event {
                        let _ = self.events.send(ev);
                    }
                }
                Err(error) if error.code == ErrorCode::IpcDisconnected => {
                    self.push_log(LogLevel::Error, "后台助手通信意外中断，正在检查并还原网络设置");
                    self.finish_lost_session(&session_id, error).await;
                    break;
                }
                Err(_) => {
                    let changed = {
                        let mut inner = self.inner.lock().unwrap();
                        let was_connected =
                            inner.coordinator.state().phase == ConnectionPhase::Connected;
                        inner.coordinator.mark_control_api_lost(&session_id);
                        inner.control_api_healthy = false;
                        inner.download_bps = None;
                        inner.upload_bps = None;
                        was_connected
                    };
                    if changed {
                        self.push_log(
                            LogLevel::Warn,
                            "与代理核心暂时失去联系，网速展示已暂停，请点击「重新同步」或「断开连接」",
                        );
                        self.emit_snapshot();
                    }
                }
            }
        }
    }
}
