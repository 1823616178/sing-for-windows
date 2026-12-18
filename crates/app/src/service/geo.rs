use chengliu_domain::{is_forbidden_ip, parse_strict_json_object};
use std::{collections::HashMap, net::IpAddr, time::Duration};
use tokio::{net::lookup_host, time::timeout};

pub(super) fn servers(raw: &[u8]) -> HashMap<String, String> {
    let Ok(root) = parse_strict_json_object(raw) else {
        return HashMap::new();
    };
    root.get("outbounds")
        .and_then(|v| v.as_array())
        .into_iter()
        .flatten()
        .filter_map(|outbound| {
            let tag = outbound.get("tag")?.as_str()?;
            let host = outbound.get("server")?.as_str()?.trim();
            Some((tag.to_owned(), host.to_owned()))
        })
        .collect()
}

fn country(ip: IpAddr) -> Option<&'static str> {
    if is_forbidden_ip(ip) {
        return None;
    }
    utopia_geo::lookup(ip).map(|entry| entry.code)
}

pub(super) async fn lookup(server: Option<String>) -> Option<&'static str> {
    let server = server?;
    let host = server
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(&server);
    if let Ok(ip) = host.parse() {
        return country(ip);
    }
    // Only a hostname goes to the system resolver. Geolocation is always local.
    let url::Host::Domain(domain) = url::Host::parse(host).ok()? else {
        return None;
    };
    if !domain.contains('.') || domain.ends_with(".invalid") {
        return None;
    }
    let mut addresses = timeout(
        Duration::from_millis(800),
        lookup_host((domain.as_str(), 0)),
    )
    .await
    .ok()?
    .ok()?;
    addresses.find_map(|addr| country(addr.ip()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn geolocates_literals_without_sending_them_to_dns() {
        for ip in ["8.8.8.8", "[::ffff:8.8.8.8]"] {
            assert_eq!(lookup(Some(ip.into())).await, Some("US"));
        }
        assert!(lookup(Some("2001:4860:4860::8888".into())).await.is_some());
        for host in [
            "127.0.0.1",
            "10.0.0.1",
            "fc00::1",
            "198.18.0.5",
            "node.invalid",
            "",
        ] {
            assert_eq!(lookup(Some(host.into())).await, None);
        }
        assert_eq!(lookup(None).await, None);
    }
}
