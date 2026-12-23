use super::*;
use std::path::PathBuf;
use windows::core::Owned;
use windows::Win32::Devices::DeviceAndDriverInstallation::{
    CM_Locate_DevNodeW, SetupDiCallClassInstaller, SetupDiCreateDeviceInfoList,
    SetupDiGetDeviceInstallParamsW, SetupDiOpenDevRegKey, SetupDiOpenDeviceInfoW,
    SetupDiSetClassInstallParamsW, SetupDiSetDeviceInstallParamsW, CM_LOCATE_DEVNODE_NORMAL,
    CR_NO_SUCH_DEVNODE, CR_SUCCESS, DICS_FLAG_GLOBAL, DIF_REMOVE, DIREG_DRV, DI_NEEDREBOOT,
    DI_NEEDRESTART, DI_QUIETINSTALL, DI_REMOVEDEVICE_GLOBAL, GUID_DEVCLASS_NET, HDEVINFO,
    SETUP_DI_DEVICE_INSTALL_FLAGS, SP_CLASSINSTALL_HEADER, SP_DEVINFO_DATA, SP_DEVINSTALL_PARAMS_W,
    SP_REMOVEDEVICE_PARAMS,
};

const NETWORK_ADAPTERS_ROOT: &str =
    r"SYSTEM\CurrentControlSet\Control\Network\{4D36E972-E325-11CE-BFC1-08002BE10318}";

pub(crate) fn dns_servers_after_repair(
    baseline: &AdapterSnapshot,
    current: &[String],
    session_tun_dns: &[String],
) -> Vec<String> {
    let injected: BTreeSet<&str> = current
        .iter()
        .map(String::as_str)
        .filter(|server| {
            session_tun_dns.iter().any(|item| item == server)
                && !baseline.dns_servers.iter().any(|item| item == server)
        })
        .collect();
    if injected.is_empty() {
        return current.to_vec();
    }
    if current
        .iter()
        .all(|server| injected.contains(server.as_str()))
    {
        return baseline.dns_servers.clone();
    }
    let mut repaired = Vec::new();
    for server in current {
        if !injected.contains(server.as_str()) && !repaired.contains(server) {
            repaired.push(server.clone());
        }
    }
    repaired
}

pub(crate) fn owned_adapter_luid(
    baseline: &NetworkBaseline,
    current: &BTreeMap<u64, AdapterSnapshot>,
    session_adapter_name: Option<&str>,
    session_adapter_luid: Option<u64>,
) -> Option<u64> {
    let name = session_adapter_name?;
    if let Some(luid) = session_adapter_luid {
        let adapter = current.get(&luid)?;
        if baseline.adapters.contains_key(&luid)
            || !adapter.friendly_name.eq_ignore_ascii_case(name)
            || !looks_like_tun_adapter(adapter)
            || baseline
                .tun_guid
                .as_ref()
                .is_some_and(|g| adapter.guid.as_ref() != Some(g))
        {
            return None;
        }
        return Some(luid);
    }
    if baseline
        .adapters
        .values()
        .any(|adapter| adapter.friendly_name.eq_ignore_ascii_case(name))
    {
        return None;
    }
    let mut candidates = current.values().filter(|adapter| {
        !baseline.adapters.contains_key(&adapter.luid)
            && adapter.friendly_name.eq_ignore_ascii_case(name)
            && looks_like_tun_adapter(adapter)
    });
    let adapter = candidates.next()?;
    if candidates.next().is_some() {
        return None;
    }
    Some(adapter.luid)
}

fn delete_owned_routes(
    baseline: &NetworkBaseline,
    current_adapters: &BTreeMap<u64, AdapterSnapshot>,
    luid: u64,
) -> Result<(), AppError> {
    if baseline.adapters.contains_key(&luid) {
        return Ok(());
    }
    let mut owned = Vec::new();
    for family in [AF_INET, AF_INET6] {
        let prefixes = current_adapters
            .get(&luid)
            .map(|adapter| adapter.unicast_prefixes.as_slice())
            .unwrap_or(&[]);
        for row in list_raw_route_rows(family)? {
            if unsafe { row.InterfaceLuid.Value } != luid {
                continue;
            }
            let route = route_entry_from_row(&row, family == AF_INET6);
            if is_auto_generated_local_route(&route, prefixes) {
                continue;
            }
            // An external route on the same interface must also block device removal.
            if !baseline.tun_routes.contains(&route) {
                return Err(AppError::new(
                    ErrorCode::RecoveryPending,
                    ErrorStage::Recovery,
                    "检测到会话之外的路由，已保留网卡",
                ));
            }
            owned.push(row);
        }
    }
    for row in owned {
        let status = unsafe { DeleteIpForwardEntry2(&row) };
        if status != ERROR_SUCCESS
            && status != ERROR_FILE_NOT_FOUND
            && status != windows::Win32::Foundation::ERROR_NOT_FOUND
        {
            return Err(AppError::new(
                ErrorCode::RecoveryPending,
                ErrorStage::Recovery,
                "删除会话虚拟网卡路由失败",
            ));
        }
    }
    Ok(())
}

fn read_connection_value(key: HKEY, name: &str) -> Option<String> {
    let name_w = to_wide_null(OsStr::new(name));
    let mut value_type = REG_VALUE_TYPE::default();
    let mut byte_len = 0u32;
    let first = unsafe {
        RegQueryValueExW(
            key,
            PCWSTR(name_w.as_ptr()),
            None,
            Some(&mut value_type),
            None,
            Some(&mut byte_len),
        )
    };
    if first != ERROR_SUCCESS
        || value_type != REG_SZ
        || !byte_len.is_multiple_of(2)
        || !(2..=32_768).contains(&byte_len)
    {
        return None;
    }
    let mut words = vec![0u16; byte_len as usize / 2];
    let second = unsafe {
        RegQueryValueExW(
            key,
            PCWSTR(name_w.as_ptr()),
            None,
            Some(&mut value_type),
            Some(words.as_mut_ptr().cast()),
            Some(&mut byte_len),
        )
    };
    if second != ERROR_SUCCESS || value_type != REG_SZ || !byte_len.is_multiple_of(2) {
        return None;
    }
    words.truncate(byte_len as usize / 2);
    let length = words
        .iter()
        .position(|word| *word == 0)
        .unwrap_or(words.len());
    Some(String::from_utf16_lossy(&words[..length]))
}

fn registry_guid(guid: windows::core::GUID) -> String {
    format!("{{{guid:?}}}")
}

pub(super) fn interface_guid(luid: u64) -> Option<String> {
    let mut guid = windows::core::GUID::default();
    let status = unsafe { ConvertInterfaceLuidToGuid(&NET_LUID_LH { Value: luid }, &mut guid) };
    (status == ERROR_SUCCESS).then(|| registry_guid(guid))
}

fn static_dns(guid: &str, ipv6: bool) -> Option<Vec<String>> {
    let service = if ipv6 { "Tcpip6" } else { "Tcpip" };
    let path = format!(r"SYSTEM\CurrentControlSet\Services\{service}\Parameters\Interfaces\{guid}");
    let wide = to_wide_null(OsStr::new(&path));
    let mut key = HKEY::default();
    let status = unsafe {
        RegOpenKeyExW(
            HKEY_LOCAL_MACHINE,
            PCWSTR(wide.as_ptr()),
            Some(0),
            KEY_READ,
            &mut key,
        )
    };
    if status != ERROR_SUCCESS {
        return None;
    }
    let name = to_wide_null(OsStr::new("NameServer"));
    let status = unsafe { RegQueryValueExW(key, PCWSTR(name.as_ptr()), None, None, None, None) };
    let raw = if status == ERROR_FILE_NOT_FOUND {
        Some(String::new())
    } else {
        read_connection_value(key, "NameServer")
    };
    unsafe {
        let _ = RegCloseKey(key);
    }
    raw?.split([',', ' ', ';'])
        .filter(|s| !s.is_empty())
        .map(|s| {
            let ip = s.parse::<IpAddr>().ok()?;
            (ip.is_ipv6() == ipv6).then(|| ip.to_string())
        })
        .collect()
}

pub(super) fn capture_dns_sources(adapter: &mut AdapterSnapshot) {
    if let Some(guid) = &adapter.guid {
        adapter.static_dns_v4 = static_dns(guid, false);
        adapter.static_dns_v6 = static_dns(guid, true);
    }
}

fn uninstall_owned_adapter(
    baseline: &NetworkBaseline,
    adapter: &AdapterSnapshot,
) -> Result<(), AppError> {
    let guid = interface_guid(adapter.luid)
        .filter(|g| {
            Some(g) == baseline.tun_guid.as_ref() && !baseline.adapters.contains_key(&adapter.luid)
        })
        .ok_or_else(|| {
            AppError::new(
                ErrorCode::RecoveryPending,
                ErrorStage::Recovery,
                "无法核实会话网卡的接口 GUID",
            )
        })?;
    let connection_path = format!(r"{NETWORK_ADAPTERS_ROOT}\{guid}\Connection");
    let connection_w = to_wide_null(OsStr::new(&connection_path));
    let mut connection = HKEY::default();
    let open_status = unsafe {
        RegOpenKeyExW(
            HKEY_LOCAL_MACHINE,
            PCWSTR(connection_w.as_ptr()),
            Some(0),
            KEY_READ,
            &mut connection,
        )
    };
    if open_status != ERROR_SUCCESS {
        return Err(AppError::new(
            ErrorCode::RecoveryPending,
            ErrorStage::Recovery,
            "无法核实会话网卡的设备实例归属",
        ));
    }
    let pnp_id = read_connection_value(connection, "PnpInstanceID");
    let registered_name = read_connection_value(connection, "Name");
    unsafe {
        let _ = RegCloseKey(connection);
    }
    let Some(pnp_id) = pnp_id.filter(|pnp| {
        !pnp.is_empty()
            && registered_name
                .as_deref()
                .is_some_and(|name| name.eq_ignore_ascii_case(&adapter.friendly_name))
    }) else {
        return Err(AppError::new(
            ErrorCode::RecoveryPending,
            ErrorStage::Recovery,
            "会话网卡的设备实例标识不匹配，未执行卸载",
        ));
    };

    let mut pnp_wide = to_wide_null(OsStr::new(&pnp_id));
    let mut dev_node = 0u32;
    let locate = unsafe {
        CM_Locate_DevNodeW(
            &mut dev_node,
            PWSTR(pnp_wide.as_mut_ptr()),
            CM_LOCATE_DEVNODE_NORMAL,
        )
    };
    if locate == CR_NO_SUCH_DEVNODE {
        return Ok(());
    }
    if locate != CR_SUCCESS {
        return Err(AppError::new(
            ErrorCode::RecoveryPending,
            ErrorStage::Recovery,
            "无法定位会话网卡设备实例",
        ));
    }
    // Constrain SetupAPI to the network class and cross-check the reverse mapping
    // from the driver's software key before requesting removal of this one device.
    let lookup_failed = |_| removal_pending("无法核实会话网卡的驱动信息，未执行卸载");
    let set = unsafe {
        Owned::new(
            SetupDiCreateDeviceInfoList(Some(&GUID_DEVCLASS_NET), None).map_err(lookup_failed)?,
        )
    };
    let mut device = SP_DEVINFO_DATA {
        cbSize: size_of::<SP_DEVINFO_DATA>() as u32,
        ..Default::default()
    };
    unsafe {
        SetupDiOpenDeviceInfoW(*set, PCWSTR(pnp_wide.as_ptr()), None, 0, Some(&mut device))
            .map_err(lookup_failed)?;
    }
    let driver_guid = unsafe {
        let key = Owned::new(
            SetupDiOpenDevRegKey(*set, &device, DICS_FLAG_GLOBAL.0, 0, DIREG_DRV, KEY_READ.0)
                .map_err(lookup_failed)?,
        );
        read_connection_value(*key, "NetCfgInstanceId")
    };
    remove_verified_device(&device, dev_node, &guid, driver_guid.as_deref(), || {
        request_device_removal(*set, &device)
    })
}

fn removal_pending(message: &str) -> AppError {
    AppError::new(ErrorCode::RecoveryPending, ErrorStage::Recovery, message)
}

fn remove_verified_device(
    device: &SP_DEVINFO_DATA,
    expected_node: u32,
    expected_guid: &str,
    driver_guid: Option<&str>,
    remove: impl FnOnce() -> windows::core::Result<SETUP_DI_DEVICE_INSTALL_FLAGS>,
) -> Result<(), AppError> {
    let class_guid = unsafe { std::ptr::addr_of!(device.ClassGuid).read_unaligned() };
    if class_guid != GUID_DEVCLASS_NET
        || device.DevInst != expected_node
        || !driver_guid.is_some_and(|id| id.eq_ignore_ascii_case(expected_guid))
    {
        return Err(removal_pending("会话网卡的驱动标识不匹配，未执行卸载"));
    }
    let flags =
        remove().map_err(|_| removal_pending("Windows 未能完成会话网卡卸载，请重新核查"))?;
    if flags.contains(DI_NEEDREBOOT) || flags.contains(DI_NEEDRESTART) {
        return Err(removal_pending("请重启 Windows 后重新核查会话网卡卸载状态"));
    }
    Ok(())
}

// DIF_REMOVE lets the network class installer prepare for removal. Do not
// force-delete a devnode, uninstall the driver package or remove a subtree.
fn request_device_removal(
    set: HDEVINFO,
    device: &SP_DEVINFO_DATA,
) -> windows::core::Result<SETUP_DI_DEVICE_INSTALL_FLAGS> {
    let mut params = SP_DEVINSTALL_PARAMS_W {
        cbSize: size_of::<SP_DEVINSTALL_PARAMS_W>() as u32,
        ..Default::default()
    };
    let request = SP_REMOVEDEVICE_PARAMS {
        ClassInstallHeader: SP_CLASSINSTALL_HEADER {
            cbSize: size_of::<SP_CLASSINSTALL_HEADER>() as u32,
            InstallFunction: DIF_REMOVE,
        },
        Scope: DI_REMOVEDEVICE_GLOBAL,
        HwProfile: 0,
    };
    unsafe {
        SetupDiGetDeviceInstallParamsW(set, Some(device), &mut params)?;
        let mut install_flags = std::ptr::addr_of!(params.Flags).read_unaligned();
        install_flags |= DI_QUIETINSTALL;
        std::ptr::addr_of_mut!(params.Flags).write_unaligned(install_flags);
        SetupDiSetDeviceInstallParamsW(set, Some(device), &params)?;
        SetupDiSetClassInstallParamsW(
            set,
            Some(device),
            Some(&request.ClassInstallHeader),
            size_of::<SP_REMOVEDEVICE_PARAMS>() as u32,
        )?;
        SetupDiCallClassInstaller(DIF_REMOVE, set, Some(device))?;
        SetupDiGetDeviceInstallParamsW(set, Some(device), &mut params)?;
    }
    Ok(params.Flags)
}

fn dns_commands(family: &str, adapter: &str, servers: &[String]) -> Vec<Vec<String>> {
    let command = |op: &str| {
        vec![
            "interface".into(),
            family.into(),
            op.into(),
            "dnsservers".into(),
            format!("name={adapter}"),
        ]
    };
    let mut first = command("set");
    let Some(primary) = servers.first() else {
        first.push("source=dhcp".into());
        return vec![first];
    };
    first.extend([
        "source=static".into(),
        format!("address={primary}"),
        "validate=no".into(),
    ]);
    let mut commands = vec![first];
    for (i, server) in servers.iter().enumerate().skip(1) {
        let mut add = command("add");
        add.extend([
            format!("address={server}"),
            format!("index={}", i + 1),
            "validate=no".into(),
        ]);
        commands.push(add);
    }
    commands
}

fn run_netsh_dns(args: &[String], deadline: Instant) -> Result<(), AppError> {
    use std::os::windows::ffi::OsStringExt;
    use windows::Win32::System::SystemInformation::GetSystemDirectoryW;
    let mut buf = [0u16; 32768];
    let n = unsafe { GetSystemDirectoryW(Some(&mut buf)) } as usize;
    if n == 0 || n >= buf.len() || Instant::now() >= deadline {
        return Err(AppError::new(
            ErrorCode::RecoveryPending,
            ErrorStage::Recovery,
            "无法在时限内定位 Windows DNS 修复工具",
        ));
    }
    let executable = PathBuf::from(std::ffi::OsString::from_wide(&buf[..n])).join("netsh.exe");
    reject_reparse_points(&executable).map_err(|_| {
        AppError::new(
            ErrorCode::RecoveryPending,
            ErrorStage::Recovery,
            "无法核实 Windows DNS 修复工具路径",
        )
    })?;
    let mut command = Command::new(executable);
    command.args(args);
    let mut child = command
        .creation_flags(0x0800_0000)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| {
            AppError::new(
                ErrorCode::RecoveryPending,
                ErrorStage::Recovery,
                "无法启动 Windows DNS 修复工具",
            )
        })?;
    loop {
        if let Some(status) = child.try_wait().map_err(|_| {
            AppError::new(
                ErrorCode::RecoveryPending,
                ErrorStage::Recovery,
                "无法读取 Windows DNS 修复结果",
            )
        })? {
            if status.success() {
                return Ok(());
            }
            return Err(AppError::new(
                ErrorCode::RecoveryPending,
                ErrorStage::Recovery,
                "Windows DNS 修复工具未能恢复会话 DNS",
            ));
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            return Err(AppError::new(
                ErrorCode::RecoveryPending,
                ErrorStage::Recovery,
                "Windows DNS 修复工具执行超时",
            ));
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

fn dns_target(
    base: &AdapterSnapshot,
    current: &[String],
    injected: &[String],
    ipv6: bool,
) -> Option<Vec<String>> {
    let family = |s: &&String| s.parse::<IpAddr>().is_ok_and(|ip| ip.is_ipv6() == ipv6);
    let now: Vec<_> = current.iter().filter(family).cloned().collect();
    let targets: Vec<_> = injected.iter().filter(family).cloned().collect();
    let mut original = base.clone();
    original.dns_servers.retain(|s| family(&s));
    if !now
        .iter()
        .any(|s| targets.contains(s) && !original.dns_servers.contains(s))
    {
        return None;
    }
    let saved = if ipv6 {
        &base.static_dns_v6
    } else {
        &base.static_dns_v4
    };
    let saved = saved.as_ref()?;
    let repaired = dns_servers_after_repair(&original, &now, &targets);
    // Do not turn dynamic lease addresses into a permanent static list.
    if repaired == original.dns_servers {
        Some(saved.clone())
    } else {
        Some(repaired)
    }
}

fn restore_session_dns(
    baseline: &NetworkBaseline,
    current_adapters: &BTreeMap<u64, AdapterSnapshot>,
    session_tun_dns: &[String],
) -> Result<(), AppError> {
    let deadline = Instant::now() + Duration::from_secs(10);
    for (luid, base) in &baseline.adapters {
        let Some(observed) = baseline.observed_dns.get(luid) else {
            continue;
        };
        let injected: Vec<_> = observed
            .iter()
            .filter(|s| session_tun_dns.contains(s))
            .cloned()
            .collect();
        let Some(current) = current_adapters.get(luid) else {
            continue;
        };
        let Some(guid) = base
            .guid
            .as_ref()
            .filter(|g| Some(*g) == current.guid.as_ref())
        else {
            continue;
        };
        for (ipv6, family) in [(false, "ipv4"), (true, "ipv6")] {
            let Some(target) = dns_target(base, &current.dns_servers, &injected, ipv6) else {
                continue;
            };
            // Do not overwrite DHCP, policy DNS or an edit made after the snapshot.
            let Some(active) = static_dns(guid, ipv6) else {
                continue;
            };
            let family_dns: Vec<_> = current
                .dns_servers
                .iter()
                .filter(|s| s.parse::<IpAddr>().is_ok_and(|ip| ip.is_ipv6() == ipv6))
                .cloned()
                .collect();
            if active != family_dns || active.is_empty() {
                continue;
            }
            for args in dns_commands(family, &current.friendly_name, &target) {
                run_netsh_dns(&args, deadline)?;
            }
        }
    }
    Ok(())
}

pub fn repair_owned_network_residuals(
    baseline: &NetworkBaseline,
    session_adapter_name: Option<&str>,
    session_adapter_luid: Option<u64>,
    session_tun_dns: &[String],
) -> Result<(), AppError> {
    if baseline.adapters.is_empty() {
        return Err(AppError::new(
            ErrorCode::RecoveryPending,
            ErrorStage::Recovery,
            "缺少网络基线，仅核查残留，不自动修改网络",
        ));
    }
    if baseline.tun_guid.is_none() {
        return Ok(());
    }
    let current_adapters = list_adapters()?;
    let adapter = session_adapter_luid.and_then(|luid| {
        owned_adapter_luid(
            baseline,
            &current_adapters,
            session_adapter_name,
            Some(luid),
        )
        .and_then(|id| current_adapters.get(&id))
        .filter(|a| a.guid.is_some() && a.guid == baseline.tun_guid)
    });
    if let Some(adapter) = adapter {
        delete_owned_routes(baseline, &current_adapters, adapter.luid)?;
    }
    restore_session_dns(baseline, &current_adapters, session_tun_dns)?;
    cleanup_owned_nrpt_residuals(baseline, session_tun_dns);
    if let Some(adapter) = adapter {
        uninstall_owned_adapter(baseline, adapter)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mismatched_or_unknown_driver_never_reaches_device_removal() {
        let device = SP_DEVINFO_DATA {
            ClassGuid: GUID_DEVCLASS_NET,
            DevInst: 17,
            ..Default::default()
        };
        let wrong_class = SP_DEVINFO_DATA {
            ClassGuid: windows::core::GUID::default(),
            ..device
        };
        for (info, node, guid) in [
            (&device, 17, None),
            (&device, 17, Some("{other}")),
            (&device, 18, Some("{abc}")),
            (&wrong_class, 17, Some("{abc}")),
        ] {
            let err = remove_verified_device(info, node, "{abc}", guid, || panic!("not owned"))
                .unwrap_err();
            assert_eq!(err.code, ErrorCode::RecoveryPending);
        }
    }

    #[test]
    fn removal_errors_and_restart_requests_remain_pending() {
        let device = SP_DEVINFO_DATA {
            ClassGuid: GUID_DEVCLASS_NET,
            DevInst: 17,
            ..Default::default()
        };
        let remove =
            |result| remove_verified_device(&device, 17, "{ABC}", Some("{abc}"), || result);
        assert!(remove(Ok(DI_QUIETINSTALL)).is_ok());
        for result in [
            Ok(DI_QUIETINSTALL | DI_NEEDREBOOT),
            Ok(DI_NEEDRESTART),
            Err(windows::core::Error::from(
                windows::Win32::Foundation::E_ACCESSDENIED,
            )),
        ] {
            assert_eq!(remove(result).unwrap_err().code, ErrorCode::RecoveryPending);
        }
    }

    #[test]
    fn registry_interface_keys_require_braces() {
        assert_eq!(
            registry_guid(windows::core::GUID::default()),
            "{00000000-0000-0000-0000-000000000000}"
        );
    }

    #[test]
    fn restores_dns_source_independently_for_each_family() {
        let mut base = AdapterSnapshot {
            dns_servers: vec!["192.168.1.1".into(), "2001:db8::1".into()],
            static_dns_v4: Some(vec![]),
            static_dns_v6: Some(vec!["2001:db8::1".into()]),
            ..Default::default()
        };
        let injected = vec!["172.19.0.2".into(), "fd00::2".into()];
        assert_eq!(dns_target(&base, &injected, &injected, false), Some(vec![]));
        assert_eq!(
            dns_target(&base, &injected, &injected, true),
            base.static_dns_v6
        );
        let current = vec!["172.19.0.2".into(), "8.8.8.8".into()];
        assert_eq!(
            dns_target(&base, &current, &injected, false),
            Some(vec!["8.8.8.8".into()])
        );
        assert_eq!(dns_target(&base, &current, &injected, true), None);
        base.static_dns_v4 = None;
        assert_eq!(dns_target(&base, &current, &injected, false), None);
    }

    #[test]
    fn netsh_uses_one_address_per_command_and_explicit_order() {
        let commands = dns_commands("ipv4", "Wi-Fi 2", &["1.1.1.1".into(), "8.8.8.8".into()]);
        assert_eq!(commands.len(), 2);
        assert_eq!(
            commands[0],
            [
                "interface",
                "ipv4",
                "set",
                "dnsservers",
                "name=Wi-Fi 2",
                "source=static",
                "address=1.1.1.1",
                "validate=no"
            ]
        );
        assert_eq!(
            commands[1],
            [
                "interface",
                "ipv4",
                "add",
                "dnsservers",
                "name=Wi-Fi 2",
                "address=8.8.8.8",
                "index=2",
                "validate=no"
            ]
        );
        assert_eq!(
            dns_commands("ipv6", "WLAN", &[])[0].last().unwrap(),
            "source=dhcp"
        );
    }
}
