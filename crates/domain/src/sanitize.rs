use regex::Regex;
use std::sync::OnceLock;
use url::Url;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RedactedUrl {
    pub is_http: bool,
    pub host: String,
    pub redacted: String,
}

fn url_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r#"(?i)\b(?:https?|socks5?|ws|wss)://[^\s"'<>]+"#).unwrap())
}

fn uuid_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"(?i)\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b").unwrap()
    })
}

fn secret_kv_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(
            r#"(?i)("?(?:password|passwd|secret|token|uuid|private_key|authorization|bearer)"?\s*[:=]\s*)(?:"[^"]*"|'[^']*'|[^\s,;}\]]+)"#,
        )
        .unwrap()
    })
}

fn ipv4_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\b(?:\d{1,3}\.){3}\d{1,3}(?::\d{1,5})?\b").unwrap())
}

fn long_hex_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?i)\b[0-9a-f]{32,}\b").unwrap())
}

/// Scrub URLs, UUIDs, secrets, IPs, and long hex tokens from logs, errors, and diagnostic strings.
pub fn redact_text(input: &str) -> String {
    let s = url_regex().replace_all(input, "<redacted-url>");
    let s = secret_kv_regex().replace_all(&s, "$1<redacted-secret>");
    let s = uuid_regex().replace_all(&s, "<redacted-uuid>");
    let s = ipv4_regex().replace_all(&s, "<redacted-ip>");
    let s = long_hex_regex().replace_all(&s, "<redacted-token>");
    s.into_owned()
}

/// Produce a display-safe summary of a URL (scheme + host only, stripping path/query/credentials).
pub fn redact_url_for_display(raw: &str) -> Option<RedactedUrl> {
    let parsed = Url::parse(raw).ok()?;
    let scheme = parsed.scheme().to_ascii_lowercase();
    if scheme != "http" && scheme != "https" {
        return None;
    }
    let host = parsed.host_str()?.to_string();
    let port_part = parsed
        .port()
        .map(|p| format!(":{p}"))
        .unwrap_or_default();
    Some(RedactedUrl {
        is_http: scheme == "http",
        host: host.clone(),
        redacted: format!("{scheme}://{host}{port_part}/..."),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn redacts_sensitive_markers() {
        let raw = r#"fetch failed http://user:pass@example.com/secret?token=abc uuid=550e8400-e29b-41d4-a716-446655440000 "password": "my-secret-pw" 203.0.113.5:443"#;
        let clean = redact_text(raw);
        assert!(!clean.contains("user:pass"));
        assert!(!clean.contains("example.com/secret"));
        assert!(!clean.contains("550e8400"));
        assert!(!clean.contains("my-secret-pw"));
        assert!(!clean.contains("203.0.113.5"));
    }

    #[test]
    fn redacts_url_keeping_only_scheme_and_host() {
        let r = redact_url_for_display("http://rules.example.invalid:8080/path/r01.srs?k=secret")
            .unwrap();
        assert!(r.is_http);
        assert_eq!(r.host, "rules.example.invalid");
        assert_eq!(r.redacted, "http://rules.example.invalid:8080/...");
    }
}
