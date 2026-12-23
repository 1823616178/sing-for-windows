use super::*;

impl AppService {
    /// Preview importing a local JSON file (never sends network traffic, does not mutate active profile).
    pub fn preview_import_file(
        &self,
        file_path: String,
        suggested_name: Option<String>,
    ) -> Result<ImportPreview, AppError> {
        let path = PathBuf::from(&file_path);
        let meta = fs::metadata(&path).map_err(|_| {
            AppError::new(
                ErrorCode::ValidationFailed,
                ErrorStage::Import,
                "无法打开所选配置文件，请检查文件是否存在及权限",
            )
        })?;
        if meta.len() as usize > MAX_CONFIG_BYTES {
            return Err(AppError::new(
                ErrorCode::InputTooLarge,
                ErrorStage::Import,
                "配置文件过大（超过 2 MiB 上限）",
            ));
        }
        let raw_bytes = fs::read(&path).map_err(|_| {
            AppError::new(
                ErrorCode::ValidationFailed,
                ErrorStage::Import,
                "读取配置文件失败，请确认文件未被其他程序占用",
            )
        })?;

        let default_name = suggested_name.unwrap_or_else(|| {
            path.file_stem()
                .and_then(|s| s.to_str())
                .filter(|s| !s.trim().is_empty())
                .unwrap_or("导入配置")
                .to_string()
        });

        self.create_preview(
            raw_bytes,
            default_name,
            ProfileSourceKind::LocalFile,
            None,
            None,
            false,
            None,
            None,
        )
    }

    fn check_subscription_consent(&self, raw_url: &str, allow_http: bool) -> Result<(), AppError> {
        if self.cfg.require_http_consent && !allow_http {
            let url = chengliu_domain::validate_url_syntax(
                raw_url,
                ErrorStage::Import,
                None,
                self.cfg.allow_loopback_urls_for_tests,
            )?;
            if url.is_http {
                return Err(AppError::new(
                    ErrorCode::ValidationFailed,
                    ErrorStage::Import,
                    "明文 HTTP 订阅可能被读取或篡改，请改用 HTTPS 或明确允许 HTTP（--allow-http）",
                ));
            }
        }
        Ok(())
    }

    /// Preview importing a remote URL (enforces SSRF/redirect/HTML guards).
    pub async fn preview_import_url(
        &self,
        raw_url: String,
        allow_http: bool,
        suggested_name: Option<String>,
    ) -> Result<ImportPreview, AppError> {
        self.check_subscription_consent(&raw_url, allow_http)?;
        let redacted = redact_url_for_display(&raw_url);
        let raw_bytes = fetch_safe_bytes(
            &raw_url,
            MAX_CONFIG_BYTES,
            DEFAULT_FETCH_TIMEOUT,
            ErrorStage::Import,
            true,
            self.cfg.allow_loopback_urls_for_tests,
        )
        .await?;

        let source_host = redacted.as_ref().map(|r| r.host.clone());
        let source_is_http = redacted.as_ref().map(|r| r.is_http).unwrap_or(false);
        let default_name = suggested_name.unwrap_or_else(|| {
            source_host
                .clone()
                .unwrap_or_else(|| "远程配置".to_string())
        });

        self.create_preview(
            raw_bytes,
            default_name,
            ProfileSourceKind::RemoteUrl,
            Some(SourceSecret::Url(raw_url)),
            source_host,
            source_is_http,
            None,
            None,
        )
    }

    /// Fetch candidate update for an existing remote profile without touching the active revision.
    pub async fn refresh_profile_preview(
        &self,
        profile_id: String,
        allow_http: bool,
    ) -> Result<ImportPreview, AppError> {
        let (name, kind, revision) = {
            let inner = self.inner.lock().unwrap();
            let rec = inner
                .index
                .profiles
                .iter()
                .find(|p| p.id == profile_id)
                .ok_or_else(|| {
                    AppError::new(
                        ErrorCode::ProfileNotFound,
                        ErrorStage::Import,
                        "找不到要更新的配置",
                    )
                })?;
            (rec.name.clone(), rec.source_kind, rec.current_revision)
        };

        if kind == ProfileSourceKind::SbmPortal {
            return self.refresh_portal(profile_id, name).await;
        }

        if kind == ProfileSourceKind::LocalFile {
            // Re-preview existing saved raw bytes so user can still re-check/refresh remote rules!
            let raw_bytes = self.store.read_raw_config(&profile_id, revision)?;
            return self.create_preview(
                raw_bytes,
                name,
                ProfileSourceKind::LocalFile,
                None,
                None,
                false,
                Some(profile_id),
                None,
            );
        }

        let raw_url = self.store.read_source_url(&profile_id)?.ok_or_else(|| {
            AppError::new(
                ErrorCode::ProfileNotFound,
                ErrorStage::Import,
                "这份配置没有保存订阅地址，无法在线更新",
            )
        })?;
        self.check_subscription_consent(&raw_url, allow_http)?;
        let redacted = redact_url_for_display(&raw_url);
        let raw_bytes = fetch_safe_bytes(
            &raw_url,
            MAX_CONFIG_BYTES,
            DEFAULT_FETCH_TIMEOUT,
            ErrorStage::Import,
            true,
            self.cfg.allow_loopback_urls_for_tests,
        )
        .await?;

        self.create_preview(
            raw_bytes,
            name,
            ProfileSourceKind::RemoteUrl,
            Some(SourceSecret::Url(raw_url)),
            redacted.as_ref().map(|r| r.host.clone()),
            redacted.as_ref().map(|r| r.is_http).unwrap_or(false),
            Some(profile_id),
            None,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) fn create_preview(
        &self,
        raw_bytes: Vec<u8>,
        suggested_name: String,
        source_kind: ProfileSourceKind,
        source_secret: Option<SourceSecret>,
        source_host: Option<String>,
        source_is_http: bool,
        target_profile_id: Option<String>,
        catalog: Option<&portal::NodeCatalog>,
    ) -> Result<ImportPreview, AppError> {
        let trusted_origin =
            portal_trusted_origin(source_kind, source_host.as_deref(), source_is_http);
        let mut analyzed = analyze_config_bytes_with_trusted_origin(
            &raw_bytes,
            self.cfg.allow_loopback_urls_for_tests,
            trusted_origin.as_deref(),
        )?;
        if let Some(catalog) = catalog {
            for node in &mut analyzed.nodes {
                node.portal = catalog.get(&node.tag).cloned();
            }
        }
        let preview_id = format!("prv-{}", Uuid::new_v4().simple());
        let now = Utc::now().timestamp_millis();

        let mut risks = Vec::new();
        if cfg!(target_os = "linux") && analyzed.tun_interface_name.is_some() {
            risks.push("启用 TUN 将修改当前网络空间的路由，请确认管理网段已排除".to_owned());
        } else if analyzed.tun_interface_name.is_some() {
            risks.push(
                "如选择「全局网卡（TUN）」模式，连接时需要点击系统的管理员授权确认；使用「本地代理」模式则无需管理员权限"
                    .to_string(),
            );
        }
        for issue in &analyzed.blocking_issues {
            risks.push(format!(
                "不可用项 [{}]：{}",
                issue.field_path, issue.message
            ));
        }

        let summary = analyzed.to_profile_summary(
            target_profile_id
                .clone()
                .unwrap_or_else(|| preview_id.clone()),
            suggested_name.clone(),
            source_kind,
            source_host.clone(),
            source_is_http,
            0,
            None,
            false,
            analyzed.remote_rules.is_empty(),
            false,
            analyzed.default_node.clone(),
            None,
            now,
        );

        let can_stage_rules = analyzed.can_activate();
        let raw_sha256 = analyzed.raw_sha256.clone();

        {
            let mut inner = self.inner.lock().unwrap();
            // A scope change or sync can finish downloading after logout.
            if source_kind == ProfileSourceKind::SbmPortal
                && !matches!(source_secret, Some(SourceSecret::Portal(_)))
            {
                self.ensure_portal_login(&inner, target_profile_id.as_deref().unwrap_or_default())?;
            }
            // Keep preview map bounded.
            if inner.previews.len() > 16 {
                inner.previews.clear();
            }
            inner.previews.insert(
                preview_id.clone(),
                Arc::new(PendingPreview {
                    source_kind,
                    source_secret,
                    source_host,
                    source_is_http,
                    raw_bytes: Arc::new(raw_bytes),
                    analyzed: Arc::new(analyzed),
                    target_profile_id,
                }),
            );
        }

        Ok(ImportPreview {
            preview_id,
            suggested_name,
            source_kind,
            source_is_http,
            raw_sha256,
            summary,
            risks,
            can_stage_rules,
        })
    }
}
