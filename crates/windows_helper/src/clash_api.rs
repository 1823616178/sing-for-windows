use chengliu_contract::{AppError, ErrorCode, ErrorStage, LocalProxyRoutingMode, ProbeIssue};
use chengliu_contract::{TrafficPoint, MAX_TRAFFIC_POINTS};
use futures_util::StreamExt;
use percent_encoding::{utf8_percent_encode, AsciiSet, NON_ALPHANUMERIC};
use serde::Deserialize;
use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::time::Instant;

/// Strict path-segment percent-encoding set: encodes spaces, Chinese UTF-8 bytes, `/`, `?`, `#`, `%`, etc.
const PATH_SEGMENT_ENCODE_SET: &AsciiSet = &NON_ALPHANUMERIC
    .remove(b'-')
    .remove(b'_')
    .remove(b'.')
    .remove(b'~');

#[derive(Debug, Clone)]
pub struct ClashApiClient {
    base_url: String,
    secret: String,
    http: reqwest::Client,
}

#[derive(Debug, Deserialize)]
struct ProxiesResponse {
    proxies: HashMap<String, ProxyEntry>,
}

#[derive(Debug, Deserialize)]
struct ProxyEntry {
    #[serde(default)]
    now: Option<String>,
    #[serde(default)]
    all: Vec<String>,
}

#[derive(Debug, Clone)]
pub struct SelectorSnapshot {
    pub group_tag: String,
    pub active_node: String,
    pub members: Vec<String>,
}

const TRAFFIC_TIMEOUT: Duration = Duration::from_secs(3);
const SELECT_PUT_TIMEOUT: Duration = Duration::from_secs(12);

#[derive(Debug, Deserialize)]
struct TrafficFrame {
    up: u64,
    down: u64,
}

#[derive(Debug, Default)]
struct TrafficBuffer {
    latest: Option<(Instant, TrafficPoint)>,
    pending: VecDeque<TrafficPoint>,
}

#[derive(Debug, Default)]
pub struct LiveTrafficState {
    buffer: Mutex<TrafficBuffer>,
}

impl LiveTrafficState {
    fn record(&self, received: Instant, timestamp_ms: i64, frame: TrafficFrame) {
        let mut buffer = self.buffer.lock().unwrap();
        // Multiple NDJSON frames can arrive in the same socket read.
        let timestamp_ms = buffer.latest.as_ref().map_or(timestamp_ms, |(_, p)| {
            if p.timestamp_ms.saturating_sub(timestamp_ms) < 1000 {
                timestamp_ms.max(p.timestamp_ms.saturating_add(1))
            } else {
                timestamp_ms
            }
        });
        let point = TrafficPoint {
            timestamp_ms,
            download_bps: frame.down,
            upload_bps: frame.up,
        };
        if buffer.pending.len() >= MAX_TRAFFIC_POINTS {
            buffer.pending.pop_front();
        }
        buffer.pending.push_back(point.clone());
        buffer.latest = Some((received, point));
    }

    // Status queries must not consume samples intended for the periodic monitor.
    pub fn report(&self, poll: bool) -> (Option<TrafficPoint>, Vec<TrafficPoint>) {
        let mut buffer = self.buffer.lock().unwrap();
        let latest = buffer
            .latest
            .as_ref()
            .and_then(|(at, point)| (at.elapsed() < TRAFFIC_TIMEOUT).then(|| point.clone()));
        let earlier = if poll {
            if latest.is_some() && buffer.pending.back() == latest.as_ref() {
                buffer.pending.pop_back();
            }
            buffer.pending.drain(..).collect()
        } else {
            Vec::new()
        };
        (latest, earlier)
    }

    pub fn sample(&self) -> Option<(i64, u64, u64)> {
        self.report(false)
            .0
            .map(|p| (p.timestamp_ms, p.download_bps, p.upload_bps))
    }
}

fn classify_request(error: reqwest::Error) -> ProbeIssue {
    if error.is_timeout() {
        ProbeIssue::Timeout
    } else if error.is_connect() {
        ProbeIssue::Connect
    } else if error.is_decode() {
        ProbeIssue::InvalidResponse
    } else {
        ProbeIssue::Transport
    }
}

impl ClashApiClient {
    pub fn new(port: u16, secret: String) -> Result<Self, AppError> {
        let http = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(3))
            .timeout(Duration::from_secs(5))
            .build()
            .map_err(|_| {
                AppError::new(
                    ErrorCode::Internal,
                    ErrorStage::ControlApi,
                    "无法初始化本机控制接口客户端",
                )
            })?;
        Ok(Self {
            base_url: format!("http://127.0.0.1:{port}"),
            secret,
            http,
        })
    }

    // Use a fixed public endpoint. IPC callers cannot supply a URL or request headers.
    pub async fn probe_delay(&self, member: &str) -> Option<u32> {
        if matches!(member, "" | "." | "..") {
            return None;
        }
        #[derive(Deserialize)]
        struct Delay {
            delay: u32,
        }
        let url = format!(
            "{}/proxies/{}/delay",
            self.base_url,
            encode_group_segment(member)
        );
        let response = self
            .http
            .get(url)
            .bearer_auth(&self.secret)
            .query(&[
                ("url", "https://www.gstatic.com/generate_204"),
                ("timeout", "3500"),
            ])
            .timeout(Duration::from_secs(4))
            .send()
            .await
            .ok()?
            .error_for_status()
            .ok()?;
        let value = response.json::<Delay>().await.ok()?.delay;
        (value > 0).then_some(value)
    }

    async fn read_control<T: serde::de::DeserializeOwned>(
        &self,
        path: &str,
    ) -> Result<T, ProbeIssue> {
        let response = self
            .http
            .get(format!("{}/{path}", self.base_url))
            .bearer_auth(&self.secret)
            .send()
            .await
            .map_err(classify_request)?;
        if !response.status().is_success() {
            return Err(ProbeIssue::Http(response.status().as_u16()));
        }
        response.json().await.map_err(classify_request)
    }

    pub async fn get_version(&self) -> Result<String, ProbeIssue> {
        let val: serde_json::Value = self.read_control("version").await?;
        Ok(val
            .get("version")
            .and_then(|v| v.as_str())
            .unwrap_or("unknown")
            .to_string())
    }

    pub async fn get_selector(&self, group_tag: &str) -> Result<SelectorSnapshot, AppError> {
        self.read_single_selector(group_tag).await.map_err(|issue| {
            let code = if issue == ProbeIssue::SelectorMissing {
                ErrorCode::SelectorMemberMissing
            } else {
                ErrorCode::ControlApiLost
            };
            let message = match issue {
                ProbeIssue::SelectorMissing => "内核中未找到节点选择组".to_string(),
                ProbeIssue::Http(status) => format!("控制接口 /proxies 返回异常状态码 ({status})"),
                ProbeIssue::InvalidResponse => "控制接口 /proxies 响应格式无效".to_string(),
                _ => "读取节点选择组状态失败".to_string(),
            };
            AppError::new(code, ErrorStage::ControlApi, message)
                .retryable(code == ErrorCode::ControlApiLost)
        })
    }

    async fn read_single_selector(&self, group_tag: &str) -> Result<SelectorSnapshot, ProbeIssue> {
        if matches!(group_tag, "" | "." | "..") {
            return Err(ProbeIssue::SelectorMissing);
        }
        let path = format!("proxies/{}", encode_group_segment(group_tag));
        match self.read_control::<ProxyEntry>(&path).await {
            Ok(entry) if !entry.all.is_empty() || entry.now.is_some() => Ok(SelectorSnapshot {
                group_tag: group_tag.to_string(),
                active_node: entry.now.unwrap_or_default(),
                members: entry.all,
            }),
            Ok(_) | Err(ProbeIssue::Http(404)) => Err(ProbeIssue::SelectorMissing),
            Err(issue) => Err(issue),
        }
    }

    pub(super) async fn probe_selector(
        &self,
        group_tag: &str,
    ) -> Result<SelectorSnapshot, ProbeIssue> {
        let parsed: ProxiesResponse = self.read_control("proxies").await?;
        let entry = parsed
            .proxies
            .get(group_tag)
            .ok_or(ProbeIssue::SelectorMissing)?;
        let active_node = entry.now.clone().unwrap_or_default();
        Ok(SelectorSnapshot {
            group_tag: group_tag.to_string(),
            active_node,
            members: entry.all.clone(),
        })
    }

    /// Switch selector member via `PUT /proxies/{encoded_group}` and ALWAYS read back
    /// via `GET /proxies/{encoded_group}`. When `known_members` is supplied from the
    /// live session, skip the redundant pre-PUT lookup so switching only takes two
    /// loopback requests.
    pub async fn select_member(
        &self,
        group_tag: &str,
        member_tag: &str,
        known_members: Option<&[String]>,
    ) -> Result<SelectorSnapshot, AppError> {
        self.select_member_with_timeout(group_tag, member_tag, known_members, SELECT_PUT_TIMEOUT)
            .await
    }

    async fn select_member_with_timeout(
        &self,
        group_tag: &str,
        member_tag: &str,
        known_members: Option<&[String]>,
        put_timeout: Duration,
    ) -> Result<SelectorSnapshot, AppError> {
        if let Some(members) = known_members {
            if !members.iter().any(|m| m == member_tag) {
                return Err(AppError::new(
                    ErrorCode::SelectorMemberMissing,
                    ErrorStage::ControlApi,
                    format!("当前配置中没有找到节点「{member_tag}」"),
                ));
            }
        } else {
            let before = self.get_selector(group_tag).await?;
            if !before.members.iter().any(|m| m == member_tag) {
                return Err(AppError::new(
                    ErrorCode::SelectorMemberMissing,
                    ErrorStage::ControlApi,
                    format!("当前配置中没有找到节点「{member_tag}」"),
                ));
            }
        }

        let encoded_group = encode_group_segment(group_tag);
        let url = format!("{}/proxies/{encoded_group}", self.base_url);
        let body = serde_json::json!({ "name": member_tag });

        let put_result = self
            .http
            .put(&url)
            .bearer_auth(&self.secret)
            .json(&body)
            .timeout(put_timeout)
            .send()
            .await;

        match put_result {
            Ok(resp) => {
                if resp.status() == reqwest::StatusCode::BAD_REQUEST {
                    return Err(AppError::new(
                        ErrorCode::SelectorMemberMissing,
                        ErrorStage::ControlApi,
                        format!("当前配置中没有找到节点「{member_tag}」"),
                    ));
                }
                if !resp.status().is_success() {
                    return Err(AppError::new(
                        ErrorCode::ControlApiLost,
                        ErrorStage::ControlApi,
                        format!(
                            "切换节点失败，代理核心返回异常 ({})",
                            resp.status().as_u16()
                        ),
                    ));
                }
            }
            Err(_) => {
                // Under TUN/gVisor, sing-box may have already updated the selector
                // while synchronously interrupting existing connections past the PUT
                // timeout. Read back once before reporting a false failure.
                if let Ok(after) = self.get_selector(group_tag).await {
                    if after.active_node == member_tag {
                        return Ok(after);
                    }
                }
                return Err(AppError::new(
                    ErrorCode::ControlApiLost,
                    ErrorStage::ControlApi,
                    "切换节点请求发送失败，已保持当前节点不变",
                )
                .retryable(true));
            }
        }

        // Mandatory read-back verification (03-core-config.md & W02).
        let after = self.get_selector(group_tag).await?;
        if after.active_node != member_tag {
            return Err(AppError::new(
                ErrorCode::ControlApiLost,
                ErrorStage::ControlApi,
                "节点未能成功切换，已同步显示当前实际使用的节点",
            ));
        }
        Ok(after)
    }

    /// Read active Clash routing mode via `GET /configs`.
    pub async fn get_mode(&self) -> Result<Option<LocalProxyRoutingMode>, AppError> {
        #[derive(Deserialize)]
        struct ConfigsResponse {
            #[serde(default)]
            mode: Option<String>,
        }
        let url = format!("{}/configs", self.base_url);
        let resp = self
            .http
            .get(&url)
            .bearer_auth(&self.secret)
            .send()
            .await
            .map_err(|_| {
                AppError::new(
                    ErrorCode::ControlApiLost,
                    ErrorStage::ControlApi,
                    "读取内核代理模式失败",
                )
                .retryable(true)
            })?;
        if !resp.status().is_success() {
            return Err(AppError::new(
                ErrorCode::ControlApiLost,
                ErrorStage::ControlApi,
                format!(
                    "控制接口 /configs 返回异常状态码 ({})",
                    resp.status().as_u16()
                ),
            ));
        }
        let parsed: ConfigsResponse = resp.json().await.map_err(|_| {
            AppError::new(
                ErrorCode::ControlApiLost,
                ErrorStage::ControlApi,
                "控制接口 /configs 响应格式无效",
            )
        })?;
        Ok(parsed
            .mode
            .as_deref()
            .and_then(LocalProxyRoutingMode::from_clash_mode))
    }

    /// Switch Clash routing mode (`rule` / `global`) via `PATCH /configs` and read back to confirm.
    pub async fn set_mode(
        &self,
        mode: LocalProxyRoutingMode,
    ) -> Result<LocalProxyRoutingMode, AppError> {
        let url = format!("{}/configs", self.base_url);
        let body = serde_json::json!({ "mode": mode.as_clash_mode() });
        let resp = self
            .http
            .patch(&url)
            .bearer_auth(&self.secret)
            .json(&body)
            .send()
            .await
            .map_err(|_| {
                AppError::new(
                    ErrorCode::ControlApiLost,
                    ErrorStage::ControlApi,
                    "切换分流模式失败，请稍后重试",
                )
                .retryable(true)
            })?;
        if !resp.status().is_success() {
            return Err(AppError::new(
                ErrorCode::ControlApiLost,
                ErrorStage::ControlApi,
                format!("切换分流模式被拒绝 ({})", resp.status().as_u16()),
            ));
        }
        let after = self.get_mode().await?;
        if after != Some(mode) {
            return Err(AppError::new(
                ErrorCode::ControlApiLost,
                ErrorStage::ControlApi,
                "分流模式未能生效，已恢复显示当前实际模式",
            ));
        }
        Ok(mode)
    }

    /// Spawn a background task streaming `GET /traffic` into `LiveTrafficState`.
    pub fn spawn_traffic_watcher(
        &self,
        state: Arc<LiveTrafficState>,
        shutdown: tokio::sync::watch::Receiver<bool>,
    ) -> tokio::task::JoinHandle<()> {
        let base_url = self.base_url.clone();
        let secret = self.secret.clone();
        tokio::spawn(async move {
            let Ok(client) = reqwest::Client::builder()
                .no_proxy()
                .redirect(reqwest::redirect::Policy::none())
                .connect_timeout(TRAFFIC_TIMEOUT)
                .build()
            else {
                return;
            };
            let url = format!("{base_url}/traffic");
            let mut shutdown = shutdown;
            while !*shutdown.borrow() {
                let watch = async {
                    let req = client.get(&url).bearer_auth(&secret).send();
                    let Ok(Ok(response)) = tokio::time::timeout(TRAFFIC_TIMEOUT, req).await else {
                        return;
                    };
                    if !response.status().is_success() {
                        return;
                    }
                    let mut stream = response.bytes_stream();
                    let mut line = Vec::with_capacity(256);
                    let mut deadline = Instant::now() + TRAFFIC_TIMEOUT;
                    loop {
                        // Only complete valid frames extend the deadline, never headers,
                        // partial bytes, malformed frames or keep-alives.
                        let chunk = tokio::select! {
                            biased;
                            _ = tokio::time::sleep_until(deadline) => return,
                            chunk = stream.next() => chunk,
                        };
                        let Some(Ok(chunk)) = chunk else { return };
                        for &byte in &chunk {
                            if byte == b'\n' {
                                if let Ok(frame) = serde_json::from_slice::<TrafficFrame>(&line) {
                                    let now = Instant::now();
                                    deadline = now + TRAFFIC_TIMEOUT;
                                    state.record(now, chrono::Utc::now().timestamp_millis(), frame);
                                }
                                line.clear();
                            } else if line.len() < 4096 {
                                line.push(byte);
                            } else {
                                return;
                            }
                        }
                    }
                };
                tokio::select! {
                    _ = shutdown.changed() => break,
                    _ = watch => {}
                }
                state.buffer.lock().unwrap().latest = None;
                tokio::select! {
                    _ = shutdown.changed() => break,
                    _ = tokio::time::sleep(Duration::from_secs(1)) => {}
                }
            }
            state.buffer.lock().unwrap().latest = None;
        })
    }
}

pub fn encode_group_segment(group_tag: &str) -> String {
    utf8_percent_encode(group_tag, PATH_SEGMENT_ENCODE_SET).to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn delayed_polls_preserve_peaks_without_replaying_or_stealing_samples() {
        let state = LiveTrafficState::default();
        let now = Instant::now();
        for (stamp, down) in [(1000, 5), (2000, 9000), (3000, 0)] {
            state.record(now, stamp, TrafficFrame { down, up: 1 });
        }
        assert_eq!(state.sample(), Some((3000, 0, 1)));
        let (latest, history) = state.report(true);
        assert_eq!(latest.unwrap().download_bps, 0);
        assert_eq!(
            history.iter().map(|p| p.download_bps).collect::<Vec<_>>(),
            [5, 9000]
        );
        assert!(state.report(true).1.is_empty());
        for n in 1..=100 {
            state.record(now, 4000, TrafficFrame { down: n, up: 1 });
        }
        let (latest, history) = state.report(true);
        assert_eq!(history.len(), MAX_TRAFFIC_POINTS - 1);
        assert_eq!(latest.unwrap().download_bps, 100);
        assert!(history
            .windows(2)
            .all(|p| p[0].timestamp_ms < p[1].timestamp_ms));
        state.record(now - TRAFFIC_TIMEOUT, 9000, TrafficFrame { down: 3, up: 2 });
        let (latest, history) = state.report(true);
        assert!(latest.is_none());
        assert_eq!(history[0].download_bps, 3);
    }

    #[tokio::test]
    async fn traffic_needs_complete_fresh_frames_and_recovers_after_stall() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::time::{sleep, timeout};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let api =
            ClashApiClient::new(listener.local_addr().unwrap().port(), "demo".into()).unwrap();
        let state = Arc::new(LiveTrafficState::default());
        let (stop, rx) = tokio::sync::watch::channel(false);
        let task = api.spawn_traffic_watcher(state.clone(), rx);
        let accept = || async {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0; 2048];
            let n = socket.read(&mut buf).await.unwrap();
            assert!(String::from_utf8_lossy(&buf[..n]).starts_with("GET /traffic "));
            socket
                .write_all(b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n")
                .await
                .unwrap();
            socket
        };
        let wait_for = async |expected| {
            while state.sample().map(|(_, d, u)| (d, u)) != expected {
                sleep(Duration::from_millis(10)).await;
            }
        };
        timeout(Duration::from_secs(9), async {
            let mut first = accept().await;
            first.write_all(b"{\"up\":5}\n{\"down\":4").await.unwrap();
            sleep(Duration::from_millis(100)).await;
            assert!(state.sample().is_none());
            first.write_all(b"096,\"up\":2}\n").await.unwrap();
            wait_for(Some((4096, 2))).await;
            sleep(Duration::from_secs(2)).await;
            first.write_all(b"\ninvalid\n{}\n").await.unwrap();
            timeout(Duration::from_millis(1600), wait_for(None))
                .await
                .unwrap();
            let mut second = accept().await;
            sleep(Duration::from_millis(100)).await;
            assert!(state.sample().is_none());
            second.write_all(b"{\"down\":0,\"up\":1}\n").await.unwrap();
            wait_for(Some((0, 1))).await;
            stop.send(true).unwrap();
            task.await.unwrap();
            assert!(state.sample().is_none());
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn startup_probes_return_only_typed_issues() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let api =
            ClashApiClient::new(listener.local_addr().unwrap().port(), "demo".into()).unwrap();
        let task = tokio::spawn(async move {
            for (status, body) in [
                ("403 Forbidden", "private-response"),
                ("200 OK", "invalid-json"),
                ("200 OK", r#"{"proxies":{"private-node":{}}}"#),
            ] {
                let (mut stream, _) = listener.accept().await.unwrap();
                let mut buf = [0; 4096];
                let _ = stream.read(&mut buf).await.unwrap();
                let response = format!(
                    "HTTP/1.1 {status}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{body}",
                    body.len()
                );
                stream.write_all(response.as_bytes()).await.unwrap();
            }
        });
        assert_eq!(api.get_version().await.unwrap_err(), ProbeIssue::Http(403));
        assert_eq!(
            api.get_version().await.unwrap_err(),
            ProbeIssue::InvalidResponse
        );
        assert_eq!(
            api.probe_selector("expected").await.unwrap_err(),
            ProbeIssue::SelectorMissing
        );
        task.await.unwrap();
    }

    #[tokio::test]
    async fn reads_encoded_clash_delay_over_loopback() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let api =
            ClashApiClient::new(listener.local_addr().unwrap().port(), "demo".into()).unwrap();
        let task = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut buf = [0u8; 4096];
            let n = stream.read(&mut buf).await.unwrap();
            let req = String::from_utf8_lossy(&buf[..n]);
            assert!(req.starts_with("GET /proxies/HK%20%2F01/delay?"));
            assert!(req.contains("www.gstatic.com") && req.contains("timeout=3500"));
            let body = br#"{"delay":37}"#;
            stream
                .write_all(
                    format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n", body.len()).as_bytes(),
                )
                .await
                .unwrap();
            stream.write_all(body).await.unwrap();
        });
        assert_eq!(api.probe_delay("..").await, None);
        assert_eq!(api.probe_delay("HK /01").await, Some(37));
        task.await.unwrap();
    }

    #[test]
    fn encodes_chinese_and_space_group_names() {
        let enc = encode_group_segment("香港 节点/01");
        assert!(!enc.contains(' '));
        assert!(!enc.contains('/'));
        assert!(enc.contains("%20"));
        assert!(enc.contains("%2F"));
    }

    #[tokio::test]
    async fn select_member_skips_redundant_get_and_recovers_after_put_timeout() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let api =
            ClashApiClient::new(listener.local_addr().unwrap().port(), "demo".into()).unwrap();
        let members = vec!["香港 01".to_string(), "香港 02".to_string()];

        // Unknown member is rejected locally without touching HTTP.
        let missing = api
            .select_member("节点 选择", "不存在", Some(&members))
            .await
            .unwrap_err();
        assert_eq!(missing.code, ErrorCode::SelectorMemberMissing);

        let task = tokio::spawn(async move {
            let group_path = format!("/proxies/{}", encode_group_segment("节点 选择"));

            // Round 1 (fast path): expects PUT directly (no pre-PUT GET), then single-group GET.
            let (mut s1, _) = listener.accept().await.unwrap();
            let mut buf = [0u8; 4096];
            let n = s1.read(&mut buf).await.unwrap();
            let req = String::from_utf8_lossy(&buf[..n]);
            assert!(
                req.starts_with(&format!("PUT {group_path} ")),
                "expected PUT directly, got: {req}"
            );
            s1.write_all(b"HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
                .await
                .unwrap();
            drop(s1);

            let (mut s2, _) = listener.accept().await.unwrap();
            let n = s2.read(&mut buf).await.unwrap();
            let req = String::from_utf8_lossy(&buf[..n]);
            assert!(
                req.starts_with(&format!("GET {group_path} ")),
                "expected single-group GET, got: {req}"
            );
            let body = serde_json::json!({
                "now": "香港 02",
                "all": ["香港 01", "香港 02"]
            })
            .to_string();
            s2.write_all(
                format!(
                    "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{body}",
                    body.len()
                )
                .as_bytes(),
            )
            .await
            .unwrap();
            drop(s2);

            // Round 2 (PUT stalls past timeout after switching): read-back recovers success.
            let (mut s3, _) = listener.accept().await.unwrap();
            let n = s3.read(&mut buf).await.unwrap();
            let req = String::from_utf8_lossy(&buf[..n]);
            assert!(req.starts_with(&format!("PUT {group_path} ")));
            // Keep socket open longer than test PUT timeout to simulate slow interruptGroup.
            let hold = tokio::spawn(async move {
                tokio::time::sleep(Duration::from_millis(400)).await;
                drop(s3);
            });

            let (mut s4, _) = listener.accept().await.unwrap();
            let n = s4.read(&mut buf).await.unwrap();
            let req = String::from_utf8_lossy(&buf[..n]);
            assert!(req.starts_with(&format!("GET {group_path} ")));
            let body = serde_json::json!({
                "now": "香港 01",
                "all": ["香港 01", "香港 02"]
            })
            .to_string();
            s4.write_all(
                format!(
                    "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{body}",
                    body.len()
                )
                .as_bytes(),
            )
            .await
            .unwrap();
            drop(s4);
            hold.await.unwrap();

            // Round 3: HTTP 400 on PUT maps to SelectorMemberMissing.
            let (mut s5, _) = listener.accept().await.unwrap();
            let _ = s5.read(&mut buf).await.unwrap();
            let body = br#"{"message":"not found"}"#;
            s5.write_all(
                format!(
                    "HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: {}\r\n\r\n",
                    body.len()
                )
                .as_bytes(),
            )
            .await
            .unwrap();
            s5.write_all(body).await.unwrap();
        });

        let fast = api
            .select_member("节点 选择", "香港 02", Some(&members))
            .await
            .unwrap();
        assert_eq!(fast.active_node, "香港 02");

        let recovered = api
            .select_member_with_timeout(
                "节点 选择",
                "香港 01",
                Some(&members),
                Duration::from_millis(120),
            )
            .await
            .unwrap();
        assert_eq!(recovered.active_node, "香港 01");

        let bad = api
            .select_member("节点 选择", "香港 02", Some(&members))
            .await
            .unwrap_err();
        assert_eq!(bad.code, ErrorCode::SelectorMemberMissing);

        task.await.unwrap();
    }
}
