use super::*;
use reqwest::{Client, RequestBuilder, StatusCode};
use serde::{Deserialize, Serialize};
use url::Url;

const API: &str = "/api/v1/portal";
// Real SBM portals expose `"windows-tun"` as their sing-box TUN+selector export format;
// `materialize_runtime_config` adapts it safely for both Linux LocalProxy and Linux TUN.
const CONFIG: &str = "config?format=windows-tun&protocols=tuic,vless,hysteria2";

fn portal_device_name() -> &'static str {
    #[cfg(windows)]
    {
        "澄流 Windows"
    }
    #[cfg(not(windows))]
    {
        if std::env::var_os("WSL_DISTRO_NAME").is_some() {
            "澄流 WSL TUI"
        } else {
            "澄流 Linux TUI"
        }
    }
}

mod account;
mod activity;
mod announcements;
mod management;
mod nodes;
mod sync;

pub(super) use nodes::NodeCatalog;
use sync::Overview;

// Only the random handle and sanitized progress cross the bridge. No password
// or bearer is persisted while waiting for the first provisioning receipt.
pub(super) struct WaitingLogin {
    id: String,
    pub(super) session: Session,
    title: String,
    profile_id: Option<String>,
    servers: BTreeMap<String, String>,
}

#[derive(Serialize)]
#[serde(untagged)]
pub enum LoginStep {
    Ready(Box<ImportPreview>),
    Waiting {
        waiting_id: String,
        applied: usize,
        enabled: usize,
        reason: String,
        servers: BTreeMap<String, String>,
    },
}

#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum AccountBlock {
    Quota,
    Expired,
    Disabled,
    Retiring,
    Retired,
}

impl AccountBlock {
    fn parse(reason: Option<&str>) -> Option<Self> {
        match reason? {
            "quota" => Some(Self::Quota),
            "expired" => Some(Self::Expired),
            "disabled" => Some(Self::Disabled),
            "retiring" => Some(Self::Retiring),
            "retired" => Some(Self::Retired),
            _ => None,
        }
    }

    pub(super) fn message(self) -> &'static str {
        match self {
            Self::Quota => "本期流量已用完，请恢复额度后再连接",
            Self::Expired => "账号已到期，请续费后再连接",
            _ => "账号已停用或正在注销，请联系管理员",
        }
    }
}

// This object stays in Rust. Never include the session in a bridge response.
#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Session {
    origin: String,
    user_name: String,
    access_token: String,
    expires_ts: i64,
    #[serde(default)]
    quota_blocked: bool, // Retain compatibility with sessions written by older clients.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    account_block: Option<AccountBlock>,
    #[serde(default)]
    server: Option<String>,
    #[serde(default)]
    routing: Option<String>,
}

#[derive(Clone)]
pub(super) enum Change {
    Routing(Option<String>),
    Scope(Option<String>),
}

impl Session {
    pub(super) fn block(&self) -> Option<AccountBlock> {
        self.account_block
            .or(self.quota_blocked.then_some(AccountBlock::Quota))
    }

    pub(in crate::service) fn valid(&self) -> bool {
        !self.access_token.is_empty() && self.expires_ts > Utc::now().timestamp()
    }

    pub(in crate::service) fn token(&self) -> &str {
        &self.access_token
    }

    pub(in crate::service) async fn logout_remote(&self) -> bool {
        let Ok(portal) = Portal::new(&self.origin) else {
            return false;
        };
        let response = portal
            .client
            .post(portal.endpoint("logout"))
            .bearer_auth(&self.access_token)
            .json(&serde_json::json!({}))
            .timeout(std::time::Duration::from_secs(5))
            .send()
            .await;
        match response {
            Ok(resp) if resp.status() == StatusCode::UNAUTHORIZED => true,
            Ok(resp) => read_response(resp, true)
                .await
                .ok()
                .and_then(|b| serde_json::from_slice::<account::Ack>(&b).ok())
                .is_some_and(|a| a.ok),
            Err(_) => false,
        }
    }

    pub(in crate::service) async fn revoke_unused(&self) -> bool {
        self.logout_remote().await
    }

    pub(super) fn apply_change(&mut self, change: &Change) {
        match change {
            Change::Routing(routing) => self.routing.clone_from(routing),
            Change::Scope(server) => self.server.clone_from(server),
        }
    }
}

fn validate_server(server: Option<&str>) -> Result<(), AppError> {
    if server.is_some_and(|id| {
        id == "all"
            || !(1..=32).contains(&id.len())
            || !id
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'-'))
    }) {
        return Err(error(
            "地区编号只能包含 1–32 位小写字母、数字、下划线或短横线",
        ));
    }
    Ok(())
}

// Older releases stored a bearer for each import. Keep the active usable
// login, otherwise the most recently updated usable one. Preserve all configs.
pub(super) fn restore_login(
    store: &ProfileStore,
    index: &StoredIndex,
    summaries: &HashMap<String, ProfileSummary>,
    cleanup: bool,
) -> Result<Option<String>, AppError> {
    let mut profiles: Vec<_> = index
        .profiles
        .iter()
        .filter(|p| p.source_kind == ProfileSourceKind::SbmPortal)
        .collect();
    profiles.sort_by_key(|p| {
        (
            Some(&p.id) == index.active_profile_id.as_ref(),
            p.updated_at_ms,
        )
    });
    let mut owner = None;
    for profile in profiles.into_iter().rev() {
        let Ok(mut session) = store.read_portal_session::<Session>(&profile.id) else {
            continue;
        };
        if owner.is_none() && summaries.contains_key(&profile.id) && session.valid() {
            owner = Some(profile.id.clone());
        } else if cleanup && !session.access_token.is_empty() {
            session.access_token.clear();
            session.expires_ts = 0;
            store.write_portal_session(&profile.id, &session)?;
        }
    }
    Ok(owner)
}

pub(super) fn normalize_routing(raw: Option<String>) -> Result<Option<String>, AppError> {
    let Some(raw) = raw else {
        return Ok(None);
    };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }
    match trimmed {
        "global" | "cn" | "direct" => Ok(Some(trimmed.to_string())),
        _ => Err(error("分流方式仅支持全局代理、智能分流或全局直连")),
    }
}

#[derive(Deserialize)]
struct Status {
    enabled: bool,
    #[serde(default)]
    auth_modes: Vec<String>,
    #[serde(default)]
    config_formats: Vec<String>,
}

#[derive(Deserialize)]
struct Login {
    authenticated: bool,
    auth_mode: String,
    user_name: String,
    access_token: String,
    expires_ts: i64,
}

fn error(message: &str) -> AppError {
    AppError::new(ErrorCode::ValidationFailed, ErrorStage::Import, message)
}

fn expired() -> AppError {
    AppError::new(
        ErrorCode::PortalSessionExpired,
        ErrorStage::Import,
        "登录已过期，请重新登录",
    )
}

fn network(_: reqwest::Error) -> AppError {
    error("无法连接账号服务器，请检查网络是否正常")
}

fn invalid_response() -> AppError {
    error("服务器返回的数据格式异常，请稍后重试或联系管理员")
}

struct Portal<'a> {
    binding: Option<(&'a AppService, String)>,
    client: Client,
    origin: String,
}

pub(super) fn portal_origin(base: &str) -> Result<String, AppError> {
    let invalid = || {
        AppError::new(
            ErrorCode::UrlInvalid,
            ErrorStage::Import,
            "服务器地址格式无效",
        )
    };
    let url = Url::parse(base.trim()).map_err(|_| invalid())?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none()
        || url.port() == Some(0)
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || !matches!(url.path(), "/" | "/portal" | "/portal/")
        || base.contains(['\\', '\n', '\r', '\t', '@'])
    {
        return Err(invalid());
    }
    Ok(url.origin().ascii_serialization())
}

impl Portal<'_> {
    fn new(base: &str) -> Result<Self, AppError> {
        let origin = portal_origin(base)?;
        // Never forward credentials on redirects. Both HTTPS and plain HTTP centers are accepted
        // (a self-hosted LAN center may not have TLS).
        let client = Client::builder()
            .timeout(DEFAULT_FETCH_TIMEOUT)
            .redirect(reqwest::redirect::Policy::none())
            .no_proxy()
            .build()
            .map_err(network)?;
        Ok(Self {
            binding: None,
            client,
            origin,
        })
    }

    fn endpoint(&self, path: &str) -> String {
        format!("{}{API}/{path}", self.origin)
    }

    async fn check_status(&self) -> Result<(), AppError> {
        let status = read_json(self.client.get(self.endpoint("status")), false).await?;
        let status: Status = serde_json::from_slice(&status).map_err(|_| invalid_response())?;
        if !status.enabled {
            return Err(error("账号登录服务尚未开启，请联系管理员"));
        }
        let format_supported = if cfg!(windows) {
            status.config_formats.iter().any(|s| s == "windows-tun")
        } else {
            status
                .config_formats
                .iter()
                .any(|s| s == "tun" || s == "windows-tun")
        };
        if !status.auth_modes.iter().any(|s| s == "bearer") || !format_supported {
            return Err(error(
                "当前服务器版本过旧，暂不支持本客户端，请联系管理员升级",
            ));
        }
        Ok(())
    }

    async fn login(&self, name: &str, password: &str) -> Result<Session, AppError> {
        self.check_status().await?;
        let request = self.client.post(self.endpoint("login")).json(&serde_json::json!({
            "name": name, "password": password, "auth_mode": "bearer", "device_name": portal_device_name()
        }));
        let bytes = read_json(request, false).await?;
        self.decode_session(name, &bytes)
    }

    fn decode_session(&self, name: &str, bytes: &[u8]) -> Result<Session, AppError> {
        let login: Login = serde_json::from_slice(bytes).map_err(|_| invalid_response())?;
        if !login.authenticated
            || login.auth_mode != "bearer"
            || login.user_name != name
            || login.expires_ts <= Utc::now().timestamp()
            || !login.access_token.strip_prefix("sbm_ut_").is_some_and(|s| {
                s.len() == 43
                    && s.bytes()
                        .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
            })
        {
            return Err(invalid_response());
        }
        Ok(Session {
            origin: self.origin.clone(),
            user_name: login.user_name,
            access_token: login.access_token,
            expires_ts: login.expires_ts,
            quota_blocked: false,
            account_block: None,
            server: None,
            routing: None,
        })
    }

    async fn config(&self, session: &Session) -> Result<Vec<u8>, AppError> {
        if session.expires_ts <= Utc::now().timestamp() {
            return Err(expired());
        }
        let response = self
            .config_request(session)
            .header("Accept", "application/json")
            .send()
            .await
            .map_err(network)?;
        self.read_config(session, response).await
    }

    async fn read_config(
        &self,
        session: &Session,
        response: reqwest::Response,
    ) -> Result<Vec<u8>, AppError> {
        use sha2::{Digest, Sha256};
        if response.status() == StatusCode::CONFLICT {
            self.read_overview(session, false).await?.check_ready()?;
            return Err(error("配置或授权范围已变化，请检查节点权限后重新同步"));
        }
        if session.server.is_some() && response.status() == StatusCode::FORBIDDEN {
            return Err(error("账号未获授权使用该地区，请检查地区编号和权限"));
        }
        let digest = response.headers().get("X-Config-Sha256").cloned();
        let raw = self.read(session, response).await?;
        if let Some(expected) = digest {
            if expected.as_bytes() != hex::encode(Sha256::digest(&raw)).as_bytes() {
                return Err(error("配置摘要不匹配，已停止导入，请重新获取"));
            }
        }
        Ok(raw)
    }

    fn config_request(&self, session: &Session) -> RequestBuilder {
        let mut request = self
            .client
            .get(self.endpoint(CONFIG))
            .bearer_auth(&session.access_token);
        if let Some(id) = &session.server {
            request = request.query(&[("server", id)]);
        }
        if let Some(routing) = &session.routing {
            request = request.query(&[("routing", routing)]);
        }
        request
    }

    async fn request(
        &self,
        session: &Session,
        request: RequestBuilder,
    ) -> Result<Vec<u8>, AppError> {
        let response = request
            .header("Accept", "application/json")
            .send()
            .await
            .map_err(network)?;
        self.read(session, response).await
    }

    async fn read(
        &self,
        session: &Session,
        response: reqwest::Response,
    ) -> Result<Vec<u8>, AppError> {
        if response.status() == StatusCode::UNAUTHORIZED {
            if let Some((svc, id)) = &self.binding {
                svc.forget_token(id, session)?;
            }
        }
        read_response(response, true).await
    }
}

// Do not include server-provided error bodies, request URLs or credentials in diagnostics.
async fn read_json(request: RequestBuilder, config: bool) -> Result<Vec<u8>, AppError> {
    let response = request
        .header("Accept", "application/json")
        .send()
        .await
        .map_err(network)?;
    read_response(response, config).await
}

async fn read_response(
    mut response: reqwest::Response,
    authenticated: bool,
) -> Result<Vec<u8>, AppError> {
    match response.status() {
        StatusCode::OK => (),
        StatusCode::UNAUTHORIZED if authenticated => return Err(expired()),
        StatusCode::UNAUTHORIZED => return Err(error("用户名或密码错误，请检查后重试")),
        StatusCode::FORBIDDEN => return Err(error("暂无权限访问，请确认账号状态与分组权限")),
        StatusCode::CONFLICT if authenticated => {
            return Err(error(
                "暂时无法获取配置，请联系管理员检查账号权限、节点状态和分流规则",
            ))
        }
        StatusCode::BAD_REQUEST => return Err(error("用户名或登录信息格式不正确，请重新检查")),
        StatusCode::TOO_MANY_REQUESTS => {
            let wait = response
                .headers()
                .get("Retry-After")
                .and_then(|s| s.to_str().ok())
                .and_then(|s| s.parse::<u32>().ok());
            return Err(match wait {
                Some(seconds) => error(&format!("操作太频繁，请 {seconds} 秒后再试")),
                None => error("操作太频繁，请稍后再试"),
            }
            .retryable(true));
        }
        StatusCode::NOT_FOUND => return Err(error("服务器暂不支持此功能，请联系管理员")),
        s if s.is_redirection() => return Err(error("服务器发生了异常跳转，请联系管理员检查配置")),
        s if s.is_server_error() => return Err(error("账号服务器暂时繁忙，请稍后重试")),
        _ => return Err(invalid_response()),
    }
    let limit = if authenticated {
        MAX_CONFIG_BYTES
    } else {
        64 * 1024
    };
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(network)? {
        if chunk.len() > limit - bytes.len() {
            return Err(AppError::new(
                ErrorCode::InputTooLarge,
                ErrorStage::Import,
                "服务器返回的配置文件过大（超过 2 MiB 上限）",
            ));
        }
        bytes.extend_from_slice(&chunk);
    }
    Ok(bytes)
}

impl AppService {
    // Call under the publication lock. A preview alone never owns a login.
    fn check_login_available(&self, inner: &AppInner) -> Result<(), AppError> {
        if let Some(id) = &inner.portal_profile_id {
            if self.store.read_portal_session::<Session>(id)?.valid() {
                return Err(error("本机同时只能登录一个账号，请先退出当前账号"));
            }
        }
        Ok(())
    }

    pub(super) fn check_login_candidate(
        &self,
        inner: &AppInner,
        secret: &Option<SourceSecret>,
    ) -> Result<(), AppError> {
        if let Some(SourceSecret::Portal(session)) = secret {
            self.check_login_available(inner)?;
            if !session.valid() {
                return Err(expired());
            }
        }
        Ok(())
    }

    fn login_for_profile(&self, inner: &AppInner, id: &str) -> Result<Session, AppError> {
        let signed_out = || {
            AppError::new(
                ErrorCode::PortalSignedOut,
                ErrorStage::Import,
                "当前账号已退出登录，重新登录后可继续同步",
            )
        };
        if inner.portal_profile_id.as_deref() != Some(id) {
            return Err(signed_out());
        }
        let session: Session = self.store.read_portal_session(id)?;
        if session.access_token.is_empty() {
            return Err(signed_out());
        }
        Ok(session)
    }

    pub(super) fn ensure_portal_login(&self, inner: &AppInner, id: &str) -> Result<Session, AppError> {
        let session = self.login_for_profile(inner, id)?;
        if !session.valid() {
            return Err(expired());
        }
        Ok(session)
    }

    pub async fn preview_portal_login(
        &self,
        base_url: String,
        user_name: String,
        password: String,
        profile_id: Option<String>,
    ) -> Result<ImportPreview, AppError> {
        self.preview_scoped_login(base_url, user_name, password, profile_id, None)
            .await
    }

    pub async fn preview_scoped_login(
        &self,
        base_url: String,
        user_name: String,
        password: String,
        profile_id: Option<String>,
        server: Option<String>,
    ) -> Result<ImportPreview, AppError> {
        self.preview_login_with_routing(base_url, user_name, password, profile_id, server, None)
            .await
    }

    pub async fn preview_login_with_routing(
        &self,
        base_url: String,
        user_name: String,
        password: String,
        profile_id: Option<String>,
        server: Option<String>,
        requested: Option<String>,
    ) -> Result<ImportPreview, AppError> {
        match self
            .begin_portal_login(base_url, user_name, password, profile_id, server, requested)
            .await?
        {
            LoginStep::Ready(preview) => Ok(*preview),
            LoginStep::Waiting {
                waiting_id,
                reason,
                servers,
                ..
            } => {
                self.discard_portal_login(&waiting_id).await;
                let message = if reason == "node_pending" {
                    "节点正在下发配置，请稍后再试"
                } else {
                    "节点配置异常，请联系管理员检查"
                };
                let ids = servers.into_keys().take(5).collect::<Vec<_>>().join("、");
                if ids.is_empty() {
                    Err(error(message))
                } else {
                    Err(error(&format!("{message}。可先使用的地区：{ids}")))
                }
            }
        }
    }

    pub async fn begin_portal_login(
        &self,
        base_url: String,
        user_name: String,
        password: String,
        profile_id: Option<String>,
        mut server: Option<String>,
        requested: Option<String>,
    ) -> Result<LoginStep, AppError> {
        let portal = Portal::new(&base_url)?;
        let name = user_name.trim();
        if name.is_empty() || password.is_empty() {
            return Err(error("请输入用户名和密码"));
        }
        let keep_routing = requested.is_none();
        let mut routing = normalize_routing(requested)?;
        let title = if let Some(id) = &profile_id {
            let title = {
                let inner = self.inner.lock().unwrap();
                inner
                    .index
                    .profiles
                    .iter()
                    .find(|p| p.id == *id && p.source_kind == ProfileSourceKind::SbmPortal)
                    .ok_or_else(|| error("找不到原来的账号配置，请重新登录"))?
                    .name
                    .clone()
            };
            let old: Session = self.store.read_portal_session(id)?;
            if old.origin != portal.origin || old.user_name != name {
                return Err(error(
                    "更新此配置需使用原来的服务器和账号；如需换号，请先退出当前登录",
                ));
            }
            server = old.server;
            // Omitted on re-login preserves the previous choice. Empty means inherit.
            if keep_routing {
                routing = old.routing;
            }
            title
        } else {
            match &server {
                Some(id) => format!("澄流账号 · {name}（{id}）"),
                None => format!("澄流账号 · {name}"),
            }
        };
        validate_server(server.as_deref())?;
        let _auth = self.portal_auth.lock().await;
        // Supersede an abandoned preview or staged login before issuing a
        // new bearer. A concurrent commit must win or lose under this lock.
        let abandoned = {
            let mut inner = self.inner.lock().unwrap();
            self.check_login_available(&inner)?;
            let mut abandoned = inner.waiting_login.take().map(|login| login.session);
            let mut keep = |secret: &Option<SourceSecret>| {
                if let Some(SourceSecret::Portal(s)) = secret {
                    abandoned = Some(s.clone());
                    return false;
                }
                true
            };
            inner.previews.retain(|_, p| keep(&p.source_secret));
            inner.staged.retain(|_, p| keep(&p.source_secret));
            abandoned
        };
        if let Some(previous) = abandoned {
            self.revoke_portal_sessions(vec![previous]).await;
        }
        let mut session = portal.login(name, &password).await?;
        session.server = server;
        session.routing = routing;
        self.advance_login(
            WaitingLogin {
                id: Uuid::new_v4().to_string(),
                session,
                title,
                profile_id,
                servers: BTreeMap::new(),
            },
            true,
        )
        .await
    }

    pub async fn resume_portal_login(
        &self,
        waiting_id: String,
        server: Option<String>,
    ) -> Result<LoginStep, AppError> {
        let _auth = self.portal_auth.lock().await;
        let mut login = {
            let mut inner = self.inner.lock().unwrap();
            let Some(waiting) = inner.waiting_login.as_ref().filter(|l| l.id == waiting_id) else {
                return Err(error("本次登录已结束，请重新登录"));
            };
            if let Some(id) = &server {
                validate_server(Some(id))?;
                if !waiting.servers.contains_key(id) {
                    return Err(error("请选择本次登录已就绪的服务器"));
                }
            }
            inner.waiting_login.take().unwrap()
        };
        if let Some(id) = server {
            login.title = format!("澄流账号 · {}（{id}）", login.session.user_name);
            login.session.server = Some(id);
        }
        self.advance_login(login, false).await
    }

    // The caller holds portal_auth. A new login, cancellation and a poll
    // cannot race to publish or revoke the same device session.
    async fn advance_login(
        &self,
        mut login: WaitingLogin,
        first: bool,
    ) -> Result<LoginStep, AppError> {
        let session = login.session.clone();
        let result = async {
            if !session.valid() {
                return Err(expired());
            }
            let portal = Portal::new(&session.origin)?;
            let overview = portal.read_overview(&session, first).await?;
            if let Some(
                reason @ ("node_pending" | "node_stale" | "node_failed" | "rollback_failed"),
            ) = overview.account.config_blocked_reason.as_deref()
            {
                if session.server.is_none() && login.profile_id.is_none() {
                    login.servers = overview.available_servers();
                } else {
                    login.servers.clear();
                }
                if reason == "node_pending" || !login.servers.is_empty() {
                    let nodes = overview.nodes.iter().filter(|n| n.enabled);
                    let step = LoginStep::Waiting {
                        waiting_id: login.id.clone(),
                        applied: nodes.clone().filter(|n| n.status == "applied").count(),
                        enabled: nodes.count(),
                        reason: reason.into(),
                        servers: login.servers.clone(),
                    };
                    self.inner.lock().unwrap().waiting_login = Some(login);
                    return Ok(step);
                }
            }
            let preview = self
                .portal_preview(
                    &portal,
                    session.clone(),
                    login.title,
                    login.profile_id,
                    Some(SourceSecret::Portal(session.clone())),
                    overview,
                )
                .await?;
            Ok(LoginStep::Ready(Box::new(preview)))
        }
        .await;
        if result.is_err() {
            self.revoke_portal_sessions(vec![session]).await;
        }
        result
    }

    pub(in crate::service) async fn revoke_portal_sessions(&self, sessions: Vec<Session>) -> bool {
        let mut confirmed = true;
        let mut seen = std::collections::HashSet::new();
        for session in sessions
            .into_iter()
            .filter(|session| seen.insert(session.token().to_owned()))
        {
            if session.revoke_unused().await {
                continue;
            }
            confirmed = false;
            let mut inner = self.inner.lock().unwrap();
            if !inner
                .pending_portal_revocations
                .iter()
                .any(|pending| pending.token() == session.token())
            {
                inner.pending_portal_revocations.push(session);
            }
        }
        confirmed
    }

    pub async fn discard_portal_login(&self, candidate_id: &str) -> bool {
        let _auth = self.portal_auth.lock().await;
        let sessions = {
            let mut inner = self.inner.lock().unwrap();
            let mut sessions = std::mem::take(&mut inner.pending_portal_revocations);
            if let Some(login) = inner
                .waiting_login
                .take_if(|login| login.id == candidate_id)
            {
                sessions.push(login.session);
            } else {
                let session = inner
                    .previews
                    .get(candidate_id)
                    .map(|p| &p.source_secret)
                    .or_else(|| inner.staged.get(candidate_id).map(|p| &p.source_secret))
                    .and_then(|secret| match secret {
                        Some(SourceSecret::Portal(session)) => Some(session.clone()),
                        _ => None,
                    });
                if let Some(session) = session {
                    inner.previews.remove(candidate_id);
                    inner.staged.remove(candidate_id);
                    sessions.push(session);
                }
            }
            sessions
        };
        self.revoke_portal_sessions(sessions).await
    }

    pub async fn cleanup_unused_portal_logins(&self) -> bool {
        let _auth = self.portal_auth.lock().await;
        let sessions = {
            let mut inner = self.inner.lock().unwrap();
            let mut sessions = std::mem::take(&mut inner.pending_portal_revocations);
            if let Some(login) = inner.waiting_login.take() {
                sessions.push(login.session);
            }
            inner.previews.retain(|_, preview| {
                match &preview.source_secret {
                    Some(SourceSecret::Portal(session)) => {
                        sessions.push(session.clone());
                    }
                    Some(SourceSecret::PortalChange(_)) => {}
                    _ => return true,
                }
                false
            });
            inner.staged.retain(|_, staged| {
                match &staged.source_secret {
                    Some(SourceSecret::Portal(session)) => {
                        sessions.push(session.clone());
                    }
                    Some(SourceSecret::PortalChange(_)) => {}
                    _ => return true,
                }
                false
            });
            sessions
        };
        self.revoke_portal_sessions(sessions).await
    }

    pub async fn preview_portal_scope(
        &self,
        id: String,
        server: Option<String>,
    ) -> Result<ImportPreview, AppError> {
        validate_server(server.as_deref())?;
        self.preview_portal_change(id, Change::Scope(server)).await
    }

    pub async fn preview_portal_routing(
        &self,
        id: String,
        routing: Option<String>,
    ) -> Result<ImportPreview, AppError> {
        let routing = normalize_routing(routing)?;
        self.preview_portal_change(id, Change::Routing(routing))
            .await
    }

    async fn preview_portal_change(
        &self,
        id: String,
        change: Change,
    ) -> Result<ImportPreview, AppError> {
        let (portal, mut session, profile) = self.portal_context(&id).await?;
        session.apply_change(&change);
        let overview = portal.overview(&session).await?;
        self.portal_preview(
            &portal,
            session,
            profile.name,
            Some(id),
            Some(SourceSecret::PortalChange(change)),
            overview,
        )
        .await
    }

    pub(super) async fn refresh_portal(
        &self,
        id: String,
        name: String,
    ) -> Result<ImportPreview, AppError> {
        let (portal, session, _) = self.portal_context(&id).await?;
        let overview = portal.read_overview(&session, false).await?;
        self.portal_preview(&portal, session, name, Some(id), None, overview)
            .await
    }

    async fn portal_preview(
        &self,
        portal: &Portal<'_>,
        session: Session,
        title: String,
        id: Option<String>,
        secret: Option<SourceSecret>,
        overview: Overview,
    ) -> Result<ImportPreview, AppError> {
        let mut catalog = overview.catalog()?;
        let mut raw = portal.config(&session).await?;
        self.verify_catalog(portal, &session, &mut raw, &mut catalog)
            .await?;
        let (scheme, host) = portal.origin.split_once("://").unwrap();
        self.create_preview(
            raw,
            title,
            ProfileSourceKind::SbmPortal,
            secret,
            Some(host.to_string()),
            scheme == "http",
            id,
            Some(&catalog),
        )
    }
}
