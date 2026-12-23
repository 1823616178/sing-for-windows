use super::*;

#[derive(Debug, Clone)]
pub enum Action {
    SwitchProfile(String),
    DeleteProfile(String),
    DeleteRule { row: usize, index: Option<usize> },
    RefreshHttp(String),
    Logout,
    Revoke(String, String),
    MarkRead(String),
}

impl TuiApp {
    pub(super) fn cancel_probe(&mut self) {
        if let Some(task) = self.probe_task.take() {
            task.abort();
        }
        self.probe_generation = self.probe_generation.wrapping_add(1);
        self.probing = false;
    }

    pub(super) fn confirm(&mut self, prompt: String, action: Action) {
        self.modal = Some(ModalState::Confirm { prompt, action });
    }

    pub(super) fn execute_action(&mut self, action: Action) {
        match action {
            Action::SwitchProfile(id) => self.spawn_activate_profile(id, true),
            Action::DeleteProfile(id) => self.spawn_delete_profile(id),
            Action::Logout => self.spawn_portal_logout(),
            Action::DeleteRule { row, index } => {
                let mut prefs = self.snapshot.preferences.clone();
                if let Some(i) = index {
                    if row == 4 && i < prefs.ip_routing.rules.len() {
                        prefs.ip_routing.rules.remove(i);
                    } else if row == 5 && i < prefs.app_routing.rules.len() {
                        prefs.app_routing.rules.remove(i);
                    } else {
                        return;
                    }
                } else if row == 4 {
                    prefs.ip_routing = Default::default();
                } else {
                    prefs.app_routing = Default::default();
                }
                self.rule_cursor = 0;
                self.save_preferences(prefs, "分流规则已更新，重连后生效");
            }
            Action::RefreshHttp(id) => self.refresh_preview(id, true),
            Action::Revoke(id, device) => {
                let svc = self.service.clone();
                let tx = self.bg_tx.clone();
                tokio::spawn(async move {
                    let msg = match svc.revoke_device(id, device).await {
                        Ok(()) => BgMessage::Toast("已撤销设备授权".into()),
                        Err(e) => BgMessage::Error("撤销设备失败".into(), e),
                    };
                    let _ = tx.send(msg);
                });
            }
            Action::MarkRead(id) => {
                let svc = self.service.clone();
                let tx = self.bg_tx.clone();
                tokio::spawn(async move {
                    let msg = match svc.mark_read(id).await {
                        Ok(()) => BgMessage::RefreshAccount("已将公告标为已读".into()),
                        Err(e) => BgMessage::Error("标记已读失败".into(), e),
                    };
                    let _ = tx.send(msg);
                });
            }
        }
    }

    pub(super) fn refresh_preview(&mut self, id: String, allow_http: bool) {
        self.busy_message = Some("正在重新获取配置预览…".into());
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            let msg = match svc.refresh_profile_preview(id, allow_http).await {
                Ok(preview) => BgMessage::PreviewReady {
                    preview: Box::new(preview),
                },
                Err(e) => BgMessage::Error("刷新配置失败".into(), e),
            };
            let _ = tx.send(msg);
        });
    }

    pub(super) fn mark_read(&mut self) {
        if let Some(id) = self.snapshot.portal_profile_id.clone() {
            self.confirm("将所有 SBM 公告标为已读？".into(), Action::MarkRead(id));
        } else {
            self.set_toast("请先登录 SBM");
        }
    }

    pub(super) fn load_devices(&mut self) {
        let Some(id) = self.snapshot.portal_profile_id.clone() else {
            self.set_toast("请先登录 SBM");
            return;
        };
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            let msg = match svc.portal_devices(id.clone()).await {
                Ok(devices) => BgMessage::Devices(id, devices.items),
                Err(e) => BgMessage::Error("读取设备失败".into(), e),
            };
            let _ = tx.send(msg);
        });
    }

    pub(super) fn open_offline_core(&mut self) {
        self.modal = Some(ModalState::OfflineCore(String::new()));
    }

    pub(super) fn install_offline(&mut self, path: String) {
        self.busy_message = Some("正在校验离线内核…".into());
        let svc = self.service.clone();
        let tx = self.bg_tx.clone();
        tokio::spawn(async move {
            let msg = match svc.prepare_core_offline(path).await {
                Ok(info) => BgMessage::Toast(format!("内核 v{} 已就绪", info.target_version)),
                Err(e) => BgMessage::Error("离线安装失败".into(), e),
            };
            let _ = tx.send(msg);
        });
    }

    pub fn rule_count(&self) -> usize {
        match self.settings_selected {
            4 => self.snapshot.preferences.ip_routing.rules.len(),
            5 => self.snapshot.preferences.app_routing.rules.len(),
            _ => 0,
        }
    }

    pub(super) fn edit_rule(&mut self, index: Option<usize>) {
        self.editing_rule = index;
        let prefs = &self.snapshot.preferences;
        if self.settings_selected == 4 {
            let rule = index.and_then(|i| prefs.ip_routing.rules.get(i));
            self.modal = Some(ModalState::AddIpRule {
                cidr: rule.map(|r| r.cidr.clone()).unwrap_or_default(),
                target_proxy: rule.is_some_and(|r| r.target == IpTarget::Proxy),
                focus: 0,
            });
        } else {
            let rule = index.and_then(|i| prefs.app_routing.rules.get(i));
            self.modal = Some(ModalState::AddAppRule {
                value: rule.map(|r| r.value.clone()).unwrap_or_default(),
                is_path: rule.is_some_and(|r| r.match_kind == AppMatchKind::ProcessPath),
                target: rule.map_or(AppRuleTarget::Direct, |r| r.target),
                focus: 0,
            });
        }
    }
}
