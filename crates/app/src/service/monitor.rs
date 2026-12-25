use super::*;
use std::time::{Duration, Instant};

const AUTO_RECONNECT_UNHEALTHY_TICKS: u8 = 3;
const AUTO_RECONNECT_WINDOW: Duration = Duration::from_secs(300);
const AUTO_RECONNECT_STABLE_RESET_SECS: u64 = 60;
const REACHABILITY_PROBE_INTERVAL: Duration = Duration::from_secs(15);

/// Compute the backoff delay before an automatic TUN/network self-heal reconnect.
/// Returns `None` once 3 attempts have already been made inside the 5-minute window.
fn auto_reconnect_delay(attempts: u32, since_last: Option<Duration>) -> Option<(u32, Duration)> {
    let effective_attempts = if since_last.is_some_and(|d| d >= AUTO_RECONNECT_WINDOW) {
        0
    } else {
        attempts
    };
    let delay = match effective_attempts {
        0 => Duration::from_secs(5),
        1 => Duration::from_secs(15),
        2 => Duration::from_secs(30),
        _ => return None,
    };
    Some((effective_attempts + 1, delay))
}

fn reconnect_after_route_loss(
    svc: Arc<AppService>,
    session_id: String,
    profile_id: String,
    revision: u64,
) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>> {
    Box::pin(async move {
        if let Err(err) = svc.disconnect(Some(session_id)).await {
            svc.push_log(
                LogLevel::Error,
                Diagnostic::AutoReconnectDisconnectFailure(err.code),
            );
            return;
        }
        if let Err(err) = svc.connect(profile_id, revision).await {
            svc.push_log(
                LogLevel::Error,
                Diagnostic::AutoReconnectFailure(err.code),
            );
        }
    })
}

// Merge a delayed poll once, without replaying its peaks as current speeds.
fn append_traffic(history: &mut VecDeque<TrafficPoint>, point: TrafficPoint, now: i64) -> bool {
    let stamp = point.timestamp_ms;
    if !(-1000..60_000).contains(&now.saturating_sub(stamp)) {
        return false;
    }
    if history
        .back()
        .is_some_and(|p| p.timestamp_ms > now.saturating_add(1000))
    {
        // A backward system time adjustment must not block the new stream.
        history.clear();
    }
    while history
        .front()
        .is_some_and(|p| now.saturating_sub(p.timestamp_ms) >= 60_000)
    {
        history.pop_front();
    }
    if history.back().is_some_and(|p| p.timestamp_ms >= stamp) {
        return false;
    }
    if history.len() >= MAX_TRAFFIC_POINTS {
        history.pop_front();
    }
    history.push_back(point);
    true
}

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
        let mut network_unhealthy_ticks: u8 = 0;
        let mut reconnect_exhausted_logged = false;
        let mut last_reachability_probe: Option<(String, Instant)> = None;

        loop {
            interval.tick().await;
            let epoch_before = {
                // Never hold `lifecycle` across a status IPC; yield immediately when a
                // user-initiated command (e.g. select_node / disconnect) is already running.
                let Ok(_busy_check) = self.lifecycle.try_lock() else {
                    continue;
                };
                let inner = self.inner.lock().unwrap();
                let still_active =
                    inner.coordinator.state().active_session_id.as_deref() == Some(session_id.as_str())
                        && matches!(
                            inner.coordinator.state().phase,
                            ConnectionPhase::Connected | ConnectionPhase::ControlApiLost
                        );
                if !still_active {
                    break;
                }
                inner.control_epoch
            };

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
                        let _permit = self.lifecycle.lock().await;
                        let still_owner = self
                            .inner
                            .lock()
                            .unwrap()
                            .coordinator
                            .state()
                            .active_session_id
                            .as_deref()
                            == Some(session_id.as_str());
                        if !still_owner {
                            break;
                        }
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
                    let mut probe_node = None;
                    {
                        let mut inner = self.inner.lock().unwrap();
                        let still_active =
                            inner.coordinator.state().active_session_id.as_deref()
                                == Some(session_id.as_str())
                                && matches!(
                                    inner.coordinator.state().phase,
                                    ConnectionPhase::Connected | ConnectionPhase::ControlApiLost
                                );
                        if !still_active {
                            break;
                        }
                        // A concurrent select_node / set_routing_mode / resync_session superseded
                        // this in-flight poll; skip applying stale node or phase fields.
                        if inner.control_epoch != epoch_before {
                            continue;
                        }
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
                            if !cfg!(target_os = "linux")
                                && inner.reachability != ReachabilityState::Available
                            {
                                inner.reachability = ReachabilityState::Available;
                                phase_changed = true;
                            }
                            if status.elapsed_secs >= AUTO_RECONNECT_STABLE_RESET_SECS {
                                inner.auto_reconnect_attempts = 0;
                            }
                            network_unhealthy_ticks = 0;
                            reconnect_exhausted_logged = false;
                            let should_probe = inner.active_node.as_ref().is_some_and(|node| {
                                !node.is_empty()
                                    && last_reachability_probe.as_ref().is_none_or(
                                        |(probed_node, probed_at)| {
                                            probed_node != node
                                                || probed_at.elapsed()
                                                    >= REACHABILITY_PROBE_INTERVAL
                                        },
                                    )
                            });
                            if cfg!(target_os = "linux") && should_probe {
                                probe_node = inner.active_node.clone();
                            }
                            let observed = status.traffic_observed_at_ms.unwrap_or(now);
                            let sample = status
                                .download_bps
                                .zip(status.upload_bps)
                                .filter(|_| (-1000..3000).contains(&now.saturating_sub(observed)));
                            let mut earlier_traffic = status.earlier_traffic;
                            earlier_traffic.retain(|p| {
                                (sample.is_none() || p.timestamp_ms < observed)
                                    && append_traffic(&mut inner.traffic_history, p.clone(), now)
                            });
                            for point in &earlier_traffic {
                                inner.traffic_totals.add_sample(point);
                            }
                            if let Some((dl, ul)) = sample {
                                inner.download_bps = Some(dl);
                                inner.upload_bps = Some(ul);
                                let point = TrafficPoint {
                                    timestamp_ms: observed,
                                    download_bps: dl,
                                    upload_bps: ul,
                                };
                                if append_traffic(&mut inner.traffic_history, point.clone(), now) {
                                    inner.traffic_totals.add_sample(&point);
                                    inner.seq += 1;
                                    tick_event = Some(AppEvent::TrafficTick {
                                        seq: inner.seq,
                                        session_id: session_id.clone(),
                                        observed_at_ms: observed,
                                        download_bps: dl,
                                        upload_bps: ul,
                                        earlier_traffic,
                                        elapsed_secs: status.elapsed_secs,
                                    });
                                }
                            } else {
                                phase_changed |=
                                    inner.download_bps.is_some() || !earlier_traffic.is_empty();
                                inner.download_bps = None;
                                inner.upload_bps = None;
                            }
                        } else {
                            last_reachability_probe = None;
                            if inner.coordinator.state().phase == ConnectionPhase::Connected {
                                inner.coordinator.mark_control_api_lost(&session_id);
                                phase_changed = true;
                            }
                            inner.control_api_healthy = status.control_api_healthy;
                            if inner.reachability != ReachabilityState::Unreachable {
                                inner.reachability = ReachabilityState::Unreachable;
                                phase_changed = true;
                            }
                            inner.download_bps = None;
                            inner.upload_bps = None;
                            if !status.network_healthy {
                                network_unhealthy_ticks = network_unhealthy_ticks.saturating_add(1);
                                inner.last_error = Some(AppError::new(
                                    ErrorCode::ControlApiLost,
                                    ErrorStage::ControlApi,
                                    "检测到全局网卡（TUN）或策略路由失效，代理流量可能已绕过 TUN",
                                ));
                            } else {
                                network_unhealthy_ticks = 0;
                            }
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

                    if let Some(node) = probe_node {
                        last_reachability_probe = Some((node.clone(), Instant::now()));
                        let probed = self
                            .runtime
                            .probe_nodes(&session_id, vec![node.clone()])
                            .await;
                        let observed = match probed {
                            Ok(delays) if delays.first().is_some_and(|delay| delay.is_some()) => {
                                ReachabilityState::Available
                            }
                            Ok(_) => ReachabilityState::Unreachable,
                            Err(_) => ReachabilityState::Unchecked,
                        };
                        let changed = {
                            let mut inner = self.inner.lock().unwrap();
                            let still_current =
                                inner.coordinator.state().active_session_id.as_deref()
                                    == Some(session_id.as_str())
                                    && matches!(
                                        inner.coordinator.state().phase,
                                        ConnectionPhase::Connected
                                            | ConnectionPhase::ControlApiLost
                                    )
                                    && inner.control_epoch == epoch_before
                                    && inner.active_node.as_deref() == Some(node.as_str());
                            if still_current && inner.reachability != observed {
                                inner.reachability = observed;
                                true
                            } else {
                                false
                            }
                        };
                        if changed {
                            self.emit_snapshot();
                        }
                    }

                    if !status.network_healthy
                        && network_unhealthy_ticks >= AUTO_RECONNECT_UNHEALTHY_TICKS
                    {
                        let reconnect_plan = {
                            let mut inner = self.inner.lock().unwrap();
                            let still_owner = inner.coordinator.state().active_session_id.as_deref()
                                == Some(session_id.as_str());
                            let route_self_heal_enabled = inner.preferences.auto_reconnect
                                || (cfg!(target_os = "linux")
                                    && inner.active_proxy_mode == Some(ProxyMode::Tun));
                            if still_owner && route_self_heal_enabled {
                                let since_last = inner.last_auto_reconnect_at.map(|t| t.elapsed());
                                let target = inner.index.active_profile_id.clone().and_then(|pid| {
                                    inner
                                        .index
                                        .profiles
                                        .iter()
                                        .find(|p| p.id == pid)
                                        .map(|p| (pid, p.current_revision))
                                });
                                match (
                                    target,
                                    auto_reconnect_delay(inner.auto_reconnect_attempts, since_last),
                                ) {
                                    (Some((pid, rev)), Some((next_attempt, delay))) => {
                                        inner.auto_reconnect_attempts = next_attempt;
                                        inner.last_auto_reconnect_at = Some(Instant::now());
                                        Some(Ok((pid, rev, next_attempt, delay)))
                                    }
                                    (Some(_), None) => Some(Err(())),
                                    (None, _) => None,
                                }
                            } else {
                                None
                            }
                        };

                        match reconnect_plan {
                            Some(Ok((pid, rev, attempt, delay))) => {
                                self.push_log(
                                    LogLevel::Warn,
                                    Diagnostic::AutoReconnect(delay.as_secs(), attempt),
                                );
                                self.emit_snapshot();
                                tokio::time::sleep(delay).await;

                                let still_owner = self
                                    .inner
                                    .lock()
                                    .unwrap()
                                    .coordinator
                                    .state()
                                    .active_session_id
                                    .as_deref()
                                    == Some(session_id.as_str());
                                if !still_owner {
                                    break;
                                }
                                reconnect_after_route_loss(
                                    Arc::clone(&self),
                                    session_id.clone(),
                                    pid,
                                    rev,
                                )
                                .await;
                                break;
                            }
                            Some(Err(())) if !reconnect_exhausted_logged => {
                                reconnect_exhausted_logged = true;
                                self.push_log(
                                    LogLevel::Error,
                                    "5 分钟内自动重建连接次数已达上限，请检查系统网络或 systemd-networkd 配置后手动重连",
                                );
                                self.emit_snapshot();
                            }
                            _ => {}
                        }
                    }
                }
                Err(error) if error.code == ErrorCode::Busy => {
                    continue;
                }
                Err(error) if error.code == ErrorCode::IpcDisconnected => {
                    let _permit = self.lifecycle.lock().await;
                    let still_owner = self
                        .inner
                        .lock()
                        .unwrap()
                        .coordinator
                        .state()
                        .active_session_id
                        .as_deref()
                        == Some(session_id.as_str());
                    if !still_owner {
                        break;
                    }
                    self.push_log(
                        LogLevel::Error,
                        "后台助手通信意外中断，正在检查并还原网络设置",
                    );
                    self.finish_lost_session(&session_id, error).await;
                    break;
                }
                Err(_) => {
                    let changed = {
                        let mut inner = self.inner.lock().unwrap();
                        let still_active =
                            inner.coordinator.state().active_session_id.as_deref()
                                == Some(session_id.as_str())
                                && matches!(
                                    inner.coordinator.state().phase,
                                    ConnectionPhase::Connected | ConnectionPhase::ControlApiLost
                                );
                        if !still_active {
                            break;
                        }
                        if inner.control_epoch != epoch_before {
                            continue;
                        }
                        let was_connected =
                            inner.coordinator.state().phase == ConnectionPhase::Connected;
                        inner.coordinator.mark_control_api_lost(&session_id);
                        inner.control_api_healthy = false;
                        inner.reachability = ReachabilityState::Unreachable;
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

#[cfg(test)]
mod traffic_tests {
    use super::*;

    #[test]
    fn delayed_points_keep_order_and_expire_by_time() {
        let mut history = VecDeque::new();
        let sample = |timestamp_ms| TrafficPoint {
            timestamp_ms,
            download_bps: 4096,
            upload_bps: 128,
        };
        for n in 0..70 {
            assert!(append_traffic(&mut history, sample(1000 + n * 500), 36000));
        }
        assert_eq!(history.len(), MAX_TRAFFIC_POINTS);
        assert!(!append_traffic(&mut history, sample(35500), 36000));
        assert!(!append_traffic(&mut history, sample(34500), 36000));
        assert!(!append_traffic(&mut history, sample(50000), 36000));
        assert!(append_traffic(&mut history, sample(95000), 95000));
        assert_eq!(history.len(), 2);
        assert_eq!(history[0].timestamp_ms, 35500);
        assert!(append_traffic(&mut history, sample(2000), 2000));
        assert_eq!(history.len(), 1);
    }

    #[test]
    fn auto_reconnect_backoff_caps_attempts_within_window_and_resets_after_cooldown() {
        assert_eq!(auto_reconnect_delay(0, None), Some((1, Duration::from_secs(5))));
        assert_eq!(
            auto_reconnect_delay(1, Some(Duration::from_secs(10))),
            Some((2, Duration::from_secs(15)))
        );
        assert_eq!(
            auto_reconnect_delay(2, Some(Duration::from_secs(20))),
            Some((3, Duration::from_secs(30)))
        );
        assert_eq!(
            auto_reconnect_delay(3, Some(Duration::from_secs(60))),
            None
        );
        assert_eq!(
            auto_reconnect_delay(3, Some(AUTO_RECONNECT_WINDOW)),
            Some((1, Duration::from_secs(5)))
        );
    }
}
