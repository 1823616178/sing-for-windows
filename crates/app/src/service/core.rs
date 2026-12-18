use super::*;

impl AppService {
    pub fn inspect_core(&self) -> CoreInfo {
        let manifest = current_manifest();
        let bundled_dir = self.bundled_core_dir();
        let mut info =
            inspect_core_with_bundled(manifest, &self.store.cores_dir(), bundled_dir.as_deref());
        if self.cfg.assume_core_ready_for_tests {
            info.installed = true;
            info.verified = true;
            info.installed_version = Some(manifest.version.to_string());
            info.installed_arch = Some(format!("windows/{}", manifest.arch));
        }
        let mut inner = self.inner.lock().unwrap();
        inner.core = info.clone();
        recompute_prerequisites(&mut inner);
        drop(inner);
        self.emit_snapshot();
        info
    }

    pub async fn prepare_core_online(&self) -> Result<CoreInfo, AppError> {
        let manifest = current_manifest();
        if let Some(bundled_zip) = self.find_bundled_core_zip(manifest) {
            self.push_log(
                LogLevel::Info,
                "正在从内置发行包校验并安装代理核心（sing-box）…",
            );
            let seq = {
                let mut g = self.inner.lock().unwrap();
                g.seq += 1;
                g.seq
            };
            let _ = self.events.send(AppEvent::CoreProgress {
                seq,
                observed_at_ms: Utc::now().timestamp_millis(),
                stage: "verifying".to_string(),
                bytes_done: manifest.zip_size_bytes,
                bytes_total: Some(manifest.zip_size_bytes),
            });
            match self.install_verified_core_zip(bundled_zip, false).await {
                Ok(info) => return Ok(info),
                Err(err) => {
                    self.push_log(LogLevel::Warn, Diagnostic::CoreFailure(err.code));
                    self.push_log(
                        LogLevel::Warn,
                        "内置核心校验未通过，将尝试从官方源重新下载…",
                    );
                }
            }
        }

        let dest_zip = self.store.core_zip_staging_path(manifest.zip_name);
        self.push_log(LogLevel::Info, "开始下载代理核心（sing-box）…");

        let tx = self.events.clone();
        let inner_arc = Arc::clone(&self.inner);
        let zip_path = download_official_zip(manifest, &dest_zip, move |done, total| {
            let seq = {
                let mut g = inner_arc.lock().unwrap();
                g.seq += 1;
                g.seq
            };
            let _ = tx.send(AppEvent::CoreProgress {
                seq,
                observed_at_ms: Utc::now().timestamp_millis(),
                stage: "downloading".to_string(),
                bytes_done: done,
                bytes_total: total,
            });
        })
        .await
        .inspect_err(|err| self.push_log(LogLevel::Warn, Diagnostic::CoreFailure(err.code)))?;

        self.install_verified_core_zip(zip_path, true)
            .await
            .inspect_err(|err| self.push_log(LogLevel::Warn, Diagnostic::CoreFailure(err.code)))
    }

    pub async fn prepare_core_offline(&self, zip_path: String) -> Result<CoreInfo, AppError> {
        self.push_log(LogLevel::Info, "正在检查所选的代理核心压缩包…");
        self.install_verified_core_zip(PathBuf::from(zip_path), true)
            .await
            .inspect_err(|err| self.push_log(LogLevel::Warn, Diagnostic::CoreFailure(err.code)))
    }

    async fn install_verified_core_zip(
        &self,
        zip_path: PathBuf,
        copy_to_staging: bool,
    ) -> Result<CoreInfo, AppError> {
        let manifest = current_manifest();
        let cores_dir = self.store.cores_dir();
        let zp = zip_path.clone();
        let verified =
            tokio::task::spawn_blocking(move || verify_and_extract_zip(manifest, &zp, &cores_dir))
                .await
                .map_err(|_| {
                    AppError::new(
                        ErrorCode::Internal,
                        ErrorStage::Core,
                        "代理核心校验中途意外中断，请重试",
                    )
                })??;

        let bundled = self.find_bundled_core_zip(manifest).is_some();
        let info = CoreInfo {
            target_version: manifest.version.to_string(),
            target_arch: format!("windows/{}", manifest.arch),
            installed: true,
            verified: true,
            bundled,
            installed_version: Some(verified.version.clone()),
            installed_arch: Some(format!("windows/{}", verified.arch)),
            exe_sha256: verified.exe_sha256,
            zip_sha256: verified.zip_sha256,
            source_url: manifest.download_url.to_string(),
            download_size_bytes: manifest.zip_size_bytes,
            build_tags: verified.build_tags,
        };

        // Keep a copy of non-bundled verified ZIPs in staging so the elevated helper can install
        // to the protected directory on first elevation. Bundled ZIPs already live in the install tree.
        let staged_zip = self.store.core_zip_staging_path(manifest.zip_name);
        if copy_to_staging && zip_path != staged_zip {
            if let Some(p) = staged_zip.parent() {
                let _ = fs::create_dir_all(p);
            }
            let _ = fs::copy(&zip_path, &staged_zip);
        }
        cleanup_other_core_versions(&self.store.cores_dir(), manifest);
        if let Some(staging_parent) = staged_zip.parent() {
            cleanup_other_staged_zips(staging_parent, manifest);
        }

        {
            let mut inner = self.inner.lock().unwrap();
            inner.core = info.clone();
            inner.last_error = None;
            recompute_prerequisites(&mut inner);
        }
        self.push_log(
            LogLevel::Info,
            "代理核心（sing-box）安装并验证成功，可以开始连接",
        );
        self.emit_snapshot();
        Ok(info)
    }
}
