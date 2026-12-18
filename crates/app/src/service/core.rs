use super::*;

impl AppService {
    pub fn inspect_core(&self) -> CoreInfo {
        let manifest = current_manifest();
        let mut info = inspect_core(manifest, &self.store.cores_dir());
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

        self.install_verified_core_zip(zip_path)
            .await
            .inspect_err(|err| self.push_log(LogLevel::Warn, Diagnostic::CoreFailure(err.code)))
    }

    pub async fn prepare_core_offline(&self, zip_path: String) -> Result<CoreInfo, AppError> {
        self.push_log(LogLevel::Info, "正在检查所选的代理核心压缩包…");
        self.install_verified_core_zip(PathBuf::from(zip_path))
            .await
            .inspect_err(|err| self.push_log(LogLevel::Warn, Diagnostic::CoreFailure(err.code)))
    }

    async fn install_verified_core_zip(&self, zip_path: PathBuf) -> Result<CoreInfo, AppError> {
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

        let info = CoreInfo {
            target_version: manifest.version.to_string(),
            target_arch: format!("windows/{}", manifest.arch),
            installed: true,
            verified: true,
            installed_version: Some(verified.version.clone()),
            installed_arch: Some(format!("windows/{}", verified.arch)),
            exe_sha256: verified.exe_sha256,
            zip_sha256: verified.zip_sha256,
            source_url: manifest.download_url.to_string(),
            download_size_bytes: manifest.zip_size_bytes,
            build_tags: verified.build_tags,
        };

        // Also keep a copy of the verified ZIP in staging so helper can install to protected dir on first elevation.
        let staged_zip = self.store.core_zip_staging_path(manifest.zip_name);
        if zip_path != staged_zip {
            if let Some(p) = staged_zip.parent() {
                let _ = fs::create_dir_all(p);
            }
            let _ = fs::copy(&zip_path, &staged_zip);
        }

        {
            let mut inner = self.inner.lock().unwrap();
            inner.core = info.clone();
            inner.last_error = None;
            recompute_prerequisites(&mut inner);
        }
        self.push_log(LogLevel::Info, "代理核心（sing-box）安装并验证成功，可以开始连接");
        self.emit_snapshot();
        Ok(info)
    }
}
