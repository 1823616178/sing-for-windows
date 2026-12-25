use ipnet::IpNet;
use serde::Deserialize;
use std::collections::BTreeSet;
use std::net::{IpAddr, TcpListener};
#[cfg(target_os = "linux")]
use std::path::Path;
#[cfg(target_os = "linux")]
use std::process::Command;

pub const DEFAULT_LINUX_TUN_INTERFACE: &str = "chengliu-tun";
const CAP_NET_ADMIN_BIT: u64 = 12;

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct LinuxEnvironmentReport {
    pub os_pretty_name: String,
    pub kernel_release: String,
    pub is_wsl: bool,
    pub wsl_distro: Option<String>,
    pub is_root: bool,
    pub has_cap_net_admin: bool,
    pub tun_device_exists: bool,
    pub tun_device_accessible: bool,
    pub has_ipv6_default_route: bool,
    pub host_route_excludes: Vec<String>,
    pub existing_interfaces: Vec<String>,
    pub dns_summary: String,
    pub has_nft: bool,
    pub has_iptables: bool,
}

impl LinuxEnvironmentReport {
    pub fn can_start_tun(&self) -> bool {
        self.tun_device_exists && self.tun_device_accessible && self.is_root
    }

    pub fn probe() -> Self {
        #[cfg(target_os = "linux")]
        {
            probe_linux_impl()
        }
        #[cfg(not(target_os = "linux"))]
        {
            Self {
                os_pretty_name: std::env::consts::OS.to_string(),
                kernel_release: String::new(),
                is_wsl: false,
                wsl_distro: None,
                is_root: false,
                has_cap_net_admin: false,
                tun_device_exists: false,
                tun_device_accessible: false,
                has_ipv6_default_route: false,
                host_route_excludes: Vec::new(),
                existing_interfaces: Vec::new(),
                dns_summary: "unsupported".to_string(),
                has_nft: false,
                has_iptables: false,
            }
        }
    }
}

/// Parse `CapEff:` from `/proc/self/status` and check whether `CAP_NET_ADMIN` (bit 12) is set.
pub fn parse_cap_eff_has_net_admin(proc_status: &str) -> bool {
    for line in proc_status.lines() {
        if let Some(rest) = line.strip_prefix("CapEff:") {
            if let Ok(mask) = u64::from_str_radix(rest.trim(), 16) {
                return (mask & (1u64 << CAP_NET_ADMIN_BIT)) != 0;
            }
        }
    }
    false
}

/// Extract host on-link / private / Docker / WSL2 subnets from `ip -4 -j route show` JSON
/// so Linux TUN `route_exclude_address` never locks out SSH or breaks container bridges.
pub fn parse_ip_json_route_excludes(ip_route_json: &str, ignore_iface: Option<&str>) -> Vec<String> {
    #[derive(Deserialize)]
    struct RouteEntry {
        #[serde(default)]
        dst: String,
        #[serde(default)]
        dev: Option<String>,
        #[serde(default)]
        scope: Option<String>,
        #[serde(default)]
        gateway: Option<String>,
    }

    let Ok(entries) = serde_json::from_str::<Vec<RouteEntry>>(ip_route_json) else {
        return Vec::new();
    };
    let mut out = BTreeSet::new();
    for entry in entries {
        if entry.dst == "default" || entry.dst.is_empty() {
            continue;
        }
        if let Some(ignore) = ignore_iface {
            if entry.dev.as_deref() == Some(ignore) {
                continue;
            }
        }
        if entry.dev.as_deref() == Some("lo") {
            continue;
        }
        // Only preserve on-link / directly attached subnets (scope link or no gateway).
        let is_on_link = entry.scope.as_deref() == Some("link") || entry.gateway.is_none();
        if !is_on_link {
            continue;
        }
        let parsed = entry
            .dst
            .parse::<IpNet>()
            .ok()
            .or_else(|| entry.dst.parse::<IpAddr>().ok().map(IpNet::from));
        let Some(net) = parsed.map(|n| n.trunc()) else {
            continue;
        };
        if net.prefix_len() == 0 {
            continue;
        }
        if let IpNet::V4(v4) = net {
            if v4.addr().is_loopback() || v4.addr().is_multicast() || v4.addr().is_unspecified() {
                continue;
            }
            out.insert(net.to_string());
        }
    }
    out.into_iter().collect()
}

/// Extract non-loopback `lo` host addresses such as WSL2 DNS tunnel `10.255.255.254/32`
/// from `ip -4 -j addr show dev lo`.
pub fn parse_lo_extra_ipv4_excludes(ip_addr_json: &str) -> Vec<String> {
    #[derive(Deserialize)]
    struct AddrInfo {
        local: String,
        #[serde(default)]
        prefixlen: u8,
    }
    #[derive(Deserialize)]
    struct IfaceEntry {
        #[serde(default)]
        addr_info: Vec<AddrInfo>,
    }
    let Ok(entries) = serde_json::from_str::<Vec<IfaceEntry>>(ip_addr_json) else {
        return Vec::new();
    };
    let mut out = BTreeSet::new();
    for entry in entries {
        for addr in entry.addr_info {
            if let Ok(IpAddr::V4(v4)) = addr.local.parse::<IpAddr>() {
                if !v4.is_loopback() && !v4.is_unspecified() && !v4.is_multicast() {
                    let plen = if addr.prefixlen == 0 || addr.prefixlen > 32 {
                        32
                    } else {
                        addr.prefixlen
                    };
                    if let Ok(net) = ipnet::Ipv4Net::new(v4, plen) {
                        out.insert(net.trunc().to_string());
                    }
                }
            }
        }
    }
    out.into_iter().collect()
}

/// Determine whether the host has a physical/upstream IPv6 default route.
pub fn parse_ip6_json_has_default_route(ip6_route_json: &str, ignore_iface: Option<&str>) -> bool {
    #[derive(Deserialize)]
    struct RouteEntry {
        #[serde(default)]
        dst: String,
        #[serde(default)]
        dev: Option<String>,
    }
    let Ok(entries) = serde_json::from_str::<Vec<RouteEntry>>(ip6_route_json) else {
        return false;
    };
    entries.into_iter().any(|entry| {
        (entry.dst == "default" || entry.dst == "::/0")
            && entry.dev.as_deref() != Some("lo")
            && ignore_iface.is_none_or(|ig| entry.dev.as_deref() != Some(ig))
    })
}

/// Choose a valid Linux TUN interface name (<= 15 ASCII bytes) that does not collide with
/// any currently existing network interface on the host (e.g., an existing `sing-tun`).
pub fn pick_non_conflicting_tun_name(preferred: Option<&str>, existing: &[String]) -> String {
    let valid_linux_iface = |name: &str| {
        !name.is_empty()
            && name.len() <= 15
            && name
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
    };
    let taken = |name: &str| existing.iter().any(|e| e.eq_ignore_ascii_case(name));

    if let Some(pref) = preferred.map(str::trim) {
        if valid_linux_iface(pref) && !taken(pref) {
            return pref.to_string();
        }
    }
    if !taken(DEFAULT_LINUX_TUN_INTERFACE) {
        return DEFAULT_LINUX_TUN_INTERFACE.to_string();
    }
    for n in 1..=99 {
        let candidate = format!("cl-tun-{n}");
        if !taken(&candidate) {
            return candidate;
        }
    }
    DEFAULT_LINUX_TUN_INTERFACE.to_string()
}

pub fn check_tcp_loopback_port_available(port: u16) -> bool {
    TcpListener::bind(("127.0.0.1", port)).is_ok()
}

pub fn parse_linux_iface_flags_is_up(flags_text: &str) -> bool {
    let trimmed = flags_text.trim();
    let hex_str = trimmed
        .strip_prefix("0x")
        .or_else(|| trimmed.strip_prefix("0X"))
        .unwrap_or(trimmed);
    u32::from_str_radix(hex_str, 16)
        .map(|flags| (flags & 0x1) != 0) // IFF_UP = 0x1
        .unwrap_or(false)
}

#[cfg(target_os = "linux")]
pub fn is_tun_interface_up(iface: &str) -> bool {
    let path = format!("/sys/class/net/{iface}/flags");
    std::fs::read_to_string(path)
        .map(|text| parse_linux_iface_flags_is_up(&text))
        .unwrap_or(false)
}

#[cfg(not(target_os = "linux"))]
pub fn is_tun_interface_up(_iface: &str) -> bool {
    false
}

#[cfg(target_os = "linux")]
pub fn tun_interface_exists(iface: &str) -> bool {
    Path::new(&format!("/sys/class/net/{iface}")).exists()
}

#[cfg(not(target_os = "linux"))]
pub fn tun_interface_exists(_iface: &str) -> bool {
    false
}

#[cfg(target_os = "linux")]
pub fn tun_interface_has_ip(iface: &str) -> bool {
    #[derive(Deserialize)]
    struct AddrInfo {
        #[serde(default)]
        family: String,
        #[serde(default)]
        scope: String,
    }
    #[derive(Deserialize)]
    struct Iface {
        #[serde(default)]
        addr_info: Vec<AddrInfo>,
    }
    let Ok(out) = Command::new("ip")
        .args(["-j", "addr", "show", "dev", iface])
        .output()
    else {
        return false;
    };
    if !out.status.success() {
        return false;
    }
    let Ok(ifaces) = serde_json::from_slice::<Vec<Iface>>(&out.stdout) else {
        return false;
    };
    ifaces.into_iter().any(|i| {
        i.addr_info.into_iter().any(|a| {
            (a.family == "inet" || a.family == "inet6") && a.scope != "link"
        })
    })
}

#[cfg(not(target_os = "linux"))]
pub fn tun_interface_has_ip(_iface: &str) -> bool {
    false
}

pub fn parse_tun_route_is_active(ip_route_all_json: &str, iface: &str) -> bool {
    #[derive(Deserialize)]
    struct RouteEntry {
        #[serde(default)]
        dst: String,
        #[serde(default)]
        dev: Option<String>,
        #[serde(default)]
        scope: Option<String>,
        #[serde(default)]
        table: Option<String>,
        #[serde(rename = "type", default)]
        route_type: Option<String>,
        #[serde(default)]
        protocol: Option<String>,
    }
    let Ok(entries) = serde_json::from_str::<Vec<RouteEntry>>(ip_route_all_json) else {
        return false;
    };
    entries.into_iter().any(|e| {
        if e.dev.as_deref() != Some(iface) {
            return false;
        }
        if matches!(e.table.as_deref(), Some("local"))
            || matches!(e.route_type.as_deref(), Some("local" | "broadcast" | "anycast" | "multicast"))
            || matches!(e.scope.as_deref(), Some("link" | "host"))
        {
            return false;
        }
        e.dst == "default"
            || e.dst == "0.0.0.0/1"
            || e.dst == "128.0.0.0/1"
            || e.protocol.as_deref() != Some("kernel")
    })
}

#[cfg(target_os = "linux")]
pub fn tun_route_is_active(iface: &str) -> bool {
    let Ok(out) = Command::new("ip")
        .args(["-4", "-j", "route", "show", "table", "all"])
        .output()
    else {
        return false;
    };
    if !out.status.success() {
        return false;
    }
    parse_tun_route_is_active(&String::from_utf8_lossy(&out.stdout), iface)
}

#[cfg(not(target_os = "linux"))]
pub fn tun_route_is_active(_iface: &str) -> bool {
    false
}

pub fn parse_ip_route_get_uses_iface(ip_route_get_json: &str, iface: &str) -> bool {
    #[derive(Deserialize)]
    struct RouteGetEntry {
        #[serde(default)]
        dev: Option<String>,
    }
    let Ok(entries) = serde_json::from_str::<Vec<RouteGetEntry>>(ip_route_get_json) else {
        return false;
    };
    entries
        .into_iter()
        .any(|e| e.dev.as_deref() == Some(iface))
}

/// Verify via kernel FIB + policy-rule lookup (`ip -4 -j route get`) that public IPv4 traffic
/// is still routed through `iface`. Probing multiple well-known public IPs avoids false negatives
/// if a user explicitly excluded one of them in `route_exclude_address`.
#[cfg(target_os = "linux")]
pub fn tun_policy_route_is_effective(iface: &str) -> bool {
    const PROBE_IPS: &[&str] = &["1.1.1.1", "8.8.8.8", "9.9.9.9"];
    for ip in PROBE_IPS {
        let Ok(out) = Command::new("ip")
            .args(["-4", "-j", "route", "get", ip])
            .output()
        else {
            continue;
        };
        if out.status.success()
            && parse_ip_route_get_uses_iface(&String::from_utf8_lossy(&out.stdout), iface)
        {
            return true;
        }
    }
    false
}

#[cfg(not(target_os = "linux"))]
pub fn tun_policy_route_is_effective(_iface: &str) -> bool {
    false
}

/// Full Linux TUN data-plane health check: interface exists, is `IFF_UP`, has an active non-kernel
/// route in the routing tables, and kernel policy-rule lookup (`ip route get`) routes public
/// traffic into the TUN interface (catching `systemd-networkd` wiping `ip rule` / `table 2022`).
#[cfg(target_os = "linux")]
pub fn tun_network_is_healthy(iface: &str) -> bool {
    tun_interface_exists(iface)
        && is_tun_interface_up(iface)
        && tun_route_is_active(iface)
        && tun_policy_route_is_effective(iface)
}

#[cfg(not(target_os = "linux"))]
pub fn tun_network_is_healthy(_iface: &str) -> bool {
    false
}

/// Capture a bounded pre-recovery diagnostic snapshot of Linux policy rules and routes so
/// evidence is preserved in logs before reconnect rebuilds the TUN interface.
#[cfg(target_os = "linux")]
pub fn capture_linux_route_diagnostics(iface: &str) -> Vec<String> {
    let mut lines = Vec::new();
    lines.push(format!(
        "[tun-diag] iface={iface} exists={} up={} route_active={} policy_effective={}",
        tun_interface_exists(iface),
        is_tun_interface_up(iface),
        tun_route_is_active(iface),
        tun_policy_route_is_effective(iface),
    ));

    if let Ok(out) = Command::new("ip")
        .args(["-4", "route", "get", "1.1.1.1"])
        .output()
    {
        let summary = String::from_utf8_lossy(&out.stdout)
            .lines()
            .next()
            .unwrap_or("<empty>")
            .trim()
            .to_string();
        lines.push(format!("[tun-diag] ip -4 route get 1.1.1.1 => {summary}"));
    }

    if let Ok(out) = Command::new("ip").args(["-4", "rule", "show"]).output() {
        if out.status.success() {
            let rules: Vec<String> = String::from_utf8_lossy(&out.stdout)
                .lines()
                .map(str::trim)
                .filter(|l| !l.is_empty())
                .take(12)
                .map(|l| format!("[tun-diag] rule: {l}"))
                .collect();
            lines.extend(rules);
        }
    }

    if let Ok(out) = Command::new("ip")
        .args(["-4", "route", "show", "table", "all"])
        .output()
    {
        if out.status.success() {
            let routes: Vec<String> = String::from_utf8_lossy(&out.stdout)
                .lines()
                .map(str::trim)
                .filter(|l| l.contains(iface) || l.starts_with("default"))
                .take(10)
                .map(|l| format!("[tun-diag] route: {l}"))
                .collect();
            lines.extend(routes);
        }
    }

    lines
}

#[cfg(not(target_os = "linux"))]
pub fn capture_linux_route_diagnostics(_iface: &str) -> Vec<String> {
    Vec::new()
}

#[cfg(target_os = "linux")]
fn command_exists(candidates: &[&str]) -> bool {
    for c in candidates {
        if Path::new(c).is_file() {
            return true;
        }
    }
    if let Ok(path_var) = std::env::var("PATH") {
        for dir in path_var.split(':') {
            for c in candidates {
                if !c.contains('/') && Path::new(dir).join(c).is_file() {
                    return true;
                }
            }
        }
    }
    false
}

#[cfg(target_os = "linux")]
fn probe_linux_impl() -> LinuxEnvironmentReport {
    let os_pretty_name = std::fs::read_to_string("/etc/os-release")
        .ok()
        .and_then(|s| {
            s.lines()
                .find_map(|line| line.strip_prefix("PRETTY_NAME="))
                .map(|v| v.trim().trim_matches('"').to_string())
        })
        .unwrap_or_else(|| "Linux".to_string());

    let kernel_release = std::fs::read_to_string("/proc/sys/kernel/osrelease")
        .unwrap_or_default()
        .trim()
        .to_string();

    let wsl_distro = std::env::var("WSL_DISTRO_NAME")
        .ok()
        .filter(|s| !s.trim().is_empty());
    let is_wsl = wsl_distro.is_some()
        || kernel_release.to_ascii_lowercase().contains("microsoft")
        || kernel_release.to_ascii_lowercase().contains("wsl");

    let is_root = unsafe { libc::geteuid() == 0 };
    let has_cap_net_admin = std::fs::read_to_string("/proc/self/status")
        .map(|s| parse_cap_eff_has_net_admin(&s))
        .unwrap_or(false);

    let tun_path = Path::new("/dev/net/tun");
    let tun_device_exists = tun_path.exists();
    let tun_device_accessible = tun_device_exists
        && std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(tun_path)
            .is_ok();

    let mut existing_interfaces: Vec<String> = std::fs::read_dir("/sys/class/net")
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| e.file_name().into_string().ok())
        .collect();
    existing_interfaces.sort();

    let mut excludes_set = BTreeSet::new();
    if let Ok(out) = Command::new("ip").args(["-4", "-j", "route", "show"]).output() {
        if out.status.success() {
            let text = String::from_utf8_lossy(&out.stdout);
            for cidr in parse_ip_json_route_excludes(&text, None) {
                excludes_set.insert(cidr);
            }
        }
    }
    if let Ok(out) = Command::new("ip")
        .args(["-4", "-j", "addr", "show", "dev", "lo"])
        .output()
    {
        if out.status.success() {
            let text = String::from_utf8_lossy(&out.stdout);
            for cidr in parse_lo_extra_ipv4_excludes(&text) {
                excludes_set.insert(cidr);
            }
        }
    }
    let host_route_excludes: Vec<String> = excludes_set.into_iter().collect();

    let has_ipv6_default_route = Command::new("ip")
        .args(["-6", "-j", "route", "show", "default"])
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| parse_ip6_json_has_default_route(&String::from_utf8_lossy(&o.stdout), None))
        .unwrap_or(false);

    let resolv_target = std::fs::read_link("/etc/resolv.conf")
        .ok()
        .map(|p| p.to_string_lossy().into_owned());
    let nameservers: Vec<String> = std::fs::read_to_string("/etc/resolv.conf")
        .unwrap_or_default()
        .lines()
        .filter_map(|line| {
            let trimmed = line.trim();
            trimmed
                .strip_prefix("nameserver")
                .map(|rest| rest.trim().to_string())
                .filter(|s| !s.is_empty())
        })
        .take(3)
        .collect();
    let dns_mode = match resolv_target.as_deref() {
        Some(t) if t.contains("systemd/resolve") => "systemd-resolved",
        Some(t) if t.contains("/mnt/wsl/") => "WSL DNS Tunnel",
        Some(_) => "symlink",
        None => "static",
    };
    let dns_summary = if nameservers.is_empty() {
        dns_mode.to_string()
    } else {
        format!("{dns_mode} ({})", nameservers.join(", "))
    };

    let has_nft = command_exists(&["nft", "/usr/sbin/nft", "/sbin/nft"]);
    let has_iptables = command_exists(&["iptables", "/usr/sbin/iptables", "/sbin/iptables"]);

    LinuxEnvironmentReport {
        os_pretty_name,
        kernel_release,
        is_wsl,
        wsl_distro,
        is_root,
        has_cap_net_admin,
        tun_device_exists,
        tun_device_accessible,
        has_ipv6_default_route,
        host_route_excludes,
        existing_interfaces,
        dns_summary,
        has_nft,
        has_iptables,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_cap_net_admin_from_proc_status() {
        assert!(!parse_cap_eff_has_net_admin("CapEff:\t0000000000000000\n"));
        assert!(parse_cap_eff_has_net_admin("CapEff:\t0000000000001000\n"));
        assert!(parse_cap_eff_has_net_admin("CapEff:\t000001ffffffffff\n"));
    }

    #[test]
    fn extracts_ssh_lan_docker_and_wsl_route_excludes() {
        let route_json = r#"[
          {"dst":"default","gateway":"192.168.1.1","dev":"enp8s0"},
          {"dst":"192.168.1.0/24","dev":"enp8s0","scope":"link"},
          {"dst":"172.18.0.0/16","dev":"br-b2579274708a","scope":"link"},
          {"dst":"172.19.0.0/30","dev":"sing-tun","scope":"link"},
          {"dst":"172.28.32.0/20","dev":"eth0","scope":"link"}
        ]"#;
        let excludes = parse_ip_json_route_excludes(route_json, None);
        assert!(excludes.contains(&"192.168.1.0/24".to_string()));
        assert!(excludes.contains(&"172.18.0.0/16".to_string()));
        assert!(excludes.contains(&"172.19.0.0/30".to_string()));
        assert!(excludes.contains(&"172.28.32.0/20".to_string()));
    }

    #[test]
    fn extracts_wsl_dns_tunnel_from_lo() {
        let lo_json = r#"[{"ifname":"lo","addr_info":[
          {"local":"127.0.0.1","prefixlen":8},
          {"local":"10.255.255.254","prefixlen":32}
        ]}]"#;
        assert_eq!(
            parse_lo_extra_ipv4_excludes(lo_json),
            vec!["10.255.255.254/32".to_string()]
        );
    }

    #[test]
    fn avoids_colliding_with_existing_sing_tun_interface() {
        let existing = vec!["lo".into(), "enp8s0".into(), "sing-tun".into()];
        assert_eq!(
            pick_non_conflicting_tun_name(Some("sing-tun"), &existing),
            "chengliu-tun"
        );
        let existing2 = vec!["lo".into(), "chengliu-tun".into()];
        assert_eq!(
            pick_non_conflicting_tun_name(None, &existing2),
            "cl-tun-1"
        );
    }

    #[test]
    fn detects_linux_iff_up_independent_of_operstate() {
        assert!(parse_linux_iface_flags_is_up("0x1091\n"));
        assert!(!parse_linux_iface_flags_is_up("0x1090\n"));
        assert!(!parse_linux_iface_flags_is_up("invalid"));
    }

    #[test]
    fn detects_ipv6_default_route() {
        assert!(!parse_ip6_json_has_default_route("[]", None));
        assert!(parse_ip6_json_has_default_route(
            r#"[{"dst":"default","dev":"enp8s0"}]"#,
            None
        ));
        assert!(!parse_ip6_json_has_default_route(
            r#"[{"dst":"default","dev":"chengliu-tun"}]"#,
            Some("chengliu-tun")
        ));
    }

    #[test]
    fn tun_route_detection_ignores_kernel_local_and_link_routes() {
        let only_kernel = r#"[
          {"type":"local","dst":"198.18.0.1","dev":"chengliu-tun","protocol":"kernel","scope":"host","table":"local"},
          {"type":"broadcast","dst":"198.18.0.3","dev":"chengliu-tun","protocol":"kernel","scope":"link","table":"local"},
          {"dst":"198.18.0.0/30","dev":"chengliu-tun","protocol":"kernel","scope":"link"}
        ]"#;
        assert!(!parse_tun_route_is_active(only_kernel, "chengliu-tun"));

        let policy_default = r#"[
          {"type":"local","dst":"198.18.0.1","dev":"chengliu-tun","protocol":"kernel","scope":"host","table":"local"},
          {"dst":"default","dev":"chengliu-tun","table":"2022"}
        ]"#;
        assert!(parse_tun_route_is_active(policy_default, "chengliu-tun"));
        assert!(!parse_tun_route_is_active(policy_default, "sing-tun"));

        let split_routes = r#"[
          {"dst":"1.0.0.0/8","dev":"chengliu-tun","protocol":"boot"}
        ]"#;
        assert!(parse_tun_route_is_active(split_routes, "chengliu-tun"));
    }

    #[test]
    fn detects_when_policy_route_bypasses_tun_after_networkd_restart() {
        let routed_via_tun = r#"[
          {"dst":"1.1.1.1","dev":"chengliu-tun","prefsrc":"172.19.0.1","flags":[]}
        ]"#;
        assert!(parse_ip_route_get_uses_iface(routed_via_tun, "chengliu-tun"));
        assert!(!parse_ip_route_get_uses_iface(routed_via_tun, "singbox-tun"));

        let bypassed_to_physical = r#"[
          {"dst":"1.1.1.1","gateway":"192.168.1.1","dev":"enp8s0","prefsrc":"192.168.1.10","flags":[]}
        ]"#;
        assert!(!parse_ip_route_get_uses_iface(
            bypassed_to_physical,
            "chengliu-tun"
        ));
        assert!(!parse_ip_route_get_uses_iface("[]", "chengliu-tun"));
        assert!(!parse_ip_route_get_uses_iface("not-json", "chengliu-tun"));
    }

    #[test]
    fn tun_requires_root_and_accessible_tun_device() {
        let mut report = LinuxEnvironmentReport {
            os_pretty_name: "Ubuntu".into(),
            kernel_release: "7.0.0".into(),
            is_wsl: false,
            wsl_distro: None,
            is_root: false,
            has_cap_net_admin: true,
            tun_device_exists: true,
            tun_device_accessible: true,
            has_ipv6_default_route: false,
            host_route_excludes: Vec::new(),
            existing_interfaces: Vec::new(),
            dns_summary: "systemd-resolved".into(),
            has_nft: true,
            has_iptables: true,
        };
        assert!(!report.can_start_tun());

        report.is_root = true;
        assert!(report.can_start_tun());

        report.tun_device_accessible = false;
        assert!(!report.can_start_tun());
    }
}
