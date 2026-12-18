use chengliu_contract::{AppError, ConnectionPhase, ErrorCode, ErrorStage};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SessionCommand {
    Connect {
        operation_id: String,
        session_id: String,
    },
    Cancel {
        operation_id: String,
    },
    Disconnect {
        session_id: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionState {
    pub phase: ConnectionPhase,
    pub active_operation_id: Option<String>,
    pub active_session_id: Option<String>,
    pub cleanup_required: bool,
    pub recovery_pending: bool,
}

impl Default for SessionState {
    fn default() -> Self {
        Self {
            phase: ConnectionPhase::Disconnected,
            active_operation_id: None,
            active_session_id: None,
            cleanup_required: false,
            recovery_pending: false,
        }
    }
}

/// Pure deterministic coordinator enforcing concurrency, cancellation, and stale-callback safety.
#[derive(Debug, Default, Clone)]
pub struct SessionCoordinator {
    state: SessionState,
    cancelled_ops: Vec<String>,
}

impl SessionCoordinator {
    pub fn state(&self) -> &SessionState {
        &self.state
    }

    pub fn set_prerequisites(
        &mut self,
        core_ready: bool,
        profile_ready: bool,
        profile_valid: bool,
    ) {
        if self.state.recovery_pending {
            self.state.phase = ConnectionPhase::RecoveryPending;
            return;
        }
        if matches!(
            self.state.phase,
            ConnectionPhase::Preparing
                | ConnectionPhase::AwaitingElevation
                | ConnectionPhase::Starting
                | ConnectionPhase::Connected
                | ConnectionPhase::ControlApiLost
                | ConnectionPhase::Disconnecting
        ) {
            return;
        }
        if !core_ready {
            self.state.phase = ConnectionPhase::MissingCore;
        } else if !profile_ready {
            self.state.phase = ConnectionPhase::MissingProfile;
        } else if !profile_valid {
            self.state.phase = ConnectionPhase::ProfileNeedsReview;
        } else if self.state.phase != ConnectionPhase::Failed {
            self.state.phase = ConnectionPhase::Disconnected;
        }
    }

    pub fn mark_recovery_pending(&mut self, pending: bool) {
        if self.state.active_session_id.is_some() {
            return;
        }
        self.state.recovery_pending = pending;
        if pending {
            self.state.phase = ConnectionPhase::RecoveryPending;
            self.state.active_operation_id = None;
            self.state.active_session_id = None;
            self.state.cleanup_required = false;
        } else if self.state.phase == ConnectionPhase::RecoveryPending {
            self.state.phase = ConnectionPhase::Disconnected;
        }
    }

    /// Begin a connect attempt. Idempotent if a connect is already in progress (returns existing op_id).
    /// Rejects if disconnecting, recovery pending, or prior failure cleanup has not finished.
    pub fn begin_connect(
        &mut self,
        new_operation_id: String,
        new_session_id: String,
    ) -> Result<(String, bool), AppError> {
        if self.state.recovery_pending || self.state.phase == ConnectionPhase::RecoveryPending {
            return Err(AppError::new(
                ErrorCode::RecoveryPending,
                ErrorStage::Recovery,
                "上次异常退出后仍有未还原的网络设置，请先点击「重新检查」",
            ));
        }
        if self.state.cleanup_required {
            return Err(AppError::new(
                ErrorCode::Busy,
                ErrorStage::Disconnect,
                "正在清理上次连接的网络设置，请稍等几秒再试",
            ));
        }
        match self.state.phase {
            ConnectionPhase::Preparing
            | ConnectionPhase::AwaitingElevation
            | ConnectionPhase::Starting => {
                // Idempotent reuse of in-flight connect operation (01-product.md concurrency rule).
                let existing = self
                    .state
                    .active_operation_id
                    .clone()
                    .unwrap_or(new_operation_id);
                return Ok((existing, false));
            }
            ConnectionPhase::Connected => {
                let existing = self
                    .state
                    .active_operation_id
                    .clone()
                    .unwrap_or(new_operation_id);
                return Ok((existing, false));
            }
            ConnectionPhase::Disconnecting => {
                return Err(AppError::new(
                    ErrorCode::Busy,
                    ErrorStage::Disconnect,
                    "正在断开连接并还原网络，请稍候",
                ));
            }
            ConnectionPhase::MissingCore => {
                return Err(AppError::new(
                    ErrorCode::CoreMissing,
                    ErrorStage::Core,
                    "请先安装代理核心（sing-box）再连接",
                ));
            }
            ConnectionPhase::MissingProfile => {
                return Err(AppError::new(
                    ErrorCode::ProfileNotFound,
                    ErrorStage::Import,
                    "请先登录账号或导入一份配置文件",
                ));
            }
            ConnectionPhase::ProfileNeedsReview => {
                return Err(AppError::new(
                    ErrorCode::WhitelistBlocked,
                    ErrorStage::Check,
                    "当前配置尚未通过分流规则准备和可用性检查，请先刷新配置",
                ));
            }
            ConnectionPhase::ControlApiLost => {
                return Err(AppError::new(
                    ErrorCode::ControlApiLost,
                    ErrorStage::ControlApi,
                    "与代理核心暂时失去联系，请先点击「重新同步」或「断开连接」",
                ));
            }
            ConnectionPhase::Disconnected | ConnectionPhase::Failed => {}
            ConnectionPhase::RecoveryPending => unreachable!(),
        }

        self.state.phase = ConnectionPhase::Preparing;
        self.state.active_operation_id = Some(new_operation_id.clone());
        self.state.active_session_id = Some(new_session_id);
        Ok((new_operation_id, true))
    }

    pub fn advance_to_elevation(&mut self, operation_id: &str) -> Result<(), AppError> {
        self.ensure_current_op(operation_id)?;
        self.state.phase = ConnectionPhase::AwaitingElevation;
        Ok(())
    }

    pub fn advance_to_starting(&mut self, operation_id: &str) -> Result<(), AppError> {
        self.ensure_current_op(operation_id)?;
        self.state.phase = ConnectionPhase::Starting;
        Ok(())
    }

    pub fn mark_connected(&mut self, operation_id: &str, session_id: &str) -> Result<(), AppError> {
        self.ensure_current_op(operation_id)?;
        if self.state.active_session_id.as_deref() != Some(session_id) {
            return Err(AppError::new(
                ErrorCode::OperationCancelled,
                ErrorStage::Readiness,
                "会话已过期，忽略迟到的连接回调",
            ));
        }
        self.state.phase = ConnectionPhase::Connected;
        self.state.active_operation_id = None;
        Ok(())
    }

    pub fn cancel(&mut self, operation_id: &str) -> bool {
        if self.state.active_operation_id.as_deref() == Some(operation_id)
            && matches!(
                self.state.phase,
                ConnectionPhase::Preparing
                    | ConnectionPhase::AwaitingElevation
                    | ConnectionPhase::Starting
            )
        {
            self.cancelled_ops.push(operation_id.to_string());
            if self.cancelled_ops.len() > 64 {
                self.cancelled_ops.remove(0);
            }
            self.state.active_operation_id = None;
            self.state.active_session_id = None;
            self.state.phase = ConnectionPhase::Disconnected;
            return true;
        }
        false
    }

    pub fn is_cancelled(&self, operation_id: &str) -> bool {
        self.cancelled_ops.iter().any(|id| id == operation_id)
    }

    pub fn begin_disconnect(&mut self, session_id: &str) -> Result<bool, AppError> {
        if self.state.phase == ConnectionPhase::Disconnecting {
            return Ok(false);
        }
        if self.state.active_session_id.as_deref() != Some(session_id) {
            // Stale session disconnect must NOT stop a newer session (02-architecture.md).
            return Ok(false);
        }
        self.state.phase = ConnectionPhase::Disconnecting;
        self.state.active_operation_id = None;
        Ok(true)
    }

    pub fn finish_disconnect(&mut self, session_id: &str, network_clean: bool) {
        if self.state.active_session_id.as_deref() == Some(session_id)
            || self.state.phase == ConnectionPhase::Disconnecting
        {
            self.state.active_session_id = None;
            self.state.active_operation_id = None;
            self.state.cleanup_required = false;
            if network_clean {
                self.state.phase = ConnectionPhase::Disconnected;
            } else {
                self.state.recovery_pending = true;
                self.state.phase = ConnectionPhase::RecoveryPending;
            }
        }
    }

    pub fn mark_control_api_lost(&mut self, session_id: &str) {
        if self.state.active_session_id.as_deref() == Some(session_id)
            && self.state.phase == ConnectionPhase::Connected
        {
            self.state.phase = ConnectionPhase::ControlApiLost;
        }
    }

    pub fn mark_control_api_recovered(&mut self, session_id: &str) {
        if self.state.active_session_id.as_deref() == Some(session_id)
            && self.state.phase == ConnectionPhase::ControlApiLost
        {
            self.state.phase = ConnectionPhase::Connected;
        }
    }

    pub fn mark_failed(&mut self, operation_id: Option<&str>, needs_cleanup: bool) {
        if let Some(op) = operation_id {
            if self.is_cancelled(op) {
                return;
            }
        }
        self.state.active_operation_id = None;
        self.state.active_session_id = None;
        self.state.cleanup_required = needs_cleanup;
        self.state.phase = ConnectionPhase::Failed;
    }

    pub fn mark_cleanup_finished(&mut self, network_clean: bool) {
        self.state.cleanup_required = false;
        if !network_clean {
            self.state.recovery_pending = true;
            self.state.phase = ConnectionPhase::RecoveryPending;
        }
    }

    fn ensure_current_op(&self, operation_id: &str) -> Result<(), AppError> {
        if self.is_cancelled(operation_id)
            || self.state.active_operation_id.as_deref() != Some(operation_id)
        {
            return Err(AppError::new(
                ErrorCode::OperationCancelled,
                ErrorStage::Privilege,
                "操作已取消，已忽略迟到的回调",
            ));
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn w01_cancel_blocks_late_elevation_and_stale_disconnect() {
        let mut sm = SessionCoordinator::default();
        let (op1, started) = sm.begin_connect("op-1".into(), "s-1".into()).unwrap();
        assert!(started);
        assert_eq!(op1, "op-1");

        // Duplicate connect reuses op-1
        let (dup, started2) = sm.begin_connect("op-dup".into(), "s-dup".into()).unwrap();
        assert!(!started2);
        assert_eq!(dup, "op-1");

        sm.advance_to_elevation("op-1").unwrap();
        assert!(sm.cancel("op-1"));
        assert_eq!(sm.state().phase, ConnectionPhase::Disconnected);

        // Late callback from op-1 MUST be rejected
        let late = sm.advance_to_starting("op-1").unwrap_err();
        assert_eq!(late.code, ErrorCode::OperationCancelled);

        // Start a new session s-2
        let (op2, _) = sm.begin_connect("op-2".into(), "s-2".into()).unwrap();
        sm.advance_to_starting(&op2).unwrap();
        sm.mark_connected(&op2, "s-2").unwrap();

        // Stale disconnect for s-1 must NOT touch s-2
        assert!(!sm.begin_disconnect("s-1").unwrap());
        assert_eq!(sm.state().phase, ConnectionPhase::Connected);
    }

    #[test]
    fn failed_start_requires_cleanup_before_retry() {
        let mut sm = SessionCoordinator::default();
        let (op1, _) = sm.begin_connect("op-1".into(), "s-1".into()).unwrap();
        sm.mark_failed(Some(&op1), true);
        let err = sm.begin_connect("op-2".into(), "s-2".into()).unwrap_err();
        assert_eq!(err.code, ErrorCode::Busy);

        sm.mark_cleanup_finished(true);
        let (op2, started) = sm.begin_connect("op-2".into(), "s-2".into()).unwrap();
        assert!(started);
        assert_eq!(op2, "op-2");
    }
}
