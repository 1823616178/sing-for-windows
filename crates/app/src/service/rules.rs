use super::*;

impl AppService {
    /// Stage all remote rule sets for a previewed config and run controlled `sing-box check`.
    /// Consent is bound to `consent_raw_sha256`: if content changed, consent is invalidated!
    pub async fn stage_rules(
        &self,
        preview_id: String,
        consent_raw_sha256: String,
        consent_http_rules: bool,
    ) -> Result<StageResult, AppError> {
        let preview = {
            let inner = self.inner.lock().unwrap();
            let p = inner.previews.get(&preview_id).ok_or_else(|| {
                AppError::new(
                    ErrorCode::RuleSetConsentStale,
                    ErrorStage::RuleStage,
                    "预览已过期，请重新导入或刷新配置",
                )
            })?;
            if p.analyzed.raw_sha256 != consent_raw_sha256 {
                return Err(AppError::new(
                    ErrorCode::RuleSetConsentStale,
                    ErrorStage::RuleStage,
                    "配置内容已变化，请重新预览后再检查",
                ));
            }
            if !p.analyzed.can_activate() {
                let first = &p.analyzed.blocking_issues[0];
                return Err(AppError::new(
                    ErrorCode::WhitelistBlocked,
                    ErrorStage::Whitelist,
                    first.message.clone(),
                )
                .with_field(first.field_path.clone()));
            }
            if self.cfg.require_http_consent && p.analyzed.has_http_rules() && !consent_http_rules {
                return Err(AppError::new(
                    ErrorCode::ValidationFailed,
                    ErrorStage::RuleStage,
                    "规则包含明文 HTTP 来源，请先确认风险或指定 --allow-http",
                ));
            }
            (
                p.source_kind,
                p.source_secret.clone(),
                p.source_host.clone(),
                p.source_is_http,
                p.raw_bytes.clone(),
                p.analyzed.clone(),
                p.target_profile_id.clone(),
            )
        };

        let (
            source_kind,
            source_secret,
            source_host,
            source_is_http,
            raw_bytes,
            analyzed,
            target_profile_id,
        ) = preview;

        let tx = self.events.clone();
        let inner_arc = Arc::clone(&self.inner);
        let pid_clone = preview_id.clone();

        let trusted_origin =
            portal_trusted_origin(source_kind, source_host.as_deref(), source_is_http);
        let staged_outcomes = stage_rule_sets(
            &analyzed.remote_rules,
            &self.store,
            true,
            self.cfg.allow_loopback_urls_for_tests,
            trusted_origin,
            move |completed, total, current_tag| {
                let seq = {
                    let mut g = inner_arc.lock().unwrap();
                    g.seq += 1;
                    g.seq
                };
                let _ = tx.send(AppEvent::RuleStageProgress {
                    seq,
                    observed_at_ms: Utc::now().timestamp_millis(),
                    preview_id: pid_clone.clone(),
                    completed,
                    total,
                    current_tag,
                });
            },
        )
        .await?;

        let rule_hashes = to_rule_hash_entries(&staged_outcomes);
        let mut rule_local_paths = BTreeMap::new();
        for o in &staged_outcomes {
            rule_local_paths.insert(o.tag.clone(), o.local_path.to_string_lossy().into_owned());
        }

        // Run controlled `sing-box check` if core is installed & verified.
        // Validate the entire subscription here. A local whitelist could hide
        // invalid profile rules. The helper checks the final merged copy at start.
        let (core_verified, exe_path) = {
            let inner = self.inner.lock().unwrap();
            let manifest = current_manifest();
            let exe = version_install_dir(&self.store.cores_dir(), manifest)
                .join(manifest.binary_name);
            (inner.core.verified, exe)
        };

        let (kernel_check_passed, kernel_check_message) = if core_verified {
            let check_dir = self.store.staging_dir().join("check");
            let _ = fs::create_dir_all(&check_dir);
            let plans = [
                RuntimeMaterializePlan {
                    rule_local_paths: rule_local_paths.clone(),
                    cache_db_path: check_dir
                        .join(format!("check-local-{}.db", Uuid::new_v4().simple()))
                        .to_string_lossy()
                        .into_owned(),
                    clash_api_port: 19098,
                    clash_api_secret: "00000000000000000000000000000000".to_string(),
                    preferred_node: analyzed.default_node.clone(),
                    proxy_mode: ProxyMode::LocalProxy,
                    routing_mode: LocalProxyRoutingMode::Global,
                    ip_routing: Default::default(),
                    app_routing: Default::default(),
                    local_proxy_port: DEFAULT_LOCAL_PROXY_PORT,
                    tun_interface_override: None,
                    enable_tun_ipv6: true,
                    tun_route_excludes: Vec::new(),
                    test_no_tun: self.cfg.test_no_tun,
                },
                RuntimeMaterializePlan {
                    rule_local_paths,
                    cache_db_path: check_dir
                        .join(format!("check-tun-{}.db", Uuid::new_v4().simple()))
                        .to_string_lossy()
                        .into_owned(),
                    clash_api_port: 19099,
                    clash_api_secret: "00000000000000000000000000000000".to_string(),
                    preferred_node: analyzed.default_node.clone(),
                    proxy_mode: ProxyMode::Tun,
                    routing_mode: LocalProxyRoutingMode::Rule,
                    ip_routing: Default::default(),
                    app_routing: Default::default(),
                    local_proxy_port: DEFAULT_LOCAL_PROXY_PORT,
                    tun_interface_override: None,
                    enable_tun_ipv6: true,
                    tun_route_excludes: Vec::new(),
                    test_no_tun: self.cfg.test_no_tun,
                },
            ];
            for plan in &plans {
                let check_cfg_path =
                    check_dir.join(format!("check-{}.json", Uuid::new_v4().simple()));
                let mat = materialize_runtime_config(&analyzed, plan)?;
                fs::write(&check_cfg_path, mat.json_text.as_bytes()).map_err(|_| {
                    AppError::new(
                        ErrorCode::Storage,
                        ErrorStage::Check,
                        "无法创建临时检查文件，请检查磁盘空间和权限",
                    )
                })?;
                let check_res = self.runtime.check_config(&exe_path, &check_cfg_path).await;
                let _ = fs::remove_file(&check_cfg_path);
                let _ = fs::remove_file(&plan.cache_db_path);
                check_res?;
            }
            (true, "配置检查通过，可直接用于本地代理和全局网卡（TUN）模式".to_string())
        } else {
            (
                false,
                "分流规则已准备好，但尚未安装代理核心（sing-box），安装后即可连接".to_string(),
            )
        };

        // Compute diff summary and changed rule tags against existing profile revision (if updating).
        let (changed_rules, diff_summary) = {
            let inner = self.inner.lock().unwrap();
            if let Some(ref tid) = target_profile_id {
                if let Some(existing) = inner.index.profiles.iter().find(|p| p.id == *tid) {
                    let old_rev = existing
                        .revisions
                        .iter()
                        .find(|r| r.revision == existing.current_revision);
                    let mut changed = Vec::new();
                    if let Some(or) = old_rev {
                        let old_map: HashMap<&str, &str> = or
                            .rule_hashes
                            .iter()
                            .map(|h| (h.tag.as_str(), h.sha256.as_str()))
                            .collect();
                        for nh in &rule_hashes {
                            if old_map.get(nh.tag.as_str()).copied() != Some(nh.sha256.as_str()) {
                                changed.push(nh.tag.clone());
                            }
                        }
                    }
                    let mut diffs = if let Some(old_sum) = inner.summaries.get(tid) {
                        let new_sum = analyzed.to_profile_summary(
                            existing.id.clone(),
                            existing.name.clone(),
                            source_kind,
                            source_host.clone(),
                            source_is_http,
                            existing
                                .revisions
                                .iter()
                                .map(|r| r.revision)
                                .max()
                                .unwrap_or(0)
                                .saturating_add(1),
                            existing.last_good_revision,
                            false,
                            true,
                            kernel_check_passed,
                            existing.preferred_node.clone(),
                            None,
                            Utc::now().timestamp_millis(),
                        );
                        diff_profile_summaries(old_sum, &new_sum)
                    } else {
                        Vec::new()
                    };
                    if !changed.is_empty() {
                        diffs.push(format!("{} 份分流规则已更新", changed.len()));
                    } else if !rule_hashes.is_empty() {
                        diffs.push("所有分流规则均为最新，无变化".to_string());
                    }
                    (changed, diffs)
                } else {
                    (Vec::new(), Vec::new())
                }
            } else {
                (Vec::new(), Vec::new())
            }
        };

        let staged_id = format!("stg-{}", Uuid::new_v4().simple());
        let raw_sha256 = analyzed.raw_sha256.clone();
        let total_count = analyzed.remote_rules.len() as u32;
        let staged_count = rule_hashes.len() as u32;

        {
            let mut inner = self.inner.lock().unwrap();
            if inner.staged.len() > 16 {
                inner.staged.clear();
            }
            // Logout or a newer login may have invalidated this preview
            // while downloads and the kernel check were in flight.
            if inner.previews.remove(&preview_id).is_none() {
                return Err(AppError::new(
                    ErrorCode::RuleSetConsentStale,
                    ErrorStage::RuleStage,
                    "预览已过期，请重新导入或刷新配置",
                ));
            }
            inner.staged.insert(
                staged_id.clone(),
                Arc::new(PendingStaged {
                    source_kind,
                    source_secret,
                    source_host,
                    source_is_http,
                    raw_bytes,
                    analyzed,
                    rule_hashes: rule_hashes.clone(),
                    kernel_check_passed,
                    target_profile_id,
                }),
            );
        }

        if source_is_http || !rule_hashes.is_empty() {
            self.push_log(
                LogLevel::Info,
                Diagnostic::Rules(staged_count, total_count, kernel_check_passed),
            );
        }

        Ok(StageResult {
            staged_id,
            preview_id,
            raw_sha256,
            staged_count,
            total_count,
            rule_hashes,
            changed_rules,
            kernel_check_passed,
            kernel_check_message,
            diff_summary,
        })
    }
}
