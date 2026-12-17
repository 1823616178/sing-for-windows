use crate::win_sec::to_wide_null;
use chengliu_contract::{AppError, ErrorCode, ErrorStage, RecoveryItem};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsStr;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::time::{Duration, Instant};
use windows::core::{PCWSTR, PWSTR};
use windows::Win32::Foundation::{
    ERROR_BUFFER_OVERFLOW, ERROR_FILE_NOT_FOUND, ERROR_INSUFFICIENT_BUFFER, ERROR_NO_MORE_ITEMS,
    ERROR_SUCCESS, NO_ERROR,
};
use windows::Win32::NetworkManagement::IpHelper::{
    FreeMibTable, GetAdaptersAddresses, GetExtendedTcpTable, GetIpForwardTable2,
    GAA_FLAG_INCLUDE_GATEWAYS, GAA_FLAG_INCLUDE_PREFIX, IP_ADAPTER_ADDRESSES_LH,
    MIB_IPFORWARD_TABLE2, MIB_TCPTABLE_OWNER_PID, TCP_TABLE_OWNER_PID_LISTENER,
};
use windows::Win32::NetworkManagement::Ndis::IfOperStatusUp;
use windows::Win32::Networking::WinSock::{
    ADDRESS_FAMILY, AF_INET, AF_INET6, AF_UNSPEC, SOCKADDR_IN, SOCKADDR_IN6,
};
use windows::Win32::System::Registry::{
    RegCloseKey, RegDeleteTreeW, RegEnumKeyExW, RegOpenKeyExW, RegQueryValueExW, HKEY,
    HKEY_LOCAL_MACHINE, KEY_ENUMERATE_SUB_KEYS, KEY_READ, KEY_WRITE, REG_MULTI_SZ, REG_SZ,
    REG_VALUE_TYPE,
};

const NRPT_POLICY_SUBKEY: &str =
    r"SYSTEM\CurrentControlSet\Services\Dnscache\Parameters\DnsPolicyConfig";
const IF_TYPE_PROP_VIRTUAL: u32 = 53;
const IF_TYPE_TUNNEL: u32 = 131;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AdapterSnapshot {
    pub friendly_name: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub if_type: u32,
    pub luid: u64,
    pub oper_up: bool,
    #[serde(default)]
    pub dns_servers: Vec<String>,
    #[serde(default)]
    pub unicast_prefixes: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DefaultRouteSnapshot {
    pub interface_luid: u64,
    pub next_hop: String,
    pub metric: u32,
    #[serde(default)]
    pub prefix_length: u8,
    #[serde(default)]
    pub is_ipv6: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RouteEntry {
    pub interface_luid: u64,
    pub destination: String,
    pub prefix_length: u8,
    pub next_hop: String,
    pub metric: u32,
    pub is_ipv6: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct NetworkBaseline {
    #[serde(default)]
    pub adapters: BTreeMap<u64, AdapterSnapshot>,
    #[serde(default)]
    pub default_routes: Vec<DefaultRouteSnapshot>,
    #[serde(default)]
    pub nrpt_subkeys: BTreeSet<String>,
}

#[derive(Debug, Clone)]
pub struct TunReadinessExpectation<'a> {
    pub expected_name: Option<&'a str>,
    pub expect_auto_route: bool,
    pub expect_ipv4: bool,
    pub expect_ipv6: bool,
    pub expect_dns: bool,
}

#[derive(Debug, Clone)]
pub struct TunReadiness {
    pub adapter_present: bool,
    pub adapter_up: bool,
    pub adapter_luid: Option<u64>,
    pub adapter_name: Option<String>,
    pub dns_servers: Vec<String>,
    pub route_present: bool,
    pub dns_ready: bool,
}

/// Verify via Windows IP Helper `GetExtendedTcpTable` that `127.0.0.1:<port>` is owned
/// by `expected_pid` before sending any Clash API secret (W05 port-hijack defense).
pub fn verify_loopback_tcp_port_owner(port: u16, expected_pid: u32) -> Result<bool, AppError> {
    Ok(loopback_listener_pid(port)? == Some(expected_pid))
}

/// Read the listener table without ever competing with a starting kernel
/// for the port. None means that there is no matching listener yet.
pub(crate) fn loopback_listener_pid(port: u16) -> Result<Option<u32>, AppError> {
    unsafe {
        let mut size = 0u32;
        let first = GetExtendedTcpTable(
            None,
            &mut size,
            false,
            AF_INET.0 as u32,
            TCP_TABLE_OWNER_PID_LISTENER,
            0,
        );
        if first != ERROR_INSUFFICIENT_BUFFER.0 && first != NO_ERROR.0 {
            return Err(AppError::new(
                ErrorCode::PortConflict,
                ErrorStage::Readiness,
                "无法查询系统 TCP 监听端口归属",
            ));
        }

        let mut buf = vec![0u8; size as usize + 1024];
        let mut actual_size = buf.len() as u32;
        let ret = GetExtendedTcpTable(
            Some(buf.as_mut_ptr().cast()),
            &mut actual_size,
            false,
            AF_INET.0 as u32,
            TCP_TABLE_OWNER_PID_LISTENER,
            0,
        );
        if ret != NO_ERROR.0 {
            return Err(AppError::new(
                ErrorCode::PortConflict,
                ErrorStage::Readiness,
                "读取系统 TCP 监听表失败",
            ));
        }

        let table = &*(buf.as_ptr() as *const MIB_TCPTABLE_OWNER_PID);
        let count = table.dwNumEntries as usize;
        let rows = std::slice::from_raw_parts(table.table.as_ptr(), count);

        let loopback_net = u32::from_ne_bytes(Ipv4Addr::LOCALHOST.octets());
        let port_be = port.to_be() as u32;

        for row in rows {
            let local_port = row.dwLocalPort & 0xFFFF;
            if local_port == port_be && (row.dwLocalAddr == loopback_net || row.dwLocalAddr == 0) {
                return Ok(Some(row.dwOwningPid));
            }
        }
        Ok(None)
    }
}

/// Capture current Windows network adapters, IPv4/IPv6 DNS servers, default/split routes,
/// and existing NRPT subkeys before a TUN session starts.
pub fn capture_network_baseline() -> Result<NetworkBaseline, AppError> {
    let adapters = list_adapters()?;
    let all_routes = list_all_routes()?;
    let default_routes = all_routes
        .into_iter()
        .filter(|r| r.prefix_length <= 1)
        .map(|r| DefaultRouteSnapshot {
            interface_luid: r.interface_luid,
            next_hop: r.next_hop,
            metric: r.metric,
            prefix_length: r.prefix_length,
            is_ipv6: r.is_ipv6,
        })
        .collect();
    let nrpt_subkeys = list_nrpt_policies().into_keys().collect();
    Ok(NetworkBaseline {
        adapters,
        default_routes,
        nrpt_subkeys,
    })
}

/// Check whether the target TUN adapter is up, has effective non-on-link routes,
/// and has interface DNS configured (when expected).
pub fn check_tun_ready(
    expect: &TunReadinessExpectation<'_>,
    baseline: &NetworkBaseline,
) -> Result<TunReadiness, AppError> {
    let current_adapters = list_adapters()?;
    let mut matched: Option<&AdapterSnapshot> = None;

    if let Some(name) = expect.expected_name {
        matched = current_adapters
            .values()
            .find(|a| a.friendly_name.eq_ignore_ascii_case(name));
    }
    // Constrained fallback: only match a newly appeared virtual/tunnel/Wintun adapter,
    // never an unrelated physical Wi-Fi/USB Ethernet adapter plugged in during startup.
    if matched.is_none() {
        matched = current_adapters
            .values()
            .find(|a| !baseline.adapters.contains_key(&a.luid) && looks_like_tun_adapter(a));
    }

    let Some(adapter) = matched else {
        return Ok(TunReadiness {
            adapter_present: false,
            adapter_up: false,
            adapter_luid: None,
            adapter_name: None,
            dns_servers: Vec::new(),
            route_present: false,
            dns_ready: false,
        });
    };

    let route_present = if !expect.expect_auto_route {
        true
    } else {
        let mut luid_routes = list_routes_for_luid(AF_INET, adapter.luid)?;
        if expect.expect_ipv6 {
            if let Ok(v6) = list_routes_for_luid(AF_INET6, adapter.luid) {
                luid_routes.extend(v6);
            }
        }
        has_effective_tun_routes(
            &luid_routes,
            &adapter.unicast_prefixes,
            expect.expect_ipv4,
            expect.expect_ipv6,
        )
    };

    let dns_ready = !expect.expect_dns || !adapter.dns_servers.is_empty();

    Ok(TunReadiness {
        adapter_present: true,
        adapter_up: adapter.oper_up,
        adapter_luid: Some(adapter.luid),
        adapter_name: Some(adapter.friendly_name.clone()),
        dns_servers: adapter.dns_servers.clone(),
        route_present,
        dns_ready,
    })
}

/// Poll network restoration up to `max_wait` so Wintun interface/route/DNS teardown
/// settles cleanly without fixed sleeps or spurious `RecoveryPending` errors.
pub fn wait_network_restored(
    baseline: &NetworkBaseline,
    session_adapter_name: Option<&str>,
    session_adapter_luid: Option<u64>,
    session_tun_dns: &[String],
    max_wait: Duration,
) -> Result<Vec<RecoveryItem>, AppError> {
    let deadline = Instant::now() + max_wait;
    loop {
        let items = verify_network_restored(
            baseline,
            session_adapter_name,
            session_adapter_luid,
            session_tun_dns,
        )?;
        if items.is_empty() || Instant::now() >= deadline {
            return Ok(items);
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

/// Verify after disconnect that session-created TUN adapters, IPv4/IPv6 routes,
/// session-injected DNS settings, and session NRPT rules are gone without
/// flagging unrelated external network changes (e.g. Wi-Fi switch or DHCP renew).
pub fn verify_network_restored(
    baseline: &NetworkBaseline,
    session_adapter_name: Option<&str>,
    session_adapter_luid: Option<u64>,
    session_tun_dns: &[String],
) -> Result<Vec<RecoveryItem>, AppError> {
    let current_adapters = list_adapters()?;
    let current_routes = list_all_routes()?;
    let current_nrpt = list_nrpt_policies();
    Ok(evaluate_network_restoration(
        baseline,
        &current_adapters,
        &current_routes,
        &current_nrpt,
        session_adapter_name,
        session_adapter_luid,
        session_tun_dns,
    ))
}

/// Best-effort removal of NRPT subkeys that are provably created during our session
/// (absent from baseline AND pointing to our session's TUN DNS or branded by sing-box/chengliu).
pub fn cleanup_owned_nrpt_residuals(baseline: &NetworkBaseline, session_tun_dns: &[String]) {
    let current = list_nrpt_policies();
    let owned = find_owned_nrpt_subkeys(baseline, &current, session_tun_dns);
    if owned.is_empty() {
        return;
    }
    let parent_w = to_wide_null(OsStr::new(NRPT_POLICY_SUBKEY));
    let mut parent = HKEY::default();
    let status = unsafe {
        RegOpenKeyExW(
            HKEY_LOCAL_MACHINE,
            PCWSTR(parent_w.as_ptr()),
            Some(0),
            KEY_WRITE,
            &mut parent,
        )
    };
    if status != ERROR_SUCCESS {
        return;
    }
    for subkey in owned {
        let sub_w = to_wide_null(OsStr::new(&subkey));
        unsafe {
            let _ = RegDeleteTreeW(parent, PCWSTR(sub_w.as_ptr()));
        }
    }
    unsafe {
        let _ = RegCloseKey(parent);
    }
}

fn looks_like_tun_adapter(adapter: &AdapterSnapshot) -> bool {
    let desc = adapter.description.to_ascii_lowercase();
    let name = adapter.friendly_name.to_ascii_lowercase();
    desc.contains("wintun")
        || desc.contains("tun ")
        || desc.ends_with("tun")
        || name.contains("chengliu")
        || matches!(adapter.if_type, IF_TYPE_PROP_VIRTUAL | IF_TYPE_TUNNEL)
}

fn is_windows_placeholder_ipv6_dns(ip: Ipv6Addr) -> bool {
    let segs = ip.segments();
    segs[0] == 0xfec0 && segs[1] == 0 && segs[2] == 0 && segs[3] == 0xffff
}

fn normalize_cidr(ip: IpAddr, prefix_len: u8) -> String {
    match ip {
        IpAddr::V4(v4) => {
            let len = prefix_len.min(32);
            let mask = if len == 0 {
                0u32
            } else {
                !0u32 << (32 - len)
            };
            let net = Ipv4Addr::from(u32::from(v4) & mask);
            format!("{net}/{len}")
        }
        IpAddr::V6(v6) => {
            let len = prefix_len.min(128);
            let mask = if len == 0 {
                0u128
            } else {
                !0u128 << (128 - len)
            };
            let net = Ipv6Addr::from(u128::from(v6) & mask);
            format!("{net}/{len}")
        }
    }
}

pub fn is_auto_generated_local_route(route: &RouteEntry, adapter_unicast_cidrs: &[String]) -> bool {
    let Ok(ip) = route.destination.parse::<IpAddr>() else {
        return false;
    };
    match ip {
        IpAddr::V4(v4) => {
            if route.prefix_length == 32 {
                return true;
            }
            if v4.is_multicast() || v4.is_broadcast() || v4.is_link_local() {
                return true;
            }
            let cidr = normalize_cidr(IpAddr::V4(v4), route.prefix_length);
            adapter_unicast_cidrs.iter().any(|local| local == &cidr)
        }
        IpAddr::V6(v6) => {
            if route.prefix_length == 128 {
                return true;
            }
            let seg0 = v6.segments()[0];
            if v6.is_multicast() || (seg0 & 0xffc0) == 0xfe80 {
                return true;
            }
            let cidr = normalize_cidr(IpAddr::V6(v6), route.prefix_length);
            adapter_unicast_cidrs.iter().any(|local| local == &cidr)
        }
    }
}

pub fn has_effective_tun_routes(
    routes: &[RouteEntry],
    adapter_unicast_cidrs: &[String],
    expect_ipv4: bool,
    expect_ipv6: bool,
) -> bool {
    let effective: Vec<&RouteEntry> = routes
        .iter()
        .filter(|r| !is_auto_generated_local_route(r, adapter_unicast_cidrs))
        .collect();

    let v4_ok = if !expect_ipv4 {
        true
    } else {
        let v4: Vec<&&RouteEntry> = effective.iter().filter(|r| !r.is_ipv6).collect();
        let has_default = v4.iter().any(|r| r.prefix_length == 0);
        let has_split_low = v4
            .iter()
            .any(|r| r.prefix_length == 1 && r.destination == "0.0.0.0");
        let has_split_high = v4
            .iter()
            .any(|r| r.prefix_length == 1 && r.destination == "128.0.0.0");
        let has_custom_routed = v4.iter().any(|r| r.prefix_length > 1);
        has_default || (has_split_low && has_split_high) || has_custom_routed
    };

    let v6_ok = if !expect_ipv6 {
        true
    } else {
        let v6: Vec<&&RouteEntry> = effective.iter().filter(|r| r.is_ipv6).collect();
        let has_default = v6.iter().any(|r| r.prefix_length == 0);
        let has_split_low = v6.iter().any(|r| {
            r.prefix_length == 1
                && r.destination
                    .parse::<Ipv6Addr>()
                    .is_ok_and(|ip| ip == Ipv6Addr::UNSPECIFIED)
        });
        let has_split_high = v6.iter().any(|r| {
            r.prefix_length == 1
                && r.destination
                    .parse::<Ipv6Addr>()
                    .is_ok_and(|ip| ip.segments()[0] == 0x8000 && ip.segments()[1..] == [0; 7])
        });
        let has_custom_routed = v6.iter().any(|r| r.prefix_length > 1);
        has_default || (has_split_low && has_split_high) || has_custom_routed
    };

    v4_ok && v6_ok
}

fn find_owned_nrpt_subkeys(
    baseline: &NetworkBaseline,
    current_nrpt: &BTreeMap<String, Vec<String>>,
    session_tun_dns: &[String],
) -> Vec<String> {
    let mut owned = Vec::new();
    for (subkey, servers) in current_nrpt {
        if baseline.nrpt_subkeys.contains(subkey) {
            continue;
        }
        let lower_key = subkey.to_ascii_lowercase();
        let name_matches = lower_key.contains("sing-box") || lower_key.contains("chengliu");
        let dns_matches = !session_tun_dns.is_empty()
            && servers
                .iter()
                .any(|s| session_tun_dns.iter().any(|t| s.eq_ignore_ascii_case(t)));
        if name_matches || dns_matches {
            owned.push(subkey.clone());
        }
    }
    owned
}

pub fn evaluate_network_restoration(
    baseline: &NetworkBaseline,
    current_adapters: &BTreeMap<u64, AdapterSnapshot>,
    current_routes: &[RouteEntry],
    current_nrpt: &BTreeMap<String, Vec<String>>,
    session_adapter_name: Option<&str>,
    session_adapter_luid: Option<u64>,
    session_tun_dns: &[String],
) -> Vec<RecoveryItem> {
    let mut residuals = Vec::new();
    let baseline_luids: BTreeSet<u64> = baseline.adapters.keys().copied().collect();
    let mut lingering_luids: BTreeSet<u64> = BTreeSet::new();

    // 1. Check whether our session TUN adapter is still lingering.
    for adapter in current_adapters.values() {
        let is_ours = session_adapter_luid == Some(adapter.luid)
            || session_adapter_name
                .map(|n| adapter.friendly_name.eq_ignore_ascii_case(n))
                .unwrap_or(false);
        if is_ours && !baseline_luids.contains(&adapter.luid) {
            lingering_luids.insert(adapter.luid);
            residuals.push(RecoveryItem {
                category: "adapter".to_string(),
                identifier: adapter.friendly_name.clone(),
                description: format!("虚拟网卡「{}」在断开后仍然存在", adapter.friendly_name),
                owned_by_session: true,
                modified_externally: false,
            });
        }
    }

    // 2. Check whether ANY IPv4 or IPv6 route (default, split /1, or custom prefix)
    // still points to our session TUN LUID.
    let mut reported_route_keys: BTreeSet<(u64, bool)> = BTreeSet::new();
    for route in current_routes {
        let is_our_luid = session_adapter_luid == Some(route.interface_luid)
            || lingering_luids.contains(&route.interface_luid);
        if !is_our_luid {
            continue;
        }
        let local_cidrs = current_adapters
            .get(&route.interface_luid)
            .map(|a| a.unicast_prefixes.as_slice())
            .unwrap_or(&[]);
        if is_auto_generated_local_route(route, local_cidrs) {
            continue;
        }
        if reported_route_keys.insert((route.interface_luid, route.is_ipv6)) {
            let family = if route.is_ipv6 { "IPv6" } else { "IPv4" };
            residuals.push(RecoveryItem {
                category: "route".to_string(),
                identifier: format!("luid:{}:{}", route.interface_luid, family.to_ascii_lowercase()),
                description: format!("检测到指向已停止虚拟网卡的 {family} 路由残留"),
                owned_by_session: true,
                modified_externally: false,
            });
        }
    }

    // 3. Check whether any pre-existing adapter still has our session TUN DNS server
    // injected (without flagging normal Wi-Fi/DHCP DNS changes).
    if !session_tun_dns.is_empty() {
        for (luid, base_adapter) in &baseline.adapters {
            let Some(cur_adapter) = current_adapters.get(luid) else {
                continue;
            };
            let leaked_dns = cur_adapter.dns_servers.iter().find(|cur_dns| {
                session_tun_dns
                    .iter()
                    .any(|tun_dns| cur_dns.eq_ignore_ascii_case(tun_dns))
                    && !base_adapter
                        .dns_servers
                        .iter()
                        .any(|base_dns| cur_dns.eq_ignore_ascii_case(base_dns))
            });
            if let Some(dns) = leaked_dns {
                residuals.push(RecoveryItem {
                    category: "dns".to_string(),
                    identifier: format!("{}:{dns}", cur_adapter.friendly_name),
                    description: format!(
                        "网卡「{}」的 DNS 仍残留本会话隧道地址（{dns}），请核查 DNS 设置",
                        cur_adapter.friendly_name
                    ),
                    owned_by_session: true,
                    modified_externally: false,
                });
            }
        }
    }

    // 4. Check for NRPT DNS policy rules created during our session.
    for subkey in find_owned_nrpt_subkeys(baseline, current_nrpt, session_tun_dns) {
        residuals.push(RecoveryItem {
            category: "dns".to_string(),
            identifier: format!("nrpt:{subkey}"),
            description: "检测到残留的 Windows NRPT 隧道 DNS 策略规则".to_string(),
            owned_by_session: true,
            modified_externally: false,
        });
    }

    residuals
}

fn list_adapters() -> Result<BTreeMap<u64, AdapterSnapshot>, AppError> {
    unsafe {
        let flags = GAA_FLAG_INCLUDE_GATEWAYS | GAA_FLAG_INCLUDE_PREFIX;
        let mut size = 32 * 1024u32;
        let mut buf = vec![0u8; size as usize];

        for _ in 0..3 {
            let ret = GetAdaptersAddresses(
                AF_UNSPEC.0 as u32,
                flags,
                None,
                Some(buf.as_mut_ptr().cast()),
                &mut size,
            );
            if ret == NO_ERROR.0 {
                break;
            }
            if ret == ERROR_BUFFER_OVERFLOW.0 {
                buf.resize(size as usize, 0);
                continue;
            }
            return Err(AppError::new(
                ErrorCode::Internal,
                ErrorStage::Recovery,
                "无法查询 Windows 网络适配器列表",
            ));
        }

        let mut out = BTreeMap::new();
        let mut cur = buf.as_ptr() as *const IP_ADAPTER_ADDRESSES_LH;
        while !cur.is_null() {
            let a = &*cur;
            let friendly_name = a.FriendlyName.to_string().unwrap_or_default();
            let description = a.Description.to_string().unwrap_or_default();
            let if_type = a.IfType;
            let luid = a.Luid.Value;
            let oper_up = a.OperStatus == IfOperStatusUp;

            let mut dns_servers = Vec::new();
            let mut dns_ptr = a.FirstDnsServerAddress;
            while !dns_ptr.is_null() {
                let d = &*dns_ptr;
                if !d.Address.lpSockaddr.is_null() {
                    let sa = &*d.Address.lpSockaddr;
                    if sa.sa_family == AF_INET {
                        let sin = &*(d.Address.lpSockaddr as *const SOCKADDR_IN);
                        let ip = Ipv4Addr::from(u32::from_be(sin.sin_addr.S_un.S_addr));
                        dns_servers.push(ip.to_string());
                    } else if sa.sa_family == AF_INET6 {
                        let sin6 = &*(d.Address.lpSockaddr as *const SOCKADDR_IN6);
                        let ip = Ipv6Addr::from(sin6.sin6_addr.u.Byte);
                        if !is_windows_placeholder_ipv6_dns(ip) {
                            dns_servers.push(ip.to_string());
                        }
                    }
                }
                dns_ptr = d.Next;
            }

            let mut unicast_prefixes = Vec::new();
            let mut uni_ptr = a.FirstUnicastAddress;
            while !uni_ptr.is_null() {
                let u = &*uni_ptr;
                if !u.Address.lpSockaddr.is_null() {
                    let sa = &*u.Address.lpSockaddr;
                    if sa.sa_family == AF_INET {
                        let sin = &*(u.Address.lpSockaddr as *const SOCKADDR_IN);
                        let ip = Ipv4Addr::from(u32::from_be(sin.sin_addr.S_un.S_addr));
                        unicast_prefixes.push(normalize_cidr(IpAddr::V4(ip), u.OnLinkPrefixLength));
                    } else if sa.sa_family == AF_INET6 {
                        let sin6 = &*(u.Address.lpSockaddr as *const SOCKADDR_IN6);
                        let ip = Ipv6Addr::from(sin6.sin6_addr.u.Byte);
                        unicast_prefixes.push(normalize_cidr(IpAddr::V6(ip), u.OnLinkPrefixLength));
                    }
                }
                uni_ptr = u.Next;
            }

            out.insert(
                luid,
                AdapterSnapshot {
                    friendly_name,
                    description,
                    if_type,
                    luid,
                    oper_up,
                    dns_servers,
                    unicast_prefixes,
                },
            );
            cur = a.Next;
        }
        Ok(out)
    }
}

fn list_all_routes() -> Result<Vec<RouteEntry>, AppError> {
    let mut routes = list_routes_for_family(AF_INET, None)?;
    if let Ok(v6) = list_routes_for_family(AF_INET6, None) {
        routes.extend(v6);
    }
    Ok(routes)
}

fn list_routes_for_luid(family: ADDRESS_FAMILY, target_luid: u64) -> Result<Vec<RouteEntry>, AppError> {
    list_routes_for_family(family, Some(target_luid))
}

fn list_routes_for_family(
    family: ADDRESS_FAMILY,
    filter_luid: Option<u64>,
) -> Result<Vec<RouteEntry>, AppError> {
    unsafe {
        let mut table_ptr: *mut MIB_IPFORWARD_TABLE2 = std::ptr::null_mut();
        let ret = GetIpForwardTable2(family, &mut table_ptr);
        if ret != NO_ERROR || table_ptr.is_null() {
            return Err(AppError::new(
                ErrorCode::Internal,
                ErrorStage::Recovery,
                "无法读取系统路由表",
            ));
        }

        let table = &*table_ptr;
        let rows = std::slice::from_raw_parts(table.Table.as_ptr(), table.NumEntries as usize);
        let mut out = Vec::new();
        let is_ipv6 = family == AF_INET6;
        for row in rows {
            let luid = row.InterfaceLuid.Value;
            if filter_luid.is_some_and(|target| target != luid) {
                continue;
            }
            let (destination, next_hop) = if is_ipv6 {
                let dst = Ipv6Addr::from(row.DestinationPrefix.Prefix.Ipv6.sin6_addr.u.Byte);
                let hop = Ipv6Addr::from(row.NextHop.Ipv6.sin6_addr.u.Byte);
                (dst.to_string(), hop.to_string())
            } else {
                let dst = Ipv4Addr::from(u32::from_be(
                    row.DestinationPrefix.Prefix.Ipv4.sin_addr.S_un.S_addr,
                ));
                let hop = Ipv4Addr::from(u32::from_be(row.NextHop.Ipv4.sin_addr.S_un.S_addr));
                (dst.to_string(), hop.to_string())
            };
            out.push(RouteEntry {
                interface_luid: luid,
                destination,
                prefix_length: row.DestinationPrefix.PrefixLength,
                next_hop,
                metric: row.Metric,
                is_ipv6,
            });
        }
        FreeMibTable(table_ptr.cast());
        Ok(out)
    }
}

fn list_nrpt_policies() -> BTreeMap<String, Vec<String>> {
    let mut out = BTreeMap::new();
    let subkey_w = to_wide_null(OsStr::new(NRPT_POLICY_SUBKEY));
    let mut root = HKEY::default();
    let status = unsafe {
        RegOpenKeyExW(
            HKEY_LOCAL_MACHINE,
            PCWSTR(subkey_w.as_ptr()),
            Some(0),
            KEY_READ | KEY_ENUMERATE_SUB_KEYS,
            &mut root,
        )
    };
    if status != ERROR_SUCCESS {
        return out;
    }

    let mut index = 0u32;
    loop {
        let mut name_buf = [0u16; 256];
        let mut name_len = name_buf.len() as u32;
        let ret = unsafe {
            RegEnumKeyExW(
                root,
                index,
                Some(PWSTR(name_buf.as_mut_ptr())),
                &mut name_len,
                None,
                None,
                None,
                None,
            )
        };
        if ret == ERROR_NO_MORE_ITEMS {
            break;
        }
        if ret != ERROR_SUCCESS {
            break;
        }
        index += 1;
        let name = String::from_utf16_lossy(&name_buf[..name_len as usize]);
        let servers = read_nrpt_generic_dns(root, &name);
        out.insert(name, servers);
    }

    unsafe {
        let _ = RegCloseKey(root);
    }
    out
}

fn read_nrpt_generic_dns(parent: HKEY, subkey: &str) -> Vec<String> {
    let sub_w = to_wide_null(OsStr::new(subkey));
    let mut key = HKEY::default();
    let status = unsafe { RegOpenKeyExW(parent, PCWSTR(sub_w.as_ptr()), Some(0), KEY_READ, &mut key) };
    if status != ERROR_SUCCESS {
        return Vec::new();
    }
    let val_w = to_wide_null(OsStr::new("GenericDNSServers"));
    let mut reg_type = REG_VALUE_TYPE::default();
    let mut len = 0u32;
    let first = unsafe {
        RegQueryValueExW(
            key,
            PCWSTR(val_w.as_ptr()),
            None,
            Some(&mut reg_type),
            None,
            Some(&mut len),
        )
    };
    let mut servers = Vec::new();
    if first == ERROR_SUCCESS
        && len >= 2
        && (reg_type == REG_SZ || reg_type == REG_MULTI_SZ)
        && len.is_multiple_of(2)
    {
        let mut words = vec![0u16; len as usize / 2];
        let second = unsafe {
            RegQueryValueExW(
                key,
                PCWSTR(val_w.as_ptr()),
                None,
                Some(&mut reg_type),
                Some(words.as_mut_ptr().cast()),
                Some(&mut len),
            )
        };
        if second == ERROR_SUCCESS {
            words.truncate(len as usize / 2);
            for chunk in words.split(|&w| w == 0) {
                if chunk.is_empty() {
                    continue;
                }
                let text = String::from_utf16_lossy(chunk);
                for part in text.split([';', ',', ' ']) {
                    let s = part.trim();
                    if !s.is_empty() {
                        servers.push(s.to_string());
                    }
                }
            }
        }
    } else if first == ERROR_FILE_NOT_FOUND {
        // Policy without GenericDNSServers
    }
    unsafe {
        let _ = RegCloseKey(key);
    }
    servers
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    #[test]
    fn verifies_own_loopback_tcp_port_owner() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let my_pid = std::process::id();
        assert_eq!(loopback_listener_pid(port).unwrap(), Some(my_pid));
        assert!(verify_loopback_tcp_port_owner(port, my_pid).unwrap());
        assert!(!verify_loopback_tcp_port_owner(port, my_pid.wrapping_add(99999)).unwrap());
        drop(listener);
        assert_eq!(loopback_listener_pid(port).unwrap(), None);
    }

    #[test]
    fn captures_windows_network_baseline() {
        let base = capture_network_baseline().unwrap();
        assert!(!base.adapters.is_empty());
    }

    #[test]
    fn filters_windows_placeholder_ipv6_dns() {
        assert!(is_windows_placeholder_ipv6_dns(
            "fec0:0:0:ffff::1".parse().unwrap()
        ));
        assert!(is_windows_placeholder_ipv6_dns(
            "fec0:0:0:ffff::3".parse().unwrap()
        ));
        assert!(!is_windows_placeholder_ipv6_dns(
            "fdfe:dcba:9876::2".parse().unwrap()
        ));
        assert!(!is_windows_placeholder_ipv6_dns(
            "2001:4860:4860::8888".parse().unwrap()
        ));
    }

    #[test]
    fn rejects_on_link_and_partial_split_routes_as_tun_ready() {
        let local = vec!["172.19.0.0/30".to_string()];
        let mk = |dst: &str, plen: u8, is_ipv6: bool| RouteEntry {
            interface_luid: 42,
            destination: dst.into(),
            prefix_length: plen,
            next_hop: if is_ipv6 { "::" } else { "0.0.0.0" }.into(),
            metric: 0,
            is_ipv6,
        };
        // Only Windows auto-generated routes -> NOT ready!
        let auto_only = vec![
            mk("172.19.0.0", 30, false),
            mk("172.19.0.1", 32, false),
            mk("172.19.0.3", 32, false),
            mk("224.0.0.0", 4, false),
            mk("255.255.255.255", 32, false),
        ];
        assert!(!has_effective_tun_routes(&auto_only, &local, true, false));

        // Only first half of split default route -> NOT ready yet!
        let mut half_split = auto_only.clone();
        half_split.push(mk("0.0.0.0", 1, false));
        assert!(!has_effective_tun_routes(&half_split, &local, true, false));

        // Full split default route -> ready!
        let mut full_split = half_split;
        full_split.push(mk("128.0.0.0", 1, false));
        assert!(has_effective_tun_routes(&full_split, &local, true, false));

        // Full IPv4 + IPv6 expected -> fails until IPv6 route present.
        assert!(!has_effective_tun_routes(&full_split, &local, true, true));
        full_split.push(mk("::", 0, true));
        assert!(has_effective_tun_routes(&full_split, &local, true, true));

        // Custom route_address CIDR also satisfies readiness.
        let custom = vec![mk("172.19.0.0", 30, false), mk("10.0.0.0", 8, false)];
        assert!(has_effective_tun_routes(&custom, &local, true, false));
    }

    #[test]
    fn restoration_detects_split_routes_ipv6_leaked_dns_and_nrpt_without_flagging_wifi_change() {
        let mut base = NetworkBaseline::default();
        base.adapters.insert(
            10,
            AdapterSnapshot {
                friendly_name: "Wi-Fi".into(),
                description: "Intel Wi-Fi".into(),
                if_type: 71,
                luid: 10,
                oper_up: true,
                dns_servers: vec!["192.168.1.1".into()],
                unicast_prefixes: vec!["192.168.1.0/24".into()],
            },
        );
        base.nrpt_subkeys.insert("corp-existing".into());

        // Case 1: User switched Wi-Fi DHCP DNS to 10.0.0.1 and added corporate NRPT -> clean!
        let mut cur_clean = base.adapters.clone();
        cur_clean.get_mut(&10).unwrap().dns_servers = vec!["10.0.0.1".into()];
        let mut nrpt_clean = BTreeMap::new();
        nrpt_clean.insert("corp-existing".into(), vec!["10.0.0.53".into()]);
        nrpt_clean.insert("corp-new".into(), vec!["10.1.0.53".into()]);
        let items = evaluate_network_restoration(
            &base,
            &cur_clean,
            &[],
            &nrpt_clean,
            Some("ChengliuTun"),
            Some(99),
            &["172.19.0.2".into()],
        );
        assert!(items.is_empty(), "unexpected residuals: {items:?}");

        // Case 2: Split IPv4 + IPv6 routes on session LUID, leaked TUN DNS on Wi-Fi, and session NRPT!
        let mut cur_dirty = base.adapters.clone();
        cur_dirty.get_mut(&10).unwrap().dns_servers = vec!["172.19.0.2".into()];
        let dirty_routes = vec![
            RouteEntry {
                interface_luid: 99,
                destination: "0.0.0.0".into(),
                prefix_length: 1,
                next_hop: "0.0.0.0".into(),
                metric: 0,
                is_ipv6: false,
            },
            RouteEntry {
                interface_luid: 99,
                destination: "::".into(),
                prefix_length: 1,
                next_hop: "::".into(),
                metric: 0,
                is_ipv6: true,
            },
        ];
        let mut nrpt_dirty = nrpt_clean;
        nrpt_dirty.insert("sing-box-rule-1".into(), vec!["172.19.0.2".into()]);

        let items = evaluate_network_restoration(
            &base,
            &cur_dirty,
            &dirty_routes,
            &nrpt_dirty,
            Some("ChengliuTun"),
            Some(99),
            &["172.19.0.2".into()],
        );
        assert_eq!(items.len(), 4, "got: {items:?}");
        assert!(items.iter().any(|i| i.category == "route" && i.identifier == "luid:99:ipv4"));
        assert!(items.iter().any(|i| i.category == "route" && i.identifier == "luid:99:ipv6"));
        assert!(items.iter().any(|i| i.category == "dns" && i.identifier == "Wi-Fi:172.19.0.2"));
        assert!(items.iter().any(|i| i.category == "dns" && i.identifier == "nrpt:sing-box-rule-1"));
    }
}
