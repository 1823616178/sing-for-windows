use chengliu_contract::{AppError, ErrorCode, ErrorStage, RuleHashEntry};
use chengliu_domain::config::RemoteRulePlan;
use chengliu_domain::{
    is_forbidden_ip, validate_redirect_with_trusted_origin,
    validate_url_syntax_with_trusted_origin,
};
use chengliu_windows_runtime::ProfileStore;
use futures_util::StreamExt;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::Semaphore;
use url::Url;

pub const MAX_REDIRECTS: usize = 3;
pub const DEFAULT_FETCH_TIMEOUT: Duration = Duration::from_secs(15);
pub const MAX_SINGLE_RULE_BYTES: usize = 32 * 1024 * 1024;
pub const MAX_TOTAL_RULE_BYTES: usize = 128 * 1024 * 1024;
pub const RULE_DOWNLOAD_CONCURRENCY: usize = 3;

/// Safely fetch bytes from an untrusted HTTP(S) URL with:
/// - Userinfo & non-HTTP(S) rejection
/// - Max 3 redirects, no HTTPS -> HTTP downgrade
/// - Per-hop DNS resolution + SSRF IP blocking + resolved-IP pinning (prevents DNS rebinding)
/// - Bounded decompressed byte counter
pub async fn fetch_safe_bytes(
    raw_url: &str,
    max_bytes: usize,
    timeout: Duration,
    stage: ErrorStage,
    _allow_http_consent: bool,
    allow_loopback_for_tests: bool,
) -> Result<Vec<u8>, AppError> {
    fetch_safe_bytes_with_trusted_origin(
        raw_url,
        max_bytes,
        timeout,
        stage,
        allow_loopback_for_tests,
        None,
    )
    .await
}

pub async fn fetch_safe_bytes_with_trusted_origin(
    raw_url: &str,
    max_bytes: usize,
    timeout: Duration,
    stage: ErrorStage,
    allow_loopback_for_tests: bool,
    trusted_origin: Option<&str>,
) -> Result<Vec<u8>, AppError> {
    let mut current = validate_url_syntax_with_trusted_origin(
        raw_url,
        stage,
        None,
        allow_loopback_for_tests,
        trusted_origin,
    )?;

    for hop in 0..=MAX_REDIRECTS {
        let is_trusted_origin = trusted_origin.is_some_and(|trusted| trusted == current.origin);
        let resolved = resolve_and_validate_host(
            &current.host,
            current.port,
            stage,
            allow_loopback_for_tests,
            is_trusted_origin,
        )
        .await?;

        let client = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(timeout)
            .timeout(timeout)
            .resolve(&current.host, resolved)
            .user_agent("Chengliu/0.1")
            .build()
            .map_err(|_| {
                AppError::new(ErrorCode::Internal, stage, "无法创建安全的网络下载客户端")
            })?;

        let resp = client.get(&current.normalized).send().await.map_err(|_| {
            AppError::new(
                ErrorCode::UrlInvalid,
                stage,
                "远程下载请求失败或超时，请稍后重试",
            )
            .retryable(true)
        })?;

        if resp.status().is_redirection() {
            if hop >= MAX_REDIRECTS {
                return Err(AppError::new(
                    ErrorCode::UrlRedirectLimitExceeded,
                    stage,
                    "远程地址跳转次数超过 3 次上限，已中止",
                ));
            }
            let location = resp
                .headers()
                .get(reqwest::header::LOCATION)
                .and_then(|v| v.to_str().ok())
                .ok_or_else(|| {
                    AppError::new(ErrorCode::UrlInvalid, stage, "远程跳转缺少目标地址")
                })?;

            let base = Url::parse(&current.normalized).map_err(|_| {
                AppError::new(ErrorCode::UrlInvalid, stage, "无法解析跳转源地址")
            })?;
            let joined = base.join(location).map_err(|_| {
                AppError::new(ErrorCode::UrlInvalid, stage, "无法解析跳转目标地址")
            })?;

            let next = validate_redirect_with_trusted_origin(
                &current,
                joined.as_str(),
                stage,
                allow_loopback_for_tests,
                trusted_origin,
            )?;
            current = next;
            continue;
        }

        if resp.status() == reqwest::StatusCode::FORBIDDEN
            && stage == ErrorStage::Import
            && resp.url().path().starts_with("/api/v1/portal/sub/")
        {
            return Err(AppError::new(
                ErrorCode::UrlInvalid,
                stage,
                "授权或配置已改变，请重新生成订阅",
            ));
        }
        if !resp.status().is_success() {
            return Err(AppError::new(
                ErrorCode::UrlInvalid,
                stage,
                format!("远程来源返回异常状态码 ({})", resp.status().as_u16()),
            )
            .retryable(true));
        }

        // Reject obvious HTML login pages by Content-Type before reading large payloads.
        if let Some(ct) = resp
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
        {
            if ct.to_ascii_lowercase().contains("text/html") {
                return Err(AppError::new(
                    ErrorCode::InputHtmlResponse,
                    stage,
                    "远程返回了 HTML 网页或登录页，而非预期文件",
                ));
            }
        }

        if let Some(cl) = resp.content_length() {
            if cl as usize > max_bytes {
                return Err(AppError::new(
                    ErrorCode::InputTooLarge,
                    stage,
                    "远程文件大小超过安全上限",
                ));
            }
        }

        let mut buf = Vec::new();
        let mut stream = resp.bytes_stream();
        while let Some(chunk_res) = stream.next().await {
            let chunk = chunk_res.map_err(|_| {
                AppError::new(
                    ErrorCode::UrlInvalid,
                    stage,
                    "读取远程响应时连接中断",
                )
                .retryable(true)
            })?;
            if buf.len().saturating_add(chunk.len()) > max_bytes {
                return Err(AppError::new(
                    ErrorCode::InputTooLarge,
                    stage,
                    "远程响应解压后大小超过安全上限，已中止",
                ));
            }
            buf.extend_from_slice(&chunk);
        }

        return Ok(buf);
    }

    Err(AppError::new(
        ErrorCode::UrlRedirectLimitExceeded,
        stage,
        "远程地址跳转次数超限",
    ))
}

async fn resolve_and_validate_host(
    host: &str,
    port: u16,
    stage: ErrorStage,
    allow_loopback_for_tests: bool,
    allow_private_for_trusted_origin: bool,
) -> Result<SocketAddr, AppError> {
    let addrs = tokio::net::lookup_host((host, port))
        .await
        .map_err(|_| {
            AppError::new(
                ErrorCode::UrlInvalid,
                stage,
                "无法解析远程服务器域名",
            )
            .retryable(true)
        })?;

    let mut chosen: Option<SocketAddr> = None;
    for addr in addrs {
        let ip = addr.ip();
        if is_forbidden_ip(ip)
            && !allow_private_for_trusted_origin
            && !(allow_loopback_for_tests && ip.is_loopback())
        {
            return Err(AppError::new(
                ErrorCode::UrlSsrfBlocked,
                stage,
                "远程域名解析到本机、内网或链路本地地址，已拒绝访问",
            ));
        }
        if chosen.is_none() {
            chosen = Some(addr);
        }
    }

    chosen.ok_or_else(|| {
        AppError::new(
            ErrorCode::UrlInvalid,
            stage,
            "远程域名未返回可用 IP 地址",
        )
        .retryable(true)
    })
}

#[derive(Debug, Clone)]
pub struct StagedRuleOutcome {
    pub tag: String,
    pub format: String,
    pub sha256: String,
    pub size_bytes: u64,
    pub local_path: PathBuf,
}

/// Download, validate, and stage ALL remote rule sets (concurrency <= 3, 32 MiB/item, 128 MiB total).
/// Any single failure aborts staging so partial rule snapshots are NEVER committed (C04).
pub async fn stage_rule_sets<F>(
    rules: &[RemoteRulePlan],
    store: &ProfileStore,
    _allow_http_consent: bool,
    allow_loopback_for_tests: bool,
    trusted_origin: Option<String>,
    on_progress: F,
) -> Result<Vec<StagedRuleOutcome>, AppError>
where
    F: Fn(u32, u32, Option<String>) + Send + Sync + 'static,
{
    for rule in rules {
        if !rule.can_stage_equivalently {
            return Err(AppError::new(
                ErrorCode::WhitelistBlocked,
                ErrorStage::RuleStage,
                format!("规则集 `{}` 依赖代理策略，无法由普通权限下载器等价快照", rule.tag),
            ));
        }
    }

    let total = rules.len() as u32;
    let sem = Arc::new(Semaphore::new(RULE_DOWNLOAD_CONCURRENCY));
    let progress_cb = Arc::new(on_progress);
    let completed = Arc::new(std::sync::atomic::AtomicU32::new(0));
    let total_bytes = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let trusted_origin = trusted_origin.map(Arc::new);

    let mut handles = Vec::with_capacity(rules.len());
    for (idx, rule) in rules.iter().cloned().enumerate() {
        let sem = Arc::clone(&sem);
        let store = store.clone();
        let progress_cb = Arc::clone(&progress_cb);
        let completed = Arc::clone(&completed);
        let total_bytes = Arc::clone(&total_bytes);
        let trusted_origin = trusted_origin.clone();

        handles.push(tokio::spawn(async move {
            let _permit = sem.acquire_owned().await.map_err(|_| {
                AppError::new(
                    ErrorCode::Internal,
                    ErrorStage::RuleStage,
                    "规则下载队列被中断",
                )
            })?;

            let bytes = fetch_safe_bytes_with_trusted_origin(
                &rule.raw_url,
                MAX_SINGLE_RULE_BYTES,
                DEFAULT_FETCH_TIMEOUT,
                ErrorStage::RuleStage,
                allow_loopback_for_tests,
                trusted_origin.as_deref().map(String::as_str),
            )
            .await
            .map_err(|e| {
                AppError::new(
                    ErrorCode::RuleSetPartialFailure,
                    ErrorStage::RuleStage,
                    format!("规则集 `{}` 下载失败：{}", rule.tag, e.user_message),
                )
                .with_field(format!("route.rule_set[{idx}]"))
                .retryable(true)
            })?;

            validate_rule_payload(&rule.tag, &rule.format, &bytes, idx)?;

            let prev_total = total_bytes.fetch_add(bytes.len(), std::sync::atomic::Ordering::SeqCst);
            if prev_total.saturating_add(bytes.len()) > MAX_TOTAL_RULE_BYTES {
                return Err(AppError::new(
                    ErrorCode::InputTooLarge,
                    ErrorStage::RuleStage,
                    "全部规则集总大小超过 128 MiB 上限",
                ));
            }

            let (sha256, local_path) = store.store_staged_rule(&bytes)?;
            let done = completed.fetch_add(1, std::sync::atomic::Ordering::SeqCst) + 1;
            progress_cb(done, total, Some(rule.tag.clone()));

            Ok::<(usize, StagedRuleOutcome), AppError>((
                idx,
                StagedRuleOutcome {
                    tag: rule.tag,
                    format: rule.format,
                    sha256,
                    size_bytes: bytes.len() as u64,
                    local_path,
                },
            ))
        }));
    }

    let mut indexed_results = Vec::with_capacity(rules.len());
    let mut first_error: Option<AppError> = None;

    for h in handles {
        match h.await {
            Ok(Ok(item)) => indexed_results.push(item),
            Ok(Err(e)) => {
                if first_error.is_none() {
                    first_error = Some(e);
                }
            }
            Err(_) => {
                if first_error.is_none() {
                    first_error = Some(AppError::new(
                        ErrorCode::RuleSetPartialFailure,
                        ErrorStage::RuleStage,
                        "规则集下载任务异常中断",
                    ));
                }
            }
        }
    }

    if let Some(err) = first_error {
        return Err(err);
    }

    indexed_results.sort_by_key(|(idx, _)| *idx);
    Ok(indexed_results.into_iter().map(|(_, o)| o).collect())
}

fn validate_rule_payload(
    tag: &str,
    format: &str,
    bytes: &[u8],
    idx: usize,
) -> Result<(), AppError> {
    if bytes.is_empty() {
        return Err(AppError::new(
            ErrorCode::RuleSetPartialFailure,
            ErrorStage::RuleStage,
            format!("规则集 `{tag}` 内容为空"),
        )
        .with_field(format!("route.rule_set[{idx}]"))
        .retryable(true));
    }

    // Reject HTML login pages returned with 200 OK.
    let head = String::from_utf8_lossy(&bytes[..bytes.len().min(64)]).to_ascii_lowercase();
    let trimmed = head.trim_start();
    if trimmed.starts_with("<!doctype") || trimmed.starts_with("<html") || trimmed.starts_with("<head")
    {
        return Err(AppError::new(
            ErrorCode::RuleSetPartialFailure,
            ErrorStage::RuleStage,
            format!("规则集 `{tag}` 返回了网页或登录页，已拒绝"),
        )
        .with_field(format!("route.rule_set[{idx}]")));
    }

    if format == "binary" {
        // sing-box binary rule-set (.srs) begins with 3-byte magic "SRS".
        if bytes.len() < 4 || &bytes[0..3] != b"SRS" {
            return Err(AppError::new(
                ErrorCode::RuleSetPartialFailure,
                ErrorStage::RuleStage,
                format!("规则集 `{tag}` 不是有效的 sing-box 二进制规则集 (.srs)"),
            )
            .with_field(format!("route.rule_set[{idx}]")));
        }
    } else if format == "source" {
        serde_json::from_slice::<serde_json::Value>(bytes).map_err(|_| {
            AppError::new(
                ErrorCode::RuleSetPartialFailure,
                ErrorStage::RuleStage,
                format!("规则集 `{tag}` 不是有效的 JSON 源格式"),
            )
            .with_field(format!("route.rule_set[{idx}]"))
        })?;
    }

    Ok(())
}

pub fn to_rule_hash_entries(outcomes: &[StagedRuleOutcome]) -> Vec<RuleHashEntry> {
    outcomes
        .iter()
        .map(|o| RuleHashEntry {
            tag: o.tag.clone(),
            sha256: o.sha256.clone(),
            size_bytes: o.size_bytes,
        })
        .collect()
}
