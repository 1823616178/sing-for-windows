use chengliu_contract::{AppError, ErrorCode, ErrorStage};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use url::{Host, Url};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ValidatedUrl {
    pub normalized: String,
    pub origin: String,
    pub scheme: String,
    pub is_http: bool,
    pub host: String,
    pub port: u16,
}

/// Validate URL syntax and enforce scheme / userinfo / literal-IP SSRF rules.
pub fn validate_url_syntax(
    raw: &str,
    stage: ErrorStage,
    field_path: Option<&str>,
    allow_loopback_for_tests: bool,
) -> Result<ValidatedUrl, AppError> {
    validate_url_syntax_with_trusted_origin(raw, stage, field_path, allow_loopback_for_tests, None)
}

/// Validate URL syntax while allowing an explicitly authenticated same-origin host
/// (e.g. a LAN/self-hosted SBM center serving `/api/v1/rules/*.srs`) to bypass
/// private-IP SSRF blocks without relaxing checks for any other destination.
pub fn validate_url_syntax_with_trusted_origin(
    raw: &str,
    stage: ErrorStage,
    field_path: Option<&str>,
    allow_loopback_for_tests: bool,
    trusted_origin: Option<&str>,
) -> Result<ValidatedUrl, AppError> {
    let trimmed = raw.trim();
    let parsed = Url::parse(trimmed).map_err(|_| {
        let mut e = AppError::new(ErrorCode::UrlInvalid, stage, "地址格式无效，仅支持 HTTP 或 HTTPS 链接");
        if let Some(fp) = field_path {
            e = e.with_field(fp);
        }
        e
    })?;

    let scheme = parsed.scheme().to_ascii_lowercase();
    if scheme != "http" && scheme != "https" {
        let mut e = AppError::new(
            ErrorCode::UrlInvalid,
            stage,
            "仅支持 http:// 或 https:// 协议地址",
        );
        if let Some(fp) = field_path {
            e = e.with_field(fp);
        }
        return Err(e);
    }

    if !parsed.username().is_empty() || parsed.password().is_some() {
        let mut e = AppError::new(
            ErrorCode::UrlUserinfoForbidden,
            stage,
            "禁止在地址中包含用户名或密码",
        );
        if let Some(fp) = field_path {
            e = e.with_field(fp);
        }
        return Err(e);
    }

    let Some(host_parsed) = parsed.host() else {
        let mut e = AppError::new(ErrorCode::UrlInvalid, stage, "地址缺少有效主机名");
        if let Some(fp) = field_path {
            e = e.with_field(fp);
        }
        return Err(e);
    };

    let origin = parsed.origin().ascii_serialization();
    let is_trusted_origin = trusted_origin.is_some_and(|trusted| trusted == origin);

    let host_str = match &host_parsed {
        Host::Domain(d) => {
            let lower = d.to_ascii_lowercase();
            if !allow_loopback_for_tests
                && !is_trusted_origin
                && (lower == "localhost"
                    || lower.ends_with(".localhost")
                    || lower.ends_with(".local")
                    || lower.ends_with(".internal"))
            {
                let mut e = AppError::new(
                    ErrorCode::UrlSsrfBlocked,
                    stage,
                    "拒绝访问本机或内网域名",
                );
                if let Some(fp) = field_path {
                    e = e.with_field(fp);
                }
                return Err(e);
            }
            d.to_string()
        }
        Host::Ipv4(v4) => {
            if is_forbidden_ip(IpAddr::V4(*v4))
                && !is_trusted_origin
                && !(allow_loopback_for_tests && v4.is_loopback())
            {
                let mut e = AppError::new(
                    ErrorCode::UrlSsrfBlocked,
                    stage,
                    "拒绝访问本机、内网、链路本地或保留地址",
                );
                if let Some(fp) = field_path {
                    e = e.with_field(fp);
                }
                return Err(e);
            }
            v4.to_string()
        }
        Host::Ipv6(v6) => {
            if is_forbidden_ip(IpAddr::V6(*v6))
                && !is_trusted_origin
                && !(allow_loopback_for_tests && v6.is_loopback())
            {
                let mut e = AppError::new(
                    ErrorCode::UrlSsrfBlocked,
                    stage,
                    "拒绝访问本机、内网、链路本地或保留地址",
                );
                if let Some(fp) = field_path {
                    e = e.with_field(fp);
                }
                return Err(e);
            }
            v6.to_string()
        }
    };

    let port = parsed.port_or_known_default().unwrap_or(80);

    Ok(ValidatedUrl {
        normalized: parsed.to_string(),
        origin,
        is_http: scheme == "http",
        scheme,
        host: host_str,
        port,
    })
}

/// Validate a redirect transition, forbidding HTTPS -> HTTP downgrade and SSRF targets.
pub fn validate_redirect(
    previous: &ValidatedUrl,
    next_raw: &str,
    stage: ErrorStage,
    allow_loopback_for_tests: bool,
) -> Result<ValidatedUrl, AppError> {
    validate_redirect_with_trusted_origin(previous, next_raw, stage, allow_loopback_for_tests, None)
}

pub fn validate_redirect_with_trusted_origin(
    previous: &ValidatedUrl,
    next_raw: &str,
    stage: ErrorStage,
    allow_loopback_for_tests: bool,
    trusted_origin: Option<&str>,
) -> Result<ValidatedUrl, AppError> {
    let next = validate_url_syntax_with_trusted_origin(
        next_raw,
        stage,
        None,
        allow_loopback_for_tests,
        trusted_origin,
    )?;
    if !previous.is_http && next.is_http {
        return Err(AppError::new(
            ErrorCode::UrlHttpsDowngrade,
            stage,
            "已阻止从 HTTPS 降级跳转到明文 HTTP",
        ));
    }
    Ok(next)
}

/// Returns true if an IP address is loopback, private, CGNAT, link-local, metadata,
/// unspecified, multicast, broadcast, or reserved.
pub fn is_forbidden_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_forbidden_v4(v4),
        IpAddr::V6(v6) => is_forbidden_v6(v6),
    }
}

fn is_forbidden_v4(v4: Ipv4Addr) -> bool {
    let o = v4.octets();
    v4.is_loopback()
        || v4.is_private()
        || v4.is_link_local()
        || v4.is_broadcast()
        || v4.is_multicast()
        || v4.is_unspecified()
        // 0.0.0.0/8 ("this network")
        || o[0] == 0
        // 100.64.0.0/10 (CGNAT / shared address space)
        || (o[0] == 100 && (o[1] & 0b1100_0000) == 64)
        // 192.0.0.0/24 (IETF protocol assignments)
        || (o[0] == 192 && o[1] == 0 && o[2] == 0)
        // 198.18.0.0/15 (benchmarking)
        || (o[0] == 198 && (o[1] == 18 || o[1] == 19))
        // 240.0.0.0/4 (reserved)
        || o[0] >= 240
}

fn is_forbidden_v6(v6: Ipv6Addr) -> bool {
    if let Some(mapped) = v6.to_ipv4_mapped() {
        return is_forbidden_v4(mapped);
    }
    let segs = v6.segments();
    v6.is_loopback()
        || v6.is_unspecified()
        || v6.is_multicast()
        // Unique Local Addresses fc00::/7
        || (segs[0] & 0xfe00) == 0xfc00
        // Link-local fe80::/10
        || (segs[0] & 0xffc0) == 0xfe80
        // Site-local deprecated fec0::/10
        || (segs[0] & 0xffc0) == 0xfec0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn blocks_ssrf_ips_and_metadata() {
        assert!(is_forbidden_ip("127.0.0.1".parse().unwrap()));
        assert!(is_forbidden_ip("10.0.0.5".parse().unwrap()));
        assert!(is_forbidden_ip("172.16.1.1".parse().unwrap()));
        assert!(is_forbidden_ip("192.168.1.1".parse().unwrap()));
        assert!(is_forbidden_ip("169.254.169.254".parse().unwrap()));
        assert!(is_forbidden_ip("100.64.0.1".parse().unwrap()));
        assert!(is_forbidden_ip("::1".parse().unwrap()));
        assert!(is_forbidden_ip("fe80::1".parse().unwrap()));
        assert!(is_forbidden_ip("fc00::1".parse().unwrap()));
        assert!(is_forbidden_ip("::ffff:127.0.0.1".parse().unwrap()));
        assert!(!is_forbidden_ip("1.1.1.1".parse().unwrap()));
        assert!(!is_forbidden_ip("2606:4700:4700::1111".parse().unwrap()));
    }

    #[test]
    fn blocks_userinfo_and_https_downgrade() {
        let err = validate_url_syntax(
            "https://alice:secret@example.com/a.json",
            ErrorStage::Import,
            None,
            false,
        )
        .unwrap_err();
        assert_eq!(err.code, ErrorCode::UrlUserinfoForbidden);

        let prev = validate_url_syntax("https://example.com/a.json", ErrorStage::Import, None, false)
            .unwrap();
        let downgrade = validate_redirect(
            &prev,
            "http://example.com/b.json",
            ErrorStage::Import,
            false,
        )
        .unwrap_err();
        assert_eq!(downgrade.code, ErrorCode::UrlHttpsDowngrade);
    }
}
