use super::*;
use reqwest::{Client, RequestBuilder, StatusCode};
use serde::{Deserialize, Serialize};
use url::Url;

const API: &str = "/api/v1/portal";
const CONFIG: &str = "config?format=windows-tun&protocols=tuic,vless,hysteria2";

mod account;
mod management;
mod sync;

// This object stays in Rust. Never include the session in a bridge response.
#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Session {
    origin: String,
    user_name: String,
    access_token: String,
    expires_ts: i64,
    #[serde(default)]
    server: Option<String>,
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
        "SBM 登录已失效，请重新登录",
    )
}

fn network(_: reqwest::Error) -> AppError {
    error("无法连接 SBM，请检查中心地址、HTTPS 证书和网络连接")
}

fn invalid_response() -> AppError {
    error("中心响应格式不正确，请检查 SBM 地址和版本")
}

struct Portal<'a> {
    binding: Option<(&'a AppService, String)>,
    client: Client,
    origin: String,
}

impl Portal<'_> {
    fn new(base: &str, test_loopback: bool) -> Result<Self, AppError> {
        let invalid = || {
            AppError::new(
                ErrorCode::UrlInvalid,
                ErrorStage::Import,
                "请输入可信的 HTTPS 中心地址，例如 https://panel.example.com",
            )
        };
        let url = Url::parse(base.trim()).map_err(|_| invalid())?;
        let local_test =
            test_loopback && url.scheme() == "http" && url.host_str() == Some("127.0.0.1");
        if !(url.scheme() == "https" || local_test)
            || url.host_str().is_none()
            || !url.username().is_empty()
            || url.password().is_some()
            || url.query().is_some()
            || url.fragment().is_some()
            || !matches!(url.path(), "/" | "/portal" | "/portal/")
            || base.contains(['\\', '\n', '\r', '\t', '@'])
        {
            return Err(invalid());
        }
        // Never forward credentials on redirects. A self-hosted center may use a private HTTPS origin.
        let client = Client::builder()
            .timeout(DEFAULT_FETCH_TIMEOUT)
            .redirect(reqwest::redirect::Policy::none())
            .no_proxy()
            .build()
            .map_err(network)?;
        Ok(Self {
            binding: None,
            client,
            origin: url.origin().ascii_serialization(),
        })
    }

    fn endpoint(&self, path: &str) -> String {
        format!("{}{API}/{path}", self.origin)
    }

    async fn check_status(&self) -> Result<(), AppError> {
        let status = read_json(self.client.get(self.endpoint("status")), false).await?;
        let status: Status = serde_json::from_slice(&status).map_err(|_| invalid_response())?;
        if !status.enabled {
            return Err(error("SBM 用户门户未启用，请联系管理员"));
        }
        if !status.auth_modes.iter().any(|s| s == "bearer")
            || !status.config_formats.iter().any(|s| s == "windows-tun")
        {
            return Err(error("此中心不支持桌面登录或 Windows TUN 配置，请升级 SBM"));
        }
        Ok(())
    }

    async fn login(&self, name: &str, password: &str) -> Result<Session, AppError> {
        self.check_status().await?;
        let request = self.client.post(self.endpoint("login")).json(&serde_json::json!({
            "name": name, "password": password, "auth_mode": "bearer", "device_name": "澄流 Windows"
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
            server: None,
        })
    }

    async fn config(&self, session: &Session) -> Result<Vec<u8>, AppError> {
        if session.expires_ts <= Utc::now().timestamp() {
            return Err(expired());
        }
        self.request(session, self.config_request(session)).await
    }

    fn config_request(&self, session: &Session) -> RequestBuilder {
        let request = self
            .client
            .get(self.endpoint(CONFIG))
            .bearer_auth(&session.access_token);
        match &session.server {
            Some(id) => request.query(&[("server", id)]),
            None => request,
        }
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
        StatusCode::UNAUTHORIZED => return Err(error("用户名或密码错误，或账号尚未获准登录")),
        StatusCode::FORBIDDEN => {
            return Err(error("无权访问，请确认用户门户、账号状态和用户组授权"))
        }
        StatusCode::CONFLICT if authenticated => {
            return Err(error(
                "暂时无法获取配置，请检查用户组授权、TUIC / VLESS / Hysteria2 节点和发布回执",
            ))
        }
        StatusCode::BAD_REQUEST => return Err(error("请检查 SBM 用户名和登录参数")),
        StatusCode::TOO_MANY_REQUESTS => {
            let wait = response
                .headers()
                .get("Retry-After")
                .and_then(|s| s.to_str().ok())
                .and_then(|s| s.parse::<u32>().ok());
            return Err(match wait {
                Some(seconds) => error(&format!("操作过于频繁，请在 {seconds} 秒后重试")),
                None => error("操作过于频繁，请稍后重试"),
            }
            .retryable(true));
        }
        StatusCode::NOT_FOUND => return Err(error("中心未提供此功能，请检查版本和服务地址")),
        s if s.is_redirection() => return Err(error("中心返回了跳转，请直接填写最终 HTTPS 地址")),
        s if s.is_server_error() => return Err(error("SBM 服务暂不可用，请稍后重试")),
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
                "SBM 响应过大，配置上限为 2 MiB",
            ));
        }
        bytes.extend_from_slice(&chunk);
    }
    Ok(bytes)
}

impl AppService {
    pub(super) fn ensure_portal_login(&self, id: &str) -> Result<(), AppError> {
        let session: Session = self.store.read_portal_session(id)?;
        if session.access_token.is_empty() || session.expires_ts <= Utc::now().timestamp() {
            return Err(expired());
        }
        Ok(())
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
        mut server: Option<String>,
    ) -> Result<ImportPreview, AppError> {
        let portal = Portal::new(&base_url, self.cfg.allow_loopback_urls_for_tests)?;
        let name = user_name.trim();
        if name.is_empty() || password.is_empty() {
            return Err(error("请填写用户名和密码"));
        }
        let title = if let Some(id) = &profile_id {
            let title = {
                let inner = self.inner.lock().unwrap();
                inner
                    .index
                    .profiles
                    .iter()
                    .find(|p| p.id == *id && p.source_kind == ProfileSourceKind::SbmPortal)
                    .ok_or_else(|| error("未找到原 SBM 配置"))?
                    .name
                    .clone()
            };
            let old: Session = self.store.read_portal_session(id)?;
            if old.origin != portal.origin || old.user_name != name {
                return Err(error("请使用原中心和账号重新登录，切换账号请添加新配置"));
            }
            server = old.server;
            title
        } else {
            let host = portal.origin.split_once("://").unwrap().1;
            match &server {
                Some(id) => format!("SBM · {host} · {id}"),
                None => format!("SBM · {host}"),
            }
        };
        let mut session = portal.login(name, &password).await?;
        session.server = server;
        let result = self
            .portal_preview(&portal, session.clone(), title, profile_id, true)
            .await;
        if result.is_err() {
            // Avoid leaving an unused device session after a failed initial download.
            let _ = portal
                .client
                .post(portal.endpoint("logout"))
                .bearer_auth(&session.access_token)
                .timeout(std::time::Duration::from_secs(3))
                .json(&serde_json::json!({}))
                .send()
                .await;
        }
        result
    }

    pub(super) async fn refresh_portal(
        &self,
        id: String,
        name: String,
    ) -> Result<ImportPreview, AppError> {
        let (portal, session, _) = self.portal_context(&id).await?;
        self.portal_preview(&portal, session, name, Some(id), false)
            .await
    }

    async fn portal_preview(
        &self,
        portal: &Portal<'_>,
        session: Session,
        title: String,
        id: Option<String>,
        new_session: bool,
    ) -> Result<ImportPreview, AppError> {
        if new_session {
            portal.overview(&session).await?.check_ready()?;
        }
        let raw = portal.config(&session).await?;
        let host = portal.origin.split_once("://").unwrap().1.to_string();
        self.create_preview(
            raw,
            title,
            ProfileSourceKind::SbmPortal,
            new_session.then_some(SourceSecret::Portal(session)),
            Some(host),
            false,
            id,
        )
    }
}
