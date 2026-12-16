use chengliu_contract::{AppError, ErrorCode, ErrorStage, RecoveryItem};
use std::collections::{BTreeMap, BTreeSet};
use std::net::Ipv4Addr;
use windows::Win32::Foundation::{ERROR_BUFFER_OVERFLOW, ERROR_INSUFFICIENT_BUFFER, NO_ERROR};
use windows::Win32::NetworkManagement::IpHelper::{
    FreeMibTable, GetAdaptersAddresses, GetExtendedTcpTable, GetIpForwardTable2,
    GAA_FLAG_INCLUDE_GATEWAYS, GAA_FLAG_INCLUDE_PREFIX, IP_ADAPTER_ADDRESSES_LH,
    MIB_IPFORWARD_TABLE2, MIB_TCPTABLE_OWNER_PID, TCP_TABLE_OWNER_PID_LISTENER,
};
use windows::Win32::NetworkManagement::Ndis::IfOperStatusUp;
use windows::Win32::Networking::WinSock::{AF_INET, AF_UNSPEC, SOCKADDR_IN};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AdapterSnapshot {
    pub friendly_name: String,
    pub luid: u64,
    pub oper_up: bool,
    pub dns_servers: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DefaultRouteSnapshot {
    pub interface_luid: u64,
    pub next_hop: String,
    pub metric: u32,
}

#[derive(Debug, Clone, Default)]
pub struct NetworkBaseline {
    pub adapters: BTreeMap<u64, AdapterSnapshot>,
    pub default_routes: Vec<DefaultRouteSnapshot>,
}

#[derive(Debug, Clone)]
pub struct TunReadiness {
    pub adapter_present: bool,
    pub adapter_up: bool,
    pub adapter_luid: Option<u64>,
    pub route_present: bool,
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

/// Capture current Windows network adapters, DNS servers, and IPv4 default routes.
pub fn capture_network_baseline() -> Result<NetworkBaseline, AppError> {
    let adapters = list_adapters()?;
    let default_routes = list_ipv4_default_routes()?;
    Ok(NetworkBaseline {
        adapters,
        default_routes,
    })
}

/// Check whether the target TUN adapter is up and has an active IPv4 route.
pub fn check_tun_ready(
    expected_name: Option<&str>,
    baseline: &NetworkBaseline,
) -> Result<TunReadiness, AppError> {
    let current_adapters = list_adapters()?;
    let mut matched: Option<&AdapterSnapshot> = None;

    if let Some(name) = expected_name {
        matched = current_adapters
            .values()
            .find(|a| a.friendly_name.eq_ignore_ascii_case(name));
    }
    // Fallback: detect any newly appeared adapter not in baseline.
    if matched.is_none() {
        matched = current_adapters
            .values()
            .find(|a| !baseline.adapters.contains_key(&a.luid));
    }

    let Some(adapter) = matched else {
        return Ok(TunReadiness {
            adapter_present: false,
            adapter_up: false,
            adapter_luid: None,
            route_present: false,
        });
    };

    let routes = list_ipv4_routes_for_luid(adapter.luid)?;
    Ok(TunReadiness {
        adapter_present: true,
        adapter_up: adapter.oper_up,
        adapter_luid: Some(adapter.luid),
        route_present: !routes.is_empty(),
    })
}

/// Verify after disconnect that session-created TUN adapters and routes are gone,
/// without overwriting unrelated external network changes (e.g. Wi-Fi switch).
pub fn verify_network_restored(
    baseline: &NetworkBaseline,
    session_adapter_name: Option<&str>,
    session_adapter_luid: Option<u64>,
) -> Result<Vec<RecoveryItem>, AppError> {
    let mut residuals = Vec::new();
    let current_adapters = list_adapters()?;
    let current_routes = list_ipv4_default_routes()?;

    // 1. Check whether our session TUN adapter is still lingering.
    for adapter in current_adapters.values() {
        let is_ours = session_adapter_luid == Some(adapter.luid)
            || session_adapter_name
                .map(|n| adapter.friendly_name.eq_ignore_ascii_case(n))
                .unwrap_or(false);
        if is_ours && !baseline.adapters.contains_key(&adapter.luid) {
            residuals.push(RecoveryItem {
                category: "adapter".to_string(),
                identifier: adapter.friendly_name.clone(),
                description: format!("虚拟网卡「{}」在断开后仍然存在", adapter.friendly_name),
                owned_by_session: true,
                modified_externally: false,
            });
        }
    }

    // 2. Check whether any default route still points to our session TUN LUID.
    let baseline_luids: BTreeSet<u64> = baseline.adapters.keys().copied().collect();
    for route in &current_routes {
        let is_our_luid = session_adapter_luid == Some(route.interface_luid)
            || (!baseline_luids.contains(&route.interface_luid)
                && current_adapters
                    .get(&route.interface_luid)
                    .map(|a| {
                        session_adapter_name
                            .map(|n| a.friendly_name.eq_ignore_ascii_case(n))
                            .unwrap_or(false)
                    })
                    .unwrap_or(false));
        if is_our_luid {
            residuals.push(RecoveryItem {
                category: "route".to_string(),
                identifier: format!("luid:{}", route.interface_luid),
                description: "检测到指向已停止虚拟网卡的默认路由残留".to_string(),
                owned_by_session: true,
                modified_externally: false,
            });
        }
    }

    Ok(residuals)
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
            let friendly_name = a.FriendlyName.to_string().unwrap_or_else(|_| String::new());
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
                    }
                }
                dns_ptr = d.Next;
            }

            out.insert(
                luid,
                AdapterSnapshot {
                    friendly_name,
                    luid,
                    oper_up,
                    dns_servers,
                },
            );
            cur = a.Next;
        }
        Ok(out)
    }
}

fn list_ipv4_default_routes() -> Result<Vec<DefaultRouteSnapshot>, AppError> {
    unsafe {
        let mut table_ptr: *mut MIB_IPFORWARD_TABLE2 = std::ptr::null_mut();
        let ret = GetIpForwardTable2(AF_INET, &mut table_ptr);
        if ret != NO_ERROR || table_ptr.is_null() {
            return Err(AppError::new(
                ErrorCode::Internal,
                ErrorStage::Recovery,
                "无法读取系统 IPv4 路由表",
            ));
        }

        let table = &*table_ptr;
        let rows = std::slice::from_raw_parts(table.Table.as_ptr(), table.NumEntries as usize);
        let mut out = Vec::new();
        for row in rows {
            if row.DestinationPrefix.PrefixLength == 0 {
                let next_hop_ip =
                    Ipv4Addr::from(u32::from_be(row.NextHop.Ipv4.sin_addr.S_un.S_addr));
                out.push(DefaultRouteSnapshot {
                    interface_luid: row.InterfaceLuid.Value,
                    next_hop: next_hop_ip.to_string(),
                    metric: row.Metric,
                });
            }
        }
        FreeMibTable(table_ptr.cast());
        Ok(out)
    }
}

fn list_ipv4_routes_for_luid(target_luid: u64) -> Result<Vec<u8>, AppError> {
    unsafe {
        let mut table_ptr: *mut MIB_IPFORWARD_TABLE2 = std::ptr::null_mut();
        let ret = GetIpForwardTable2(AF_INET, &mut table_ptr);
        if ret != NO_ERROR || table_ptr.is_null() {
            return Err(AppError::new(
                ErrorCode::Internal,
                ErrorStage::Readiness,
                "无法读取 TUN IPv4 路由表",
            ));
        }
        let table = &*table_ptr;
        let rows = std::slice::from_raw_parts(table.Table.as_ptr(), table.NumEntries as usize);
        let mut prefixes = Vec::new();
        for row in rows {
            if row.InterfaceLuid.Value == target_luid {
                prefixes.push(row.DestinationPrefix.PrefixLength);
            }
        }
        FreeMibTable(table_ptr.cast());
        Ok(prefixes)
    }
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
}
