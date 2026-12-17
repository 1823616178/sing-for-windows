use crate::win_sec::to_wide_null;
use chengliu_contract::{AppError, ErrorCode, ErrorStage, RecoveryItem};
use serde::{Deserialize, Serialize};
use std::ffi::OsStr;
use windows::core::PCWSTR;
use windows::Win32::Foundation::{ERROR_FILE_NOT_FOUND, ERROR_SUCCESS};
use windows::Win32::Networking::WinInet::{
    InternetSetOptionW, INTERNET_OPTION_REFRESH, INTERNET_OPTION_SETTINGS_CHANGED,
};
use windows::Win32::System::Registry::{
    RegCloseKey, RegDeleteValueW, RegOpenKeyExW, RegQueryValueExW, RegSetValueExW, HKEY,
    HKEY_CURRENT_USER, KEY_READ, KEY_SET_VALUE, REG_DWORD, REG_SZ, REG_VALUE_TYPE,
};

const INTERNET_SETTINGS_SUBKEY: &str =
    r"Software\Microsoft\Windows\CurrentVersion\Internet Settings";

/// Default Windows bypass list matching Karing's LAN/loopback exclusions.
pub const DEFAULT_BYPASS_LIST: &str = "localhost;127.*;10.*;172.16.*;172.17.*;172.18.*;172.19.*;172.20.*;172.21.*;172.22.*;172.23.*;172.24.*;172.25.*;172.26.*;172.27.*;172.28.*;172.29.*;172.30.*;172.31.*;192.168.*;*.local;<local>";

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct SystemProxySnapshot {
    pub proxy_enable: u32,
    pub proxy_server: Option<String>,
    pub proxy_override: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppliedSystemProxy {
    pub proxy_server: String,
    pub baseline: SystemProxySnapshot,
    #[serde(default)]
    pub bypass_local: Option<bool>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RestoreOutcome {
    Restored,
    AlreadyDisabled,
    ModifiedExternally,
}

/// All writes are preceded by a durable snapshot. ProxyServer is the
/// ownership marker, so we set it first and restore it last.
pub(crate) struct SystemProxyManager<'a> {
    subkey: &'a str,
    notify: bool,
}

impl SystemProxyManager<'static> {
    pub(crate) fn windows() -> Self {
        Self {
            subkey: INTERNET_SETTINGS_SUBKEY,
            notify: true,
        }
    }
}

fn points_to(snapshot: &SystemProxySnapshot, server: &str) -> bool {
    snapshot
        .proxy_server
        .as_deref()
        .is_some_and(|s| s.eq_ignore_ascii_case(server))
}

fn recovery_error() -> AppError {
    AppError::new(
        ErrorCode::RecoveryPending,
        ErrorStage::Recovery,
        "未能确认 Windows 系统代理已恢复，已保留恢复记录",
    )
}

impl SystemProxyManager<'_> {
    pub(crate) fn active(&self, applied: &AppliedSystemProxy) -> Result<bool, AppError> {
        let now = read_system_proxy_from(self.subkey)?;
        Ok(now.proxy_enable != 0 && points_to(&now, &applied.proxy_server))
    }

    pub(crate) fn restore(&self, applied: &AppliedSystemProxy) -> Result<RestoreOutcome, AppError> {
        // A stale enabled setting pointing at the very port owned by this
        // kernel cannot be a working upstream once the kernel stops.
        let mut backup;
        let applied = if applied.baseline.proxy_enable != 0
            && points_to(&applied.baseline, &applied.proxy_server)
        {
            backup = applied.clone();
            backup.baseline.proxy_enable = 0;
            &backup
        } else {
            applied
        };
        let outcome = restore_system_proxy_in(self.subkey, applied, self.notify)?;
        if !verify_system_proxy_restored_in(self.subkey, applied)?.is_empty() {
            return Err(recovery_error());
        }
        Ok(outcome)
    }

    /// Keep the in-memory record on any failed restoration or journal update.
    pub(crate) fn set(
        &self,
        record: &mut Option<AppliedSystemProxy>,
        target: Option<(u16, bool)>,
        mut persist: impl FnMut(Option<&AppliedSystemProxy>) -> Result<(), AppError>,
    ) -> Result<(), AppError> {
        if let Some(previous) = record.as_ref() {
            if target.is_some() && self.active(previous)? {
                return Ok(());
            }
            // If another application took over, restore leaves its settings
            // alone. A new explicit enable snapshots the new baseline.
            self.restore(previous)?;
            persist(None)?;
            *record = None;
        }
        let Some((port, bypass)) = target else {
            return Ok(());
        };
        let applied = AppliedSystemProxy {
            baseline: read_system_proxy_from(self.subkey)?,
            proxy_server: format!("127.0.0.1:{port}"),
            bypass_local: Some(bypass),
        };
        persist(Some(&applied))?;
        let applied = record.insert(applied);
        if let Err(error) = self.apply(applied, bypass) {
            if self.restore(applied).is_err() || persist(None).is_err() {
                return Err(recovery_error());
            }
            *record = None;
            return Err(error);
        }
        Ok(())
    }

    fn apply(&self, applied: &AppliedSystemProxy, bypass: bool) -> Result<(), AppError> {
        let key = open_reg_key(self.subkey, KEY_SET_VALUE)?;
        let _guard = RegKeyGuard(key);
        if read_system_proxy_from(self.subkey)? != applied.baseline {
            return Err(AppError::new(
                ErrorCode::Storage,
                ErrorStage::Launch,
                "系统代理已被其他程序更改，请重试",
            ));
        }
        write_reg_sz(key, "ProxyServer", &applied.proxy_server)?;
        let exclusions = bypass.then_some(DEFAULT_BYPASS_LIST);
        restore_optional_sz(key, "ProxyOverride", exclusions)?;
        write_reg_dword(key, "ProxyEnable", 1)?;
        let now = read_system_proxy_from(self.subkey)?;
        if now.proxy_enable != 1
            || !points_to(&now, &applied.proxy_server)
            || now.proxy_override.as_deref() != exclusions
        {
            return Err(AppError::new(
                ErrorCode::Storage,
                ErrorStage::Launch,
                "Windows 系统代理写入校验失败",
            ));
        }
        if self.notify {
            notify_wininet_proxy_changed();
        }
        Ok(())
    }
}

fn read_system_proxy_from(subkey: &str) -> Result<SystemProxySnapshot, AppError> {
    let key = open_reg_key(subkey, KEY_READ)?;
    let _guard = RegKeyGuard(key);
    let proxy_enable = read_reg_dword(key, "ProxyEnable")?.unwrap_or(0);
    let proxy_server = read_reg_sz(key, "ProxyServer")?;
    let proxy_override = read_reg_sz(key, "ProxyOverride")?;
    Ok(SystemProxySnapshot {
        proxy_enable,
        proxy_server,
        proxy_override,
    })
}

fn restore_system_proxy_in(
    subkey: &str,
    applied: &AppliedSystemProxy,
    notify_wininet: bool,
) -> Result<RestoreOutcome, AppError> {
    let current = read_system_proxy_from(subkey)?;
    if current == applied.baseline {
        return Ok(RestoreOutcome::Restored);
    }
    if !points_to(&current, &applied.proxy_server) {
        return Ok(RestoreOutcome::ModifiedExternally);
    }
    let key = open_reg_key(subkey, KEY_SET_VALUE)?;
    let _guard = RegKeyGuard(key);
    // Never turn the proxy back on if the user disabled it during the session.
    let enable = if current.proxy_enable == 0 {
        0
    } else {
        applied.baseline.proxy_enable
    };
    if current.proxy_enable != enable {
        write_reg_dword(key, "ProxyEnable", enable)?;
    }
    // Preserve edits made to just the exception list while we were connected.
    let owns_override = applied.bypass_local.is_none_or(|bypass| {
        current.proxy_override.as_deref() == bypass.then_some(DEFAULT_BYPASS_LIST)
    });
    if owns_override {
        restore_optional_sz(
            key,
            "ProxyOverride",
            applied.baseline.proxy_override.as_deref(),
        )?;
    }
    restore_optional_sz(key, "ProxyServer", applied.baseline.proxy_server.as_deref())?;
    if notify_wininet {
        notify_wininet_proxy_changed();
    }
    Ok(if current.proxy_enable == 0 {
        RestoreOutcome::AlreadyDisabled
    } else {
        RestoreOutcome::Restored
    })
}

fn verify_system_proxy_restored_in(
    subkey: &str,
    applied: &AppliedSystemProxy,
) -> Result<Vec<RecoveryItem>, AppError> {
    let current = read_system_proxy_from(subkey)?;
    let still_stuck_on_ours = current.proxy_enable != 0
        && current
            .proxy_server
            .as_deref()
            .is_some_and(|s| s.eq_ignore_ascii_case(&applied.proxy_server))
        && !(applied.baseline.proxy_enable != 0
            && applied
                .baseline
                .proxy_server
                .as_deref()
                .is_some_and(|s| s.eq_ignore_ascii_case(&applied.proxy_server)));

    if still_stuck_on_ours {
        return Ok(vec![RecoveryItem {
            category: "system_proxy".to_string(),
            identifier: applied.proxy_server.clone(),
            description: format!(
                "Windows 系统代理仍指向本会话地址（{}），请重新检查或在系统设置中关闭代理",
                applied.proxy_server
            ),
            owned_by_session: true,
            modified_externally: false,
        }]);
    }
    Ok(Vec::new())
}

fn restore_optional_sz(key: HKEY, name: &str, value: Option<&str>) -> Result<(), AppError> {
    match value {
        Some(v) => write_reg_sz(key, name, v),
        None => delete_reg_value(key, name),
    }
}

fn notify_wininet_proxy_changed() {
    unsafe {
        let _ = InternetSetOptionW(None, INTERNET_OPTION_SETTINGS_CHANGED, None, 0);
        let _ = InternetSetOptionW(None, INTERNET_OPTION_REFRESH, None, 0);
    }
}

struct RegKeyGuard(HKEY);

impl Drop for RegKeyGuard {
    fn drop(&mut self) {
        unsafe {
            let _ = RegCloseKey(self.0);
        }
    }
}

fn open_reg_key(
    subkey: &str,
    access: windows::Win32::System::Registry::REG_SAM_FLAGS,
) -> Result<HKEY, AppError> {
    let subkey_w = to_wide_null(OsStr::new(subkey));
    let mut key = HKEY::default();
    let status = unsafe {
        RegOpenKeyExW(
            HKEY_CURRENT_USER,
            PCWSTR(subkey_w.as_ptr()),
            Some(0),
            access,
            &mut key,
        )
    };
    if status != ERROR_SUCCESS {
        return Err(AppError::new(
            ErrorCode::Storage,
            ErrorStage::Launch,
            "无法打开 Windows 系统代理注册表项",
        ));
    }
    Ok(key)
}

fn read_error() -> AppError {
    AppError::new(
        ErrorCode::Storage,
        ErrorStage::Recovery,
        "无法读取 Windows 系统代理原始设置",
    )
}

fn read_reg_dword(key: HKEY, name: &str) -> Result<Option<u32>, AppError> {
    let name_w = to_wide_null(OsStr::new(name));
    let mut reg_type = REG_VALUE_TYPE::default();
    let mut data = 0u32;
    let mut len = std::mem::size_of::<u32>() as u32;
    let status = unsafe {
        RegQueryValueExW(
            key,
            PCWSTR(name_w.as_ptr()),
            None,
            Some(&mut reg_type),
            Some((&mut data as *mut u32).cast()),
            Some(&mut len),
        )
    };
    if status == ERROR_FILE_NOT_FOUND {
        return Ok(None);
    }
    if status != ERROR_SUCCESS || reg_type != REG_DWORD || len != 4 {
        return Err(read_error());
    }
    Ok(Some(data))
}

fn read_reg_sz(key: HKEY, name: &str) -> Result<Option<String>, AppError> {
    let name_w = to_wide_null(OsStr::new(name));
    let mut reg_type = REG_VALUE_TYPE::default();
    let mut len = 0u32;
    let first = unsafe {
        RegQueryValueExW(
            key,
            PCWSTR(name_w.as_ptr()),
            None,
            Some(&mut reg_type),
            None,
            Some(&mut len),
        )
    };
    if first == ERROR_FILE_NOT_FOUND {
        return Ok(None);
    }
    if first != ERROR_SUCCESS || reg_type != REG_SZ || !len.is_multiple_of(2) {
        return Err(read_error());
    }
    let mut words = vec![0u16; len as usize / 2];
    let second = unsafe {
        RegQueryValueExW(
            key,
            PCWSTR(name_w.as_ptr()),
            None,
            Some(&mut reg_type),
            Some(words.as_mut_ptr().cast()),
            Some(&mut len),
        )
    };
    if second != ERROR_SUCCESS || reg_type != REG_SZ || !len.is_multiple_of(2) {
        return Err(read_error());
    }
    words.truncate(len as usize / 2);
    let trimmed_len = words.iter().position(|&w| w == 0).unwrap_or(words.len());
    String::from_utf16(&words[..trimmed_len])
        .map(Some)
        .map_err(|_| read_error())
}

fn write_reg_dword(key: HKEY, name: &str, value: u32) -> Result<(), AppError> {
    let name_w = to_wide_null(OsStr::new(name));
    let bytes = value.to_le_bytes();
    let status = unsafe {
        RegSetValueExW(
            key,
            PCWSTR(name_w.as_ptr()),
            Some(0),
            REG_DWORD,
            Some(&bytes),
        )
    };
    if status != ERROR_SUCCESS {
        return Err(AppError::new(
            ErrorCode::Storage,
            ErrorStage::Launch,
            "无法写入 Windows 系统代理开关",
        ));
    }
    Ok(())
}

fn write_reg_sz(key: HKEY, name: &str, value: &str) -> Result<(), AppError> {
    let name_w = to_wide_null(OsStr::new(name));
    let val_w = to_wide_null(OsStr::new(value));
    let bytes: &[u8] =
        unsafe { std::slice::from_raw_parts(val_w.as_ptr().cast(), val_w.len() * 2) };
    let status =
        unsafe { RegSetValueExW(key, PCWSTR(name_w.as_ptr()), Some(0), REG_SZ, Some(bytes)) };
    if status != ERROR_SUCCESS {
        return Err(AppError::new(
            ErrorCode::Storage,
            ErrorStage::Launch,
            "无法写入 Windows 系统代理地址",
        ));
    }
    Ok(())
}

fn delete_reg_value(key: HKEY, name: &str) -> Result<(), AppError> {
    let name_w = to_wide_null(OsStr::new(name));
    let status = unsafe { RegDeleteValueW(key, PCWSTR(name_w.as_ptr())) };
    if status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND {
        return Ok(());
    }
    Err(AppError::new(
        ErrorCode::Storage,
        ErrorStage::Recovery,
        "无法清理 Windows 系统代理注册表值",
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use rand::RngCore;
    use windows::Win32::System::Registry::{
        RegCreateKeyExW, RegDeleteTreeW, KEY_ALL_ACCESS, REG_OPTION_NON_VOLATILE,
    };

    struct TempRegKey {
        subkey: String,
    }

    impl TempRegKey {
        fn new() -> Self {
            let mut buf = [0u8; 8];
            rand::rng().fill_bytes(&mut buf);
            let subkey = format!(r"Software\ChengliuTestProxy-{}", hex::encode(buf));
            let w = to_wide_null(OsStr::new(&subkey));
            let mut key = HKEY::default();
            let status = unsafe {
                RegCreateKeyExW(
                    HKEY_CURRENT_USER,
                    PCWSTR(w.as_ptr()),
                    Some(0),
                    PCWSTR::null(),
                    REG_OPTION_NON_VOLATILE,
                    KEY_ALL_ACCESS,
                    None,
                    &mut key,
                    None,
                )
            };
            assert_eq!(status, ERROR_SUCCESS);
            unsafe {
                let _ = RegCloseKey(key);
            }
            Self { subkey }
        }
    }

    impl Drop for TempRegKey {
        fn drop(&mut self) {
            let w = to_wide_null(OsStr::new(&self.subkey));
            unsafe {
                let _ = RegDeleteTreeW(HKEY_CURRENT_USER, PCWSTR(w.as_ptr()));
            }
        }
    }

    fn apply_system_proxy_in(
        subkey: &str,
        port: u16,
        bypass: bool,
        notify: bool,
    ) -> Result<AppliedSystemProxy, AppError> {
        let mut record = None;
        SystemProxyManager { subkey, notify }.set(&mut record, Some((port, bypass)), |_| Ok(()))?;
        Ok(record.unwrap())
    }

    #[test]
    fn journal_failure_prevents_writes_and_failed_clear_is_retryable() {
        let tmp = TempRegKey::new();
        let manager = SystemProxyManager {
            subkey: &tmp.subkey,
            notify: false,
        };
        let mut state = None;
        let before = read_system_proxy_from(&tmp.subkey).unwrap();
        let target = Some((3067, true));
        assert!(manager
            .set(&mut state, target, |snapshot| {
                assert_eq!(snapshot.unwrap().baseline, before);
                assert_eq!(read_system_proxy_from(&tmp.subkey).unwrap(), before);
                Err(recovery_error())
            })
            .is_err());
        assert!(state.is_none());
        assert_eq!(read_system_proxy_from(&tmp.subkey).unwrap(), before);
        manager.set(&mut state, target, |_| Ok(())).unwrap();
        let backup = state.clone();
        assert!(manager
            .set(&mut state, None, |_| Err(recovery_error()))
            .is_err());
        assert_eq!(state, backup);
        assert_eq!(read_system_proxy_from(&tmp.subkey).unwrap(), before);
        manager.set(&mut state, None, |_| Ok(())).unwrap();
        assert!(state.is_none());
    }

    #[test]
    fn stale_same_port_baseline_is_disabled_on_exit() {
        let tmp = TempRegKey::new();
        let manager = SystemProxyManager { subkey: &tmp.subkey, notify: false };
        let key = open_reg_key(&tmp.subkey, KEY_SET_VALUE).unwrap();
        let _guard = RegKeyGuard(key);
        write_reg_sz(key, "ProxyServer", "127.0.0.1:3067").unwrap();
        write_reg_dword(key, "ProxyEnable", 1).unwrap();
        let mut record = None;
        manager.set(&mut record, Some((3067, true)), |_| Ok(())).unwrap();
        manager.set(&mut record, None, |_| Ok(())).unwrap();
        assert_eq!(read_system_proxy_from(&tmp.subkey).unwrap().proxy_enable, 0);
    }

    #[test]
    fn partial_writes_recover_from_serialized_journal() {
        let tmp = TempRegKey::new();
        let manager = SystemProxyManager {
            subkey: &tmp.subkey,
            notify: false,
        };
        let key = open_reg_key(&tmp.subkey, KEY_SET_VALUE).unwrap();
        let _guard = RegKeyGuard(key);
        write_reg_sz(key, "ProxyServer", "old:8080").unwrap();
        write_reg_sz(key, "ProxyOverride", "*.old").unwrap();
        for enabled in [0, 1] {
            write_reg_dword(key, "ProxyEnable", enabled).unwrap();
            let baseline = read_system_proxy_from(&tmp.subkey).unwrap();
            for writes in 1..=3 {
                let mut state = None;
                let mut durable = Vec::new();
                // Interrupt after persisting intent, before the normal apply.
                let _ = manager.set(&mut state, Some((3067, true)), |intent| {
                    durable = serde_json::to_vec(intent.unwrap()).unwrap();
                    Err(recovery_error())
                });
                let record: AppliedSystemProxy = serde_json::from_slice(&durable).unwrap();
                write_reg_sz(key, "ProxyServer", &record.proxy_server).unwrap();
                if writes >= 2 {
                    write_reg_sz(key, "ProxyOverride", DEFAULT_BYPASS_LIST).unwrap();
                }
                if writes >= 3 {
                    write_reg_dword(key, "ProxyEnable", 1).unwrap();
                }
                manager.restore(&record).unwrap();
                assert_eq!(read_system_proxy_from(&tmp.subkey).unwrap(), baseline);
            }
        }
    }

    #[test]
    fn external_disable_reenable_and_override_changes_are_respected() {
        let tmp = TempRegKey::new();
        let manager = SystemProxyManager {
            subkey: &tmp.subkey,
            notify: false,
        };
        let key = open_reg_key(&tmp.subkey, KEY_SET_VALUE).unwrap();
        let _guard = RegKeyGuard(key);
        let mut state = None;
        let target = Some((3067, true));
        manager.set(&mut state, target, |_| Ok(())).unwrap();
        write_reg_dword(key, "ProxyEnable", 0).unwrap();
        assert!(!manager.active(state.as_ref().unwrap()).unwrap());
        manager.set(&mut state, target, |_| Ok(())).unwrap();
        assert!(manager.active(state.as_ref().unwrap()).unwrap());
        write_reg_sz(key, "ProxyOverride", "*.external").unwrap();
        manager.set(&mut state, None, |_| Ok(())).unwrap();
        let current = read_system_proxy_from(&tmp.subkey).unwrap();
        assert_eq!(current.proxy_enable, 0);
        assert_eq!(current.proxy_server, None);
        assert_eq!(current.proxy_override.as_deref(), Some("*.external"));
        manager
            .set(&mut state, Some((3067, false)), |_| Ok(()))
            .unwrap();
        assert_eq!(
            read_system_proxy_from(&tmp.subkey).unwrap().proxy_override,
            None
        );
        write_reg_sz(key, "ProxyServer", "other:8888").unwrap();
        manager.set(&mut state, target, |_| Ok(())).unwrap();
        manager.set(&mut state, None, |_| Ok(())).unwrap();
        assert_eq!(
            read_system_proxy_from(&tmp.subkey)
                .unwrap()
                .proxy_server
                .as_deref(),
            Some("other:8888")
        );
    }

    #[test]
    fn failed_restore_keeps_backup_and_never_reports_success() {
        let tmp = TempRegKey::new();
        let manager = SystemProxyManager {
            subkey: &tmp.subkey,
            notify: false,
        };
        let mut state = None;
        manager
            .set(&mut state, Some((3067, true)), |_| Ok(()))
            .unwrap();
        let saved = state.clone();
        let key = open_reg_key(&tmp.subkey, KEY_SET_VALUE).unwrap();
        let _guard = RegKeyGuard(key);
        write_reg_sz(key, "ProxyEnable", "wrong type").unwrap();
        assert!(manager
            .set(&mut state, None, |_| panic!("must not clear journal"))
            .is_err());
        assert_eq!(saved, state);
        write_reg_dword(key, "ProxyEnable", 1).unwrap();
        manager.set(&mut state, None, |_| Ok(())).unwrap();
        assert!(state.is_none());
    }

    #[test]
    fn applies_and_restores_clean_system_proxy_without_touching_real_settings() {
        let tmp = TempRegKey::new();
        let before = read_system_proxy_from(&tmp.subkey).unwrap();
        assert_eq!(before.proxy_enable, 0);
        assert!(before.proxy_server.is_none());

        let applied = apply_system_proxy_in(&tmp.subkey, 3067, true, false).unwrap();
        assert_eq!(applied.proxy_server, "127.0.0.1:3067");

        let during = read_system_proxy_from(&tmp.subkey).unwrap();
        assert_eq!(during.proxy_enable, 1);
        assert_eq!(during.proxy_server.as_deref(), Some("127.0.0.1:3067"));
        assert_eq!(during.proxy_override.as_deref(), Some(DEFAULT_BYPASS_LIST));
        assert!(!verify_system_proxy_restored_in(&tmp.subkey, &applied)
            .unwrap()
            .is_empty());

        let outcome = restore_system_proxy_in(&tmp.subkey, &applied, false).unwrap();
        assert_eq!(outcome, RestoreOutcome::Restored);

        let after = read_system_proxy_from(&tmp.subkey).unwrap();
        assert_eq!(after.proxy_enable, 0);
        assert!(after.proxy_server.is_none());
        assert!(after.proxy_override.is_none());
        assert!(verify_system_proxy_restored_in(&tmp.subkey, &applied)
            .unwrap()
            .is_empty());
    }

    #[test]
    fn preserves_external_proxy_change_and_restores_prior_baseline() {
        let tmp = TempRegKey::new();
        // Pre-existing user proxy
        {
            let k = open_reg_key(&tmp.subkey, KEY_SET_VALUE).unwrap();
            let _g = RegKeyGuard(k);
            write_reg_dword(k, "ProxyEnable", 1).unwrap();
            write_reg_sz(k, "ProxyServer", "127.0.0.1:8888").unwrap();
            write_reg_sz(k, "ProxyOverride", "*.corp;<local>").unwrap();
        }
        let applied = apply_system_proxy_in(&tmp.subkey, 3067, true, false).unwrap();
        assert_eq!(applied.baseline.proxy_enable, 1);
        assert_eq!(
            applied.baseline.proxy_server.as_deref(),
            Some("127.0.0.1:8888")
        );

        let outcome = restore_system_proxy_in(&tmp.subkey, &applied, false).unwrap();
        assert_eq!(outcome, RestoreOutcome::Restored);
        let restored = read_system_proxy_from(&tmp.subkey).unwrap();
        assert_eq!(restored.proxy_enable, 1);
        assert_eq!(restored.proxy_server.as_deref(), Some("127.0.0.1:8888"));
        assert_eq!(restored.proxy_override.as_deref(), Some("*.corp;<local>"));

        // Apply again, then simulate external tool overwriting ProxyServer -> must NOT clobber!
        let applied2 = apply_system_proxy_in(&tmp.subkey, 3067, true, false).unwrap();
        {
            let k = open_reg_key(&tmp.subkey, KEY_SET_VALUE).unwrap();
            let _g = RegKeyGuard(k);
            write_reg_sz(k, "ProxyServer", "127.0.0.1:9999").unwrap();
        }
        let ext = restore_system_proxy_in(&tmp.subkey, &applied2, false).unwrap();
        assert_eq!(ext, RestoreOutcome::ModifiedExternally);
        let cur = read_system_proxy_from(&tmp.subkey).unwrap();
        assert_eq!(cur.proxy_server.as_deref(), Some("127.0.0.1:9999"));
        assert!(verify_system_proxy_restored_in(&tmp.subkey, &applied2)
            .unwrap()
            .is_empty());
    }
}
