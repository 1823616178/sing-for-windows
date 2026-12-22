use crate::win_sec::{reject_reparse_points, to_wide_null};
use chengliu_contract::{AppError, ErrorCode, ErrorStage, RecoveryItem};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsStr;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::os::windows::process::CommandExt;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};
use windows::core::{PCWSTR, PWSTR};
use windows::Win32::Foundation::{
    FreeLibrary, ERROR_BUFFER_OVERFLOW, ERROR_FILE_NOT_FOUND, ERROR_INSUFFICIENT_BUFFER,
    ERROR_NO_MORE_ITEMS, ERROR_SUCCESS, NO_ERROR,
};
use windows::Win32::NetworkManagement::IpHelper::{
    ConvertInterfaceLuidToGuid, DeleteIpForwardEntry2, FreeMibTable, GetAdaptersAddresses,
    GetExtendedTcpTable, GetIpForwardTable2, GAA_FLAG_INCLUDE_GATEWAYS, GAA_FLAG_INCLUDE_PREFIX,
    IP_ADAPTER_ADDRESSES_LH, MIB_IPFORWARD_ROW2, MIB_IPFORWARD_TABLE2, MIB_TCPTABLE_OWNER_PID,
    TCP_TABLE_OWNER_PID_LISTENER,
};
use windows::Win32::NetworkManagement::Ndis::{IfOperStatusUp, NET_LUID_LH};
use windows::Win32::Networking::WinSock::{
    ADDRESS_FAMILY, AF_INET, AF_INET6, AF_UNSPEC, SOCKADDR_IN, SOCKADDR_IN6,
};
use windows::Win32::System::LibraryLoader::{GetProcAddress, LoadLibraryW};
use windows::Win32::System::Registry::{
    RegCloseKey, RegDeleteTreeW, RegEnumKeyExW, RegOpenKeyExW, RegQueryValueExW, HKEY,
    HKEY_LOCAL_MACHINE, KEY_ENUMERATE_SUB_KEYS, KEY_READ, KEY_WRITE, REG_MULTI_SZ, REG_SZ,
    REG_VALUE_TYPE,
};

mod repair;
pub use repair::repair_owned_network_residuals;
#[cfg(test)]
pub(crate) use repair::{dns_servers_after_repair, owned_adapter_luid};

/// Best-effort flush of Windows `Dnscache` (equivalent to `ipconfig /flushdns`)
/// via `dnsapi.dll!DnsFlushResolverCache`. Clears stale pre-TUN negative or
/// polluted DNS records so the first requests after TUN start/stop resolve cleanly.
pub fn flush_windows_dns_cache() {
    type DnsFlushFn = unsafe extern "system" fn() -> i32;
    let dll_name = to_wide_null(OsStr::new("dnsapi.dll"));
    unsafe {
        let Ok(module) = LoadLibraryW(PCWSTR(dll_name.as_ptr())) else {
            return;
        };
        if let Some(proc) = GetProcAddress(module, windows::core::s!("DnsFlushResolverCache")) {
            let flush: DnsFlushFn = std::mem::transmute(proc);
            let _ = flush();
        }
        let _ = FreeLibrary(module);
    }
}

const NRPT_POLICY_SUBKEY: &str =
    r"SYSTEM\CurrentControlSet\Services\Dnscache\Parameters\DnsPolicyConfig";
const IF_TYPE_SOFTWARE_LOOPBACK: u32 = 24;
const IF_TYPE_PROP_VIRTUAL: u32 = 53;
const IF_TYPE_TUNNEL: u32 = 131;

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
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
    #[serde(default)]
    pub dhcp_enabled: bool,
    #[serde(default)]
    pub guid: Option<String>,
    // DNS source is independent of the interface's IP address assignment.
    // None means unknown, Some([]) means automatic.
    #[serde(default)]
    pub static_dns_v4: Option<Vec<String>>,
    #[serde(default)]
    pub static_dns_v6: Option<Vec<String>>,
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
    #[serde(default)]
    pub protocol: Option<i32>,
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
    // Observations captured at successful TUN startup, never inferred from a stale ledger.
    #[serde(default)]
    pub tun_guid: Option<String>,
    #[serde(default)]
    pub tun_routes: Vec<RouteEntry>,
    #[serde(default)]
    pub observed_dns: BTreeMap<u64, Vec<String>>,
    #[serde(default)]
    pub tun_policies: BTreeMap<String, Vec<String>>,
}

#[derive(Debug, Clone)]
pub struct TunReadinessExpectation {
    pub expected_name: Option<String>,
    pub expected_luid: Option<u64>,
    pub expect_auto_route: bool,
    pub expect_ipv4: bool,
    pub expect_ipv6: bool,
    pub expected_dns: Vec<String>,
    pub custom_routes: bool,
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
    pub routes: Vec<RouteEntry>,
    pub guid: Option<String>,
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
    let mut adapters = list_adapters()?;
    for adapter in adapters.values_mut() {
        repair::capture_dns_sources(adapter);
    }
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
        ..Default::default()
    })
}

/// Check whether the target TUN adapter is up, has effective non-on-link routes,
/// and has interface DNS configured (when expected).
pub fn check_tun_ready(
    expect: &TunReadinessExpectation,
    baseline: &NetworkBaseline,
) -> Result<TunReadiness, AppError> {
    let current_adapters = list_adapters()?;
    let matched = repair::owned_adapter_luid(
        baseline,
        &current_adapters,
        expect.expected_name.as_deref(),
        expect.expected_luid,
    )
    .and_then(|luid| current_adapters.get(&luid));
    let Some(adapter) = matched else {
        return Ok(TunReadiness {
            adapter_present: false,
            adapter_up: false,
            adapter_luid: None,
            adapter_name: None,
            dns_servers: Vec::new(),
            route_present: false,
            dns_ready: false,
            routes: Vec::new(),
            guid: None,
        });
    };

    let mut routes = Vec::new();
    if expect.expect_auto_route {
        if expect.expect_ipv4 {
            routes.extend(list_routes_for_luid(AF_INET, adapter.luid)?);
        }
        if expect.expect_ipv6 {
            routes.extend(list_routes_for_luid(AF_INET6, adapter.luid)?);
        }
        routes.retain(|r| !is_auto_generated_local_route(r, &adapter.unicast_prefixes));
    }
    let route_present = !expect.expect_auto_route
        || (routes_ready(
            &routes,
            expect.expect_ipv4,
            expect.expect_ipv6,
            expect.custom_routes,
        ) && tun_routes_preserved(&baseline.tun_routes, &routes));
    let dns_ready = dns_matches(&adapter.dns_servers, &expect.expected_dns);

    Ok(TunReadiness {
        adapter_present: true,
        adapter_up: adapter.oper_up,
        adapter_luid: Some(adapter.luid),
        adapter_name: Some(adapter.friendly_name.clone()),
        dns_servers: adapter.dns_servers.clone(),
        route_present,
        dns_ready,
        routes,
        guid: adapter.guid.clone(),
    })
}

/// Live TUN health checks verify that every startup route prefix still points to the
/// session adapter without flagging transient Windows route metric recalculations.
fn tun_routes_preserved(expected: &[RouteEntry], current: &[RouteEntry]) -> bool {
    expected.iter().all(|want| {
        current.iter().any(|cur| {
            cur.interface_luid == want.interface_luid
                && cur.is_ipv6 == want.is_ipv6
                && cur.prefix_length == want.prefix_length
                && cur.destination == want.destination
        })
    })
}

fn dns_matches(current: &[String], expected: &[String]) -> bool {
    expected.is_empty()
        || (current.iter().all(|s| expected.contains(s))
            && expected.iter().all(|s| current.contains(s)))
}

impl NetworkBaseline {
    /// Returns true when at least one active, non-TUN, non-loopback host adapter
    /// currently carries a routable IPv6 address and a `::/0` default route.
    ///
    /// On IPv4-only Windows hosts, injecting `fd00::1/126` + `::/0` onto the TUN
    /// adapter causes apps to attempt direct IPv6 dials that fail on the physical
    /// NIC with `WSAENETUNREACH`.
    pub fn has_physical_ipv6_default_route(&self, excluded_tun_name: Option<&str>) -> bool {
        self.default_routes.iter().any(|route| {
            if !route.is_ipv6 || route.prefix_length != 0 {
                return false;
            }
            let Some(adapter) = self.adapters.get(&route.interface_luid) else {
                return false;
            };
            if !adapter.oper_up
                || adapter.if_type == IF_TYPE_SOFTWARE_LOOPBACK
                || looks_like_tun_adapter(adapter)
            {
                return false;
            }
            if excluded_tun_name
                .is_some_and(|name| adapter.friendly_name.eq_ignore_ascii_case(name))
            {
                return false;
            }
            adapter
                .unicast_prefixes
                .iter()
                .any(|prefix| is_routable_host_ipv6_prefix(prefix))
        })
    }

    /// Collects normalized private/local on-link subnets attached to active,
    /// non-TUN, non-loopback host adapters (e.g. Ethernet LAN `192.168.1.0/24`,
    /// VMware/Hyper-V local switches) so they can be added to TUN
    /// `route_exclude_address`. This keeps LAN traffic native and prevents
    /// Windows from falling back into TUN when an offline LAN peer fails ARP.
    pub fn host_local_route_excludes(
        &self,
        excluded_tun_name: Option<&str>,
        include_ipv6: bool,
    ) -> Vec<String> {
        let mut excludes = BTreeSet::new();
        for adapter in self.adapters.values() {
            if !adapter.oper_up
                || adapter.if_type == IF_TYPE_SOFTWARE_LOOPBACK
                || looks_like_tun_adapter(adapter)
            {
                continue;
            }
            if excluded_tun_name
                .is_some_and(|name| adapter.friendly_name.eq_ignore_ascii_case(name))
            {
                continue;
            }
            for prefix in &adapter.unicast_prefixes {
                if is_excludable_host_local_prefix(prefix, include_ipv6) {
                    excludes.insert(prefix.clone());
                }
            }
        }
        excludes.into_iter().collect()
    }

    pub(crate) fn record_tun(&mut self, tun: &TunReadiness, expected: &[String]) {
        self.tun_guid.clone_from(&tun.guid);
        self.tun_routes.clone_from(&tun.routes);
        if self.tun_guid.is_none() || expected.is_empty() {
            return;
        }
        if let Ok(adapters) = list_adapters() {
            let Some(adapter) = tun
                .adapter_luid
                .and_then(|id| adapters.get(&id))
                .filter(|a| a.guid == self.tun_guid)
            else {
                return;
            };
            for (id, base) in &self.adapters {
                let Some(cur) = adapters.get(id) else {
                    continue;
                };
                if base.guid.is_none() || cur.guid != base.guid {
                    continue;
                }
                let injected: Vec<_> = cur
                    .dns_servers
                    .iter()
                    .filter(|s| {
                        expected.contains(s)
                            && !base.dns_servers.contains(s)
                            && adapter
                                .unicast_prefixes
                                .iter()
                                .any(|cidr| address_in_prefix(s, cidr))
                    })
                    .cloned()
                    .collect();
                if !injected.is_empty() {
                    self.observed_dns.insert(*id, injected);
                }
            }
        }
        self.tun_policies = list_nrpt_policies()
            .into_iter()
            .filter(|(name, servers)| {
                !self.nrpt_subkeys.contains(name)
                    && !servers.is_empty()
                    && servers.iter().all(|s| tun.dns_servers.contains(s))
            })
            .collect();
    }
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

/// Only remove branded rules first seen at startup with unchanged DNS servers.
fn cleanup_owned_nrpt_residuals(baseline: &NetworkBaseline, session_tun_dns: &[String]) {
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
            KEY_READ | KEY_WRITE | windows::Win32::System::Registry::REG_SAM_FLAGS(0x10000),
            &mut parent,
        )
    };
    if status != ERROR_SUCCESS {
        return;
    }
    for subkey in owned {
        if !baseline.tun_policies.contains_key(&subkey)
            || baseline.tun_policies.get(&subkey) != current.get(&subkey)
            || !subkey.to_ascii_lowercase().starts_with("sing-box")
                && !subkey.to_ascii_lowercase().starts_with("chengliu")
        {
            continue;
        }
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
    desc.contains("wintun")
        || desc.contains("tun ")
        || desc.ends_with("tun")
        || matches!(adapter.if_type, IF_TYPE_PROP_VIRTUAL | IF_TYPE_TUNNEL)
}

fn is_routable_host_ipv6_prefix(cidr: &str) -> bool {
    let Some((ip_str, _)) = cidr.split_once('/') else {
        return false;
    };
    let Ok(v6) = ip_str.parse::<Ipv6Addr>() else {
        return false;
    };
    !v6.is_unspecified()
        && !v6.is_loopback()
        && !v6.is_multicast()
        && !v6.is_unicast_link_local()
}

fn is_excludable_host_local_prefix(cidr: &str, include_ipv6: bool) -> bool {
    let Some((ip_str, len_str)) = cidr.split_once('/') else {
        return false;
    };
    let (Ok(ip), Ok(prefix_len)) = (ip_str.parse::<IpAddr>(), len_str.parse::<u8>()) else {
        return false;
    };
    match ip {
        IpAddr::V4(v4) => {
            if !(8..=30).contains(&prefix_len) {
                return false;
            }
            let [a, b, ..] = v4.octets();
            let is_rfc1918 = (a == 10 && prefix_len >= 8)
                || (a == 172 && (16..=31).contains(&b) && prefix_len >= 12)
                || (a == 192 && b == 168 && prefix_len >= 16);
            let is_link_local = a == 169 && b == 254 && prefix_len >= 16;
            let is_cgnat = a == 100 && (64..=127).contains(&b) && prefix_len >= 10;
            is_rfc1918 || is_link_local || is_cgnat
        }
        IpAddr::V6(v6) => {
            if !include_ipv6 || !(48..=126).contains(&prefix_len) {
                return false;
            }
            (v6.segments()[0] & 0xfe00) == 0xfc00
        }
    }
}

fn is_windows_placeholder_ipv6_dns(ip: Ipv6Addr) -> bool {
    let segs = ip.segments();
    segs[0] == 0xfec0 && segs[1] == 0 && segs[2] == 0 && segs[3] == 0xffff
}

fn address_in_prefix(server: &str, prefix: &str) -> bool {
    let Some((_, len)) = prefix.split_once('/') else {
        return false;
    };
    match (server.parse::<IpAddr>(), len.parse::<u8>()) {
        (Ok(ip), Ok(bits)) => normalize_cidr(ip, bits) == prefix,
        _ => false,
    }
}

fn normalize_cidr(ip: IpAddr, prefix_len: u8) -> String {
    match ip {
        IpAddr::V4(v4) => {
            let len = prefix_len.min(32);
            let mask = if len == 0 { 0u32 } else { !0u32 << (32 - len) };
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
    // Windows reports its own interface routes as LOCAL. A manually added
    // /32 or /128 can be a real route and must block an unsafe uninstall.
    if let Some(protocol) = route.protocol {
        return protocol == windows::Win32::Networking::WinSock::MIB_IPPROTO_LOCAL.0;
    }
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
    let effective: Vec<RouteEntry> = routes
        .iter()
        .filter(|r| !is_auto_generated_local_route(r, adapter_unicast_cidrs))
        .cloned()
        .collect();

    routes_ready(&effective, expect_ipv4, expect_ipv6, true)
}

fn routes_ready(
    effective: &[RouteEntry],
    expect_ipv4: bool,
    expect_ipv6: bool,
    custom: bool,
) -> bool {
    let v4_ok = if !expect_ipv4 {
        true
    } else {
        let v4: Vec<&RouteEntry> = effective.iter().filter(|r| !r.is_ipv6).collect();
        let has_default = v4.iter().any(|r| r.prefix_length == 0);
        let has_split_low = v4
            .iter()
            .any(|r| r.prefix_length == 1 && r.destination == "0.0.0.0");
        let has_split_high = v4
            .iter()
            .any(|r| r.prefix_length == 1 && r.destination == "128.0.0.0");
        let has_custom_routed = v4.iter().any(|r| r.prefix_length > 1);
        has_default || (has_split_low && has_split_high) || (custom && has_custom_routed)
    };

    let v6_ok = if !expect_ipv6 {
        true
    } else {
        let v6: Vec<&RouteEntry> = effective.iter().filter(|r| r.is_ipv6).collect();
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
        has_default || (has_split_low && has_split_high) || (custom && has_custom_routed)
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
        if (name_matches && dns_matches) || baseline.tun_policies.contains_key(subkey) {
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
        let is_ours = session_adapter_luid.map_or_else(
            || session_adapter_name.is_some_and(|n| adapter.friendly_name.eq_ignore_ascii_case(n)),
            |luid| luid == adapter.luid,
        );
        if is_ours && !baseline_luids.contains(&adapter.luid) {
            lingering_luids.insert(adapter.luid);
            let verified = baseline.tun_guid.is_some()
                && adapter.guid == baseline.tun_guid
                && repair::owned_adapter_luid(
                    baseline,
                    current_adapters,
                    session_adapter_name,
                    session_adapter_luid,
                ) == Some(adapter.luid);
            residuals.push(RecoveryItem {
                category: "adapter".to_string(),
                identifier: adapter.friendly_name.clone(),
                description: format!("虚拟网卡「{}」在断开后仍未移除", adapter.friendly_name),
                owned_by_session: verified,
                modified_externally: !verified,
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
            let verified = baseline.tun_routes.contains(route);
            let family = if route.is_ipv6 { "IPv6" } else { "IPv4" };
            residuals.push(RecoveryItem {
                category: "route".to_string(),
                identifier: format!(
                    "luid:{}:{}",
                    route.interface_luid,
                    family.to_ascii_lowercase()
                ),
                description: format!("存在指向已关闭虚拟网卡的 {family} 网络路由残留"),
                owned_by_session: verified,
                modified_externally: !verified,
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
            if base_adapter.guid.is_some() && base_adapter.guid != cur_adapter.guid {
                continue;
            }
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
                let verified = baseline
                    .observed_dns
                    .get(luid)
                    .is_some_and(|v| v.contains(dns));
                residuals.push(RecoveryItem {
                    category: "dns".to_string(),
                    identifier: format!("{}:{dns}", cur_adapter.friendly_name),
                    description: format!(
                        "网卡「{}」的 DNS 仍停留在代理地址（{dns}），建议检查网络设置",
                        cur_adapter.friendly_name
                    ),
                    owned_by_session: verified,
                    modified_externally: !verified,
                });
            }
        }
    }

    // 4. Check for NRPT DNS policy rules created during our session.
    for subkey in find_owned_nrpt_subkeys(baseline, current_nrpt, session_tun_dns) {
        let verified = baseline.tun_policies.get(&subkey) == current_nrpt.get(&subkey);
        residuals.push(RecoveryItem {
            category: "dns".to_string(),
            identifier: format!("nrpt:{subkey}"),
            description: "检测到残留的系统代理 DNS 解析策略".to_string(),
            owned_by_session: verified,
            modified_externally: !verified,
        });
    }

    if baseline.adapters.is_empty() {
        for item in &mut residuals {
            item.owned_by_session = false;
            item.modified_externally = true;
        }
    }
    residuals
}

fn list_adapters() -> Result<BTreeMap<u64, AdapterSnapshot>, AppError> {
    unsafe {
        let flags = GAA_FLAG_INCLUDE_GATEWAYS | GAA_FLAG_INCLUDE_PREFIX;
        let mut size = 32 * 1024u32;
        // IP_ADAPTER_ADDRESSES_LH contains 64-bit fields and pointers.
        let mut buf = vec![0u64; (size as usize).div_ceil(8)];

        for attempt in 0..3 {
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
            if ret == ERROR_BUFFER_OVERFLOW.0 && attempt < 2 {
                buf.resize((size as usize).div_ceil(8), 0);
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
                    dhcp_enabled: a.Anonymous2.Flags & 0x4 != 0,
                    guid: repair::interface_guid(luid),
                    ..Default::default()
                },
            );
            cur = a.Next;
        }
        Ok(out)
    }
}

fn list_all_routes() -> Result<Vec<RouteEntry>, AppError> {
    let mut routes = list_routes_for_family(AF_INET, None)?;
    routes.extend(list_routes_for_family(AF_INET6, None)?);
    Ok(routes)
}

fn list_routes_for_luid(
    family: ADDRESS_FAMILY,
    target_luid: u64,
) -> Result<Vec<RouteEntry>, AppError> {
    list_routes_for_family(family, Some(target_luid))
}

pub(super) fn route_entry_from_row(row: &MIB_IPFORWARD_ROW2, is_ipv6: bool) -> RouteEntry {
    let (destination, next_hop) = unsafe {
        if is_ipv6 {
            let dst = Ipv6Addr::from(row.DestinationPrefix.Prefix.Ipv6.sin6_addr.u.Byte);
            let hop = Ipv6Addr::from(row.NextHop.Ipv6.sin6_addr.u.Byte);
            (dst.to_string(), hop.to_string())
        } else {
            let dst = Ipv4Addr::from(u32::from_be(
                row.DestinationPrefix.Prefix.Ipv4.sin_addr.S_un.S_addr,
            ));
            let hop = Ipv4Addr::from(u32::from_be(row.NextHop.Ipv4.sin_addr.S_un.S_addr));
            (dst.to_string(), hop.to_string())
        }
    };
    RouteEntry {
        protocol: Some(row.Protocol.0),
        interface_luid: unsafe { row.InterfaceLuid.Value },
        destination,
        prefix_length: row.DestinationPrefix.PrefixLength,
        next_hop,
        metric: row.Metric,
        is_ipv6,
    }
}

pub(super) fn list_raw_route_rows(
    family: ADDRESS_FAMILY,
) -> Result<Vec<MIB_IPFORWARD_ROW2>, AppError> {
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
        let out = rows.to_vec();
        FreeMibTable(table_ptr.cast());
        Ok(out)
    }
}

fn list_routes_for_family(
    family: ADDRESS_FAMILY,
    filter_luid: Option<u64>,
) -> Result<Vec<RouteEntry>, AppError> {
    let is_ipv6 = family == AF_INET6;
    Ok(list_raw_route_rows(family)?
        .iter()
        .filter(|row| filter_luid.is_none_or(|target| target == unsafe { row.InterfaceLuid.Value }))
        .map(|row| route_entry_from_row(row, is_ipv6))
        .collect())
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
    let status =
        unsafe { RegOpenKeyExW(parent, PCWSTR(sub_w.as_ptr()), Some(0), KEY_READ, &mut key) };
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
    fn requires_all_expected_dns_and_rejects_substitution() {
        let expected = vec!["172.19.0.2".into(), "fd00::2".into()];
        assert!(dns_matches(&expected, &expected));
        assert!(!dns_matches(&expected[..1], &expected));
        assert!(!dns_matches(&["1.1.1.1".into()], &expected));
        assert!(dns_matches(&[], &[]));
        assert!(address_in_prefix("172.19.0.2", "172.19.0.0/30"));
        assert!(!address_in_prefix("1.1.1.1", "172.19.0.0/30"));
    }

    #[test]
    fn legacy_ledger_cannot_authorize_repairs() {
        let baseline = NetworkBaseline::default();
        assert!(repair_owned_network_residuals(&baseline, Some("Tun"), Some(3), &[]).is_err());
        let adapter = AdapterSnapshot {
            luid: 3,
            friendly_name: "Tun".into(),
            ..Default::default()
        };
        let items = evaluate_network_restoration(
            &baseline,
            &BTreeMap::from([(3, adapter)]),
            &[],
            &BTreeMap::new(),
            Some("Tun"),
            Some(3),
            &[],
        );
        assert_eq!(items.len(), 1);
        assert!(!items[0].owned_by_session);
    }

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
            protocol: None,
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
        let mut host = mk("192.0.2.4", 32, false);
        host.protocol = Some(windows::Win32::Networking::WinSock::MIB_IPPROTO_NETMGMT.0);
        assert!(!is_auto_generated_local_route(&host, &local));
        host.protocol = Some(windows::Win32::Networking::WinSock::MIB_IPPROTO_LOCAL.0);
        assert!(is_auto_generated_local_route(&host, &local));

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
        assert!(!routes_ready(&custom, true, false, false));
        assert!(routes_ready(&full_split, true, true, false));
    }

    #[test]
    fn dns_repair_preserves_external_servers_and_removes_only_session_injection() {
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
                unicast_prefixes: vec![],
                dhcp_enabled: true,
                ..Default::default()
            },
        );
        let session_dns = vec!["172.19.0.2".to_owned()];
        let current = base.adapters[&10].clone();
        assert_eq!(
            dns_servers_after_repair(
                &current,
                &["172.19.0.2".to_owned(), "10.0.0.1".to_owned()],
                &session_dns
            ),
            vec!["10.0.0.1"]
        );
        assert_eq!(
            dns_servers_after_repair(&current, &session_dns, &session_dns),
            vec!["192.168.1.1"]
        );
        assert_eq!(
            dns_servers_after_repair(
                &current,
                &[
                    "192.168.1.1".to_owned(),
                    "10.0.0.1".to_owned(),
                    "172.19.0.2".to_owned()
                ],
                &session_dns
            ),
            vec!["192.168.1.1", "10.0.0.1"]
        );
    }

    #[test]
    fn adapter_ownership_requires_a_new_session_adapter() {
        let mut baseline = NetworkBaseline::default();
        baseline.adapters.insert(
            10,
            AdapterSnapshot {
                friendly_name: "Wi-Fi".into(),
                description: "Intel Wi-Fi".into(),
                if_type: 71,
                luid: 10,
                oper_up: true,
                dns_servers: vec![],
                unicast_prefixes: vec![],
                dhcp_enabled: true,
                ..Default::default()
            },
        );
        let session = AdapterSnapshot {
            friendly_name: "ChengliuTun".into(),
            description: "Wintun".into(),
            if_type: 53,
            luid: 99,
            oper_up: true,
            dns_servers: vec![],
            unicast_prefixes: vec![],
            dhcp_enabled: false,
            ..Default::default()
        };
        let current = BTreeMap::from([(99, session.clone())]);
        assert_eq!(
            owned_adapter_luid(&baseline, &current, Some("ChengliuTun"), None),
            Some(99)
        );
        assert_eq!(
            owned_adapter_luid(&baseline, &BTreeMap::new(), Some("ChengliuTun"), None),
            None
        );
        assert_eq!(
            owned_adapter_luid(&baseline, &BTreeMap::new(), Some("ChengliuTun"), Some(99)),
            None
        );
        assert_eq!(
            owned_adapter_luid(&baseline, &current, Some("OtherTun"), None),
            None
        );
        let physical = AdapterSnapshot {
            description: "Intel Ethernet".into(),
            if_type: 6,
            ..session.clone()
        };
        assert_eq!(
            owned_adapter_luid(
                &baseline,
                &BTreeMap::from([(99, physical)]),
                Some("ChengliuTun"),
                None
            ),
            None
        );
        baseline.tun_guid = Some("different".into());
        assert_eq!(
            owned_adapter_luid(&baseline, &current, Some("ChengliuTun"), Some(99)),
            None
        );
        baseline.adapters.insert(99, session);
        assert_eq!(
            owned_adapter_luid(&baseline, &current, Some("ChengliuTun"), Some(99)),
            None
        );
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
                dhcp_enabled: true,
                ..Default::default()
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
                protocol: None,
                interface_luid: 99,
                destination: "0.0.0.0".into(),
                prefix_length: 1,
                next_hop: "0.0.0.0".into(),
                metric: 0,
                is_ipv6: false,
            },
            RouteEntry {
                protocol: None,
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
        assert!(items
            .iter()
            .any(|i| i.category == "route" && i.identifier == "luid:99:ipv4"));
        assert!(items
            .iter()
            .any(|i| i.category == "route" && i.identifier == "luid:99:ipv6"));
        assert!(items
            .iter()
            .any(|i| i.category == "dns" && i.identifier == "Wi-Fi:172.19.0.2"));
        assert!(items
            .iter()
            .any(|i| i.category == "dns" && i.identifier == "nrpt:sing-box-rule-1"));
    }

    #[test]
    fn tun_routes_preserved_ignores_metric_changes_but_detects_missing_routes() {
        let expected = vec![
            RouteEntry {
                protocol: Some(3),
                interface_luid: 99,
                destination: "0.0.0.0".into(),
                prefix_length: 1,
                next_hop: "0.0.0.0".into(),
                metric: 0,
                is_ipv6: false,
            },
            RouteEntry {
                protocol: Some(3),
                interface_luid: 99,
                destination: "128.0.0.0".into(),
                prefix_length: 1,
                next_hop: "0.0.0.0".into(),
                metric: 0,
                is_ipv6: false,
            },
        ];
        let mut adjusted = expected.clone();
        adjusted[0].metric = 25;
        adjusted[1].protocol = Some(2);
        assert!(tun_routes_preserved(&expected, &adjusted));

        adjusted.pop();
        assert!(!tun_routes_preserved(&expected, &adjusted));
    }

    #[test]
    fn physical_ipv6_default_route_detection_distinguishes_ipv4_only_dual_stack_and_tun() {
        let mut ipv4_only = NetworkBaseline::default();
        ipv4_only.adapters.insert(
            7,
            AdapterSnapshot {
                friendly_name: "以太网".into(),
                description: "Realtek PCIe GbE".into(),
                if_type: 6,
                luid: 7,
                oper_up: true,
                unicast_prefixes: vec!["192.168.1.0/24".into(), "fe80::/64".into()],
                ..Default::default()
            },
        );
        ipv4_only.default_routes.push(DefaultRouteSnapshot {
            interface_luid: 7,
            next_hop: "192.168.1.1".into(),
            metric: 5,
            prefix_length: 0,
            is_ipv6: false,
        });
        assert!(!ipv4_only.has_physical_ipv6_default_route(Some("singbox-tun")));

        // An IPv6 default route on a TUN/virtual adapter must NOT count as physical IPv6.
        let mut tun_only_v6 = ipv4_only.clone();
        tun_only_v6.adapters.insert(
            6,
            AdapterSnapshot {
                friendly_name: "singbox-tun".into(),
                description: "Wintun Userspace Tunnel".into(),
                if_type: IF_TYPE_PROP_VIRTUAL,
                luid: 6,
                oper_up: true,
                unicast_prefixes: vec!["172.19.0.0/30".into(), "fd00::/126".into()],
                ..Default::default()
            },
        );
        tun_only_v6.default_routes.push(DefaultRouteSnapshot {
            interface_luid: 6,
            next_hop: "fd00::2".into(),
            metric: 0,
            prefix_length: 0,
            is_ipv6: true,
        });
        assert!(!tun_only_v6.has_physical_ipv6_default_route(Some("singbox-tun")));

        // A physical adapter with a `::/0` RA but only link-local `fe80::/64` is not routable IPv6.
        let mut link_local_only = ipv4_only.clone();
        link_local_only.default_routes.push(DefaultRouteSnapshot {
            interface_luid: 7,
            next_hop: "fe80::1".into(),
            metric: 5,
            prefix_length: 0,
            is_ipv6: true,
        });
        assert!(!link_local_only.has_physical_ipv6_default_route(Some("singbox-tun")));

        // A physical adapter that is down does not count.
        let mut down_dual_stack = link_local_only.clone();
        down_dual_stack
            .adapters
            .get_mut(&7)
            .unwrap()
            .unicast_prefixes
            .push("240e:1234::/64".into());
        down_dual_stack.adapters.get_mut(&7).unwrap().oper_up = false;
        assert!(!down_dual_stack.has_physical_ipv6_default_route(Some("singbox-tun")));

        // Active dual-stack physical NIC with global IPv6 prefix + `::/0` enables TUN IPv6.
        let mut dual_stack = down_dual_stack;
        dual_stack.adapters.get_mut(&7).unwrap().oper_up = true;
        assert!(dual_stack.has_physical_ipv6_default_route(Some("singbox-tun")));

        // Split `/1` IPv6 routes (used by VPN overlays, never physical default routes) are ignored.
        let mut split_v6 = dual_stack;
        split_v6.default_routes.last_mut().unwrap().prefix_length = 1;
        assert!(!split_v6.has_physical_ipv6_default_route(Some("singbox-tun")));
    }

    #[test]
    fn host_local_route_excludes_collects_only_active_non_tun_private_subnets() {
        let mut base = NetworkBaseline::default();
        // Active Ethernet LAN + public IPv4 (must keep LAN, never exclude public /24).
        base.adapters.insert(
            7,
            AdapterSnapshot {
                friendly_name: "以太网".into(),
                description: "Realtek PCIe GbE".into(),
                if_type: 6,
                luid: 7,
                oper_up: true,
                unicast_prefixes: vec![
                    "192.168.1.0/24".into(),
                    "203.0.113.0/24".into(),
                    "fe80::/64".into(),
                    "240e:1234::/64".into(),
                    "fd12:3456:789a::/48".into(),
                ],
                ..Default::default()
            },
        );
        // Active VMware local adapter.
        base.adapters.insert(
            15,
            AdapterSnapshot {
                friendly_name: "VMnet8".into(),
                description: "VMware Virtual Ethernet".into(),
                if_type: 6,
                luid: 15,
                oper_up: true,
                unicast_prefixes: vec!["192.168.239.0/24".into()],
                ..Default::default()
            },
        );
        // Disconnected adapter must be ignored.
        base.adapters.insert(
            18,
            AdapterSnapshot {
                friendly_name: "Wi-Fi".into(),
                description: "Intel Wi-Fi".into(),
                if_type: 71,
                luid: 18,
                oper_up: false,
                unicast_prefixes: vec!["10.20.0.0/16".into()],
                ..Default::default()
            },
        );
        // TUN and loopback adapters must be ignored.
        base.adapters.insert(
            6,
            AdapterSnapshot {
                friendly_name: "singbox-tun".into(),
                description: "Wintun Userspace Tunnel".into(),
                if_type: IF_TYPE_PROP_VIRTUAL,
                luid: 6,
                oper_up: true,
                unicast_prefixes: vec!["172.19.0.0/30".into(), "fd00::/126".into()],
                ..Default::default()
            },
        );
        base.adapters.insert(
            1,
            AdapterSnapshot {
                friendly_name: "Loopback".into(),
                description: "Software Loopback".into(),
                if_type: IF_TYPE_SOFTWARE_LOOPBACK,
                luid: 1,
                oper_up: true,
                unicast_prefixes: vec!["127.0.0.0/8".into()],
                ..Default::default()
            },
        );

        assert_eq!(
            base.host_local_route_excludes(Some("singbox-tun"), false),
            vec!["192.168.1.0/24", "192.168.239.0/24"]
        );
        assert_eq!(
            base.host_local_route_excludes(Some("singbox-tun"), true),
            vec![
                "192.168.1.0/24",
                "192.168.239.0/24",
                "fd12:3456:789a::/48"
            ]
        );
    }

    #[test]
    fn flush_windows_dns_cache_is_safe_and_non_panicking() {
        flush_windows_dns_cache();
    }
}
