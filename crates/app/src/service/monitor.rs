use super::*;
use chengliu_contract::KernelErrorKind;
use std::collections::BTreeMap;
use std::time::{Duration, Instant};

const KERNEL_INFO_COALESCE_WINDOW: Duration = Duration::from_secs(60);
const KERNEL_INFO_FLUSH_THRESHOLD: usize = 200;
const KERNEL_WARN_COALESCE_WINDOW: Duration = Duration::from_secs(15);
const KERNEL_ERR_COALESCE_WINDOW: Duration = Duration::from_secs(10);

impl AppService {
    pub(super) async fn poll_active_session(self: Arc<Self>, session_id: String) {
        let mut interval = tokio::time::interval(Duration::from_secs(1));
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

        // Coalesce high-frequency kernel stdout markers in RAM so routine chatter never floods
        // the 500-entry ring buffer or wakes UI streams every second.
        let mut pending_info = 0usize;
        let mut pending_warn = 0usize;
        let mut pending_err = 0usize;
        let mut pending_err_kinds: BTreeMap<KernelErrorKind, usize> = BTreeMap::new();
        let mut last_info_flush = Instant::now();
        let mut last_warn_flush: Option<Instant> = None;
        let mut last_err_flush: Option<Instant> = None;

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
                    for marker in &status.recent_logs {
                        match marker.as_str() {
                            "ERROR" => pending_err += 1,
                            "WARN" => pending_warn += 1,
                            _ => pending_info += 1,
                        }
                    }
                    for &kind in &status.recent_error_kinds {
                        *pending_err_kinds.entry(kind).or_insert(0) += 1;
                    }
                    let tick_now = Instant::now();
                    if pending_err > 0
                        && (!status.alive
                            || last_err_flush
                                .is_none_or(|t| tick_now.duration_since(t) >= KERNEL_ERR_COALESCE_WINDOW))
                    {
                        let mut summary: Vec<(KernelErrorKind, usize)> =
                            pending_err_kinds.iter().map(|(&k, &c)| (k, c)).collect();
                        summary.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
                        self.push_log(
                            LogLevel::Error,
                            Diagnostic::KernelErrors(pending_err, summary),
                        );
                        pending_err = 0;
                        pending_err_kinds.clear();
                        last_err_flush = Some(tick_now);
                    }
                    if pending_warn > 0
                        && (!status.alive
                            || last_warn_flush
                                .is_none_or(|t| tick_now.duration_since(t) >= KERNEL_WARN_COALESCE_WINDOW))
                    {
                        self.push_log(LogLevel::Warn, Diagnostic::KernelWarnings(pending_warn));
                        pending_warn = 0;
                        last_warn_flush = Some(tick_now);
                    }
                    if pending_info > 0
                        && (pending_info >= KERNEL_INFO_FLUSH_THRESHOLD
                            || tick_now.duration_since(last_info_flush) >= KERNEL_INFO_COALESCE_WINDOW)
                    {
                        self.push_log(LogLevel::Info, Diagnostic::KernelEvents(pending_info));
                        pending_info = 0;
                        last_info_flush = tick_now;
                    }
                    if !status.alive {
                        // Unexpected kernel exit!
                        let mode = {
                            let inner = self.inner.lock().unwrap();
                            inner.active_proxy_mode.unwrap_or(ProxyMode::LocalProxy)
                        };
                        self.push_log(
                            LogLevel::Error,
                            Diagnostic::KernelExited(
                                status.exit_code,
                                status.recent_error_kinds.clone(),
                            ),
                        );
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
                                vec![fallback_cleanup_item(mode)]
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
