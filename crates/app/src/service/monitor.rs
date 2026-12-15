use super::*;

impl AppService {
    pub(super) async fn poll_active_session(self: Arc<Self>, session_id: String) {
        let mut interval = tokio::time::interval(std::time::Duration::from_secs(1));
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

            match self.runtime.query_status(&session_id).await {
                Ok(status) => {
                    if !status.recent_logs.is_empty() {
                        self.push_log(
                            LogLevel::Info,
                            Diagnostic::KernelEvents(status.recent_logs.len()),
                        );
                    }
                    if !status.alive {
                        // Unexpected kernel exit!
                        self.push_log(LogLevel::Error, "内核进程意外退出，正在核查并清理网络状态");
                        let stop = self
                            .runtime
                            .stop_session(&session_id, "unexpected_exit")
                            .await
                            .ok();
                        let clean = stop.as_ref().map(|s| s.network_clean).unwrap_or(false);
                        let residuals: Vec<RecoveryItem> =
                            stop.map(|s| s.residual_items).unwrap_or_default();
                        {
                            let mut inner = self.inner.lock().unwrap();
                            inner.control_api_healthy = false;
                            inner.download_bps = None;
                            inner.upload_bps = None;
                            inner.recovery_items = if !clean && residuals.is_empty() {
                                vec![cleanup_error()]
                            } else {
                                residuals
                            };
                            inner.clear_live();
                            inner.coordinator.mark_failed(None, true);
                            inner.coordinator.mark_cleanup_finished(clean);
                            inner.last_error = Some(AppError::new(
                                ErrorCode::KernelExited,
                                ErrorStage::ControlApi,
                                "内核进程异常退出，已执行清理",
                            ));
                        }
                        self.emit_snapshot();
                        break;
                    }

                    let now = Utc::now().timestamp_millis();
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
                        if status.control_api_healthy {
                            if inner.coordinator.state().phase == ConnectionPhase::ControlApiLost {
                                inner.coordinator.mark_control_api_recovered(&session_id);
                                phase_changed = true;
                            }
                            inner.control_api_healthy = true;
                            if status.download_bps.is_none() && inner.download_bps.is_some() {
                                phase_changed = true;
                            }
                            inner.download_bps = status.download_bps;
                            inner.upload_bps = status.upload_bps;
                            if let (Some(dl), Some(ul)) = (status.download_bps, status.upload_bps) {
                                if inner.traffic_history.len() >= MAX_TRAFFIC_POINTS {
                                    inner.traffic_history.pop_front();
                                }
                                inner.traffic_history.push_back(TrafficPoint {
                                    timestamp_ms: now,
                                    download_bps: dl,
                                    upload_bps: ul,
                                });
                                inner.seq += 1;
                                tick_event = Some(AppEvent::TrafficTick {
                                    seq: inner.seq,
                                    session_id: session_id.clone(),
                                    observed_at_ms: now,
                                    download_bps: dl,
                                    upload_bps: ul,
                                    elapsed_secs: status.elapsed_secs,
                                });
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
                        self.emit_snapshot();
                    } else if let Some(ev) = tick_event {
                        let _ = self.events.send(ev);
                    }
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
                            "控制接口失联，已暂停速率展示，可重新同步或断开",
                        );
                        self.emit_snapshot();
                    }
                }
            }
        }
    }
}
