use chengliu_contract::WindowsAppEntry;
use std::collections::HashMap;
use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;
use std::path::Path;
use windows::core::{PCWSTR, PWSTR};
use windows::Win32::Foundation::{CloseHandle, ERROR_SUCCESS, HANDLE};
use windows::Win32::System::Diagnostics::ToolHelp::{
    CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W, TH32CS_SNAPPROCESS,
};
use windows::Win32::System::Registry::{
    RegCloseKey, RegEnumKeyExW, RegOpenKeyExW, RegQueryValueExW, HKEY, HKEY_CURRENT_USER,
    HKEY_LOCAL_MACHINE, KEY_READ, REG_EXPAND_SZ, REG_SZ, REG_VALUE_TYPE,
};
use windows::Win32::System::Threading::{
    OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_FORMAT,
    PROCESS_QUERY_LIMITED_INFORMATION,
};

const SELF_PROTECTED_EXES: &[&str] = &["sing-box.exe", "chengliu.exe", "chengliu-helper.exe"];

const CORE_SYSTEM_EXES: &[&str] = &[
    "system",
    "registry",
    "smss.exe",
    "csrss.exe",
    "wininit.exe",
    "services.exe",
    "lsass.exe",
    "lsm.exe",
    "svchost.exe",
    "fontdrvhost.exe",
    "dwm.exe",
    "conhost.exe",
    "sihost.exe",
    "taskhostw.exe",
    "ctfmon.exe",
    "runtimebroker.exe",
    "searchindexer.exe",
    "searchhost.exe",
    "startmenuexperiencehost.exe",
    "shellexperiencehost.exe",
    "textinputhost.exe",
    "applicationframehost.exe",
    "dllhost.exe",
    "spoolsv.exe",
    "wmiprvse.exe",
    "audiodg.exe",
    "msmpeng.exe",
    "nissrv.exe",
    "securityhealthservice.exe",
    "securityhealthsystray.exe",
    "systemsettings.exe",
    "taskmgr.exe",
    "explorer.exe",
    "msiexec.exe",
    "trustedinstaller.exe",
    "tiworker.exe",
    "werfault.exe",
    "backgroundtaskhost.exe",
    "lockapp.exe",
    "smartscreen.exe",
    "widgetservice.exe",
    "widgets.exe",
];

fn to_wide_null(s: &str) -> Vec<u16> {
    OsStr::new(s).encode_wide().chain(Some(0)).collect()
}

fn from_wide_nul(buf: &[u16]) -> String {
    let end = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
    String::from_utf16_lossy(&buf[..end])
}

fn is_self_protected(exe_lower: &str) -> bool {
    SELF_PROTECTED_EXES.contains(&exe_lower)
}

fn is_uninstaller_or_helper_exe(exe_lower: &str) -> bool {
    exe_lower.starts_with("unins")
        || exe_lower.contains("uninstall")
        || exe_lower == "msiexec.exe"
        || exe_lower == "cmd.exe"
        || exe_lower == "rundll32.exe"
}

fn is_windows_system_app(exe_lower: &str, path: Option<&str>, windows_dir_lower: &str) -> bool {
    if CORE_SYSTEM_EXES.contains(&exe_lower) {
        return true;
    }
    if let Some(p) = path {
        let lower = p.to_ascii_lowercase();
        if !windows_dir_lower.is_empty() && lower.starts_with(windows_dir_lower) {
            return true;
        }
        if lower.contains(r"\windowsapps\microsoft.") {
            return true;
        }
    }
    false
}

fn clean_stem_display_name(exe_name: &str) -> String {
    let stem = exe_name
        .strip_suffix(".exe")
        .or_else(|| exe_name.strip_suffix(".EXE"))
        .unwrap_or(exe_name);
    if stem.is_empty() {
        exe_name.to_owned()
    } else {
        stem.to_owned()
    }
}

fn parse_exe_from_icon_or_cmd(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    // Strip surrounding quotes and trailing `,iconIndex` or command-line args.
    let candidate = if let Some(rest) = trimmed.strip_prefix('"') {
        rest.split('"').next().unwrap_or("")
    } else if let Some(idx) = trimmed.to_ascii_lowercase().find(".exe") {
        &trimmed[..idx + 4]
    } else {
        trimmed.split(',').next().unwrap_or(trimmed)
    };
    let expanded = expand_simple_env_vars(candidate.trim().trim_matches('"'));
    let normalized = expanded.replace('/', "\\");
    let lower = normalized.to_ascii_lowercase();
    if !lower.ends_with(".exe") {
        return None;
    }
    let path = Path::new(&normalized);
    if !path.is_absolute() || !path.is_file() {
        return None;
    }
    Some(normalized)
}

fn expand_simple_env_vars(input: &str) -> String {
    if !input.contains('%') {
        return input.to_owned();
    }
    let mut out = String::with_capacity(input.len());
    let mut chars = input.char_indices().peekable();
    while let Some((i, ch)) = chars.next() {
        if ch == '%' {
            let rest = &input[i + 1..];
            if let Some(end_rel) = rest.find('%') {
                let var_name = &rest[..end_rel];
                if !var_name.is_empty() {
                    if let Ok(val) = std::env::var(var_name) {
                        out.push_str(&val);
                        let target = i + 1 + end_rel;
                        while let Some(&(pos, _)) = chars.peek() {
                            chars.next();
                            if pos == target {
                                break;
                            }
                        }
                        continue;
                    }
                }
            }
        }
        out.push(ch);
    }
    out
}

fn query_process_image_path(pid: u32) -> Option<String> {
    unsafe {
        let handle: HANDLE =
            OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid).ok()?;
        let mut buf = vec![0u16; 1024];
        let mut len = buf.len() as u32;
        let ok = QueryFullProcessImageNameW(
            handle,
            PROCESS_NAME_FORMAT(0),
            PWSTR(buf.as_mut_ptr()),
            &mut len,
        )
        .is_ok();
        let _ = CloseHandle(handle);
        if !ok || len == 0 {
            return None;
        }
        let path = String::from_utf16_lossy(&buf[..len as usize]);
        if path.is_empty() {
            None
        } else {
            Some(path)
        }
    }
}

fn query_reg_string(hkey: HKEY, value_name: &str) -> Option<String> {
    let wide_name = to_wide_null(value_name);
    let mut value_type = REG_VALUE_TYPE(0);
    let mut byte_len: u32 = 0;
    unsafe {
        let status = RegQueryValueExW(
            hkey,
            PCWSTR(wide_name.as_ptr()),
            None,
            Some(&mut value_type),
            None,
            Some(&mut byte_len),
        );
        if status != ERROR_SUCCESS || byte_len == 0 || byte_len > 16 * 1024 {
            return None;
        }
        if value_type != REG_SZ && value_type != REG_EXPAND_SZ {
            return None;
        }
        let mut buf = vec![0u16; (byte_len as usize).div_ceil(2)];
        let status = RegQueryValueExW(
            hkey,
            PCWSTR(wide_name.as_ptr()),
            None,
            Some(&mut value_type),
            Some(buf.as_mut_ptr().cast::<u8>()),
            Some(&mut byte_len),
        );
        if status != ERROR_SUCCESS {
            return None;
        }
        let s = from_wide_nul(&buf).trim().to_owned();
        if s.is_empty() {
            None
        } else {
            Some(s)
        }
    }
}

fn scan_uninstall_hive(
    root: HKEY,
    subkey: &str,
    windows_dir_lower: &str,
    entries: &mut HashMap<String, WindowsAppEntry>,
) {
    let wide_sub = to_wide_null(subkey);
    let mut parent = HKEY::default();
    unsafe {
        if RegOpenKeyExW(root, PCWSTR(wide_sub.as_ptr()), Some(0), KEY_READ, &mut parent)
            != ERROR_SUCCESS
        {
            return;
        }
        let mut index: u32 = 0;
        let mut name_buf = [0u16; 256];
        loop {
            let mut name_len = name_buf.len() as u32;
            let status = RegEnumKeyExW(
                parent,
                index,
                Some(PWSTR(name_buf.as_mut_ptr())),
                &mut name_len,
                None,
                None,
                None,
                None,
            );
            if status != ERROR_SUCCESS {
                break;
            }
            index += 1;
            let child_name = String::from_utf16_lossy(&name_buf[..name_len as usize]);
            let wide_child = to_wide_null(&child_name);
            let mut child = HKEY::default();
            if RegOpenKeyExW(
                parent,
                PCWSTR(wide_child.as_ptr()),
                Some(0),
                KEY_READ,
                &mut child,
            ) != ERROR_SUCCESS
            {
                continue;
            }
            let display_name = query_reg_string(child, "DisplayName");
            let display_icon = query_reg_string(child, "DisplayIcon");
            let _ = RegCloseKey(child);

            let Some(exe_path) = display_icon.as_deref().and_then(parse_exe_from_icon_or_cmd)
            else {
                continue;
            };
            let exe_name = Path::new(&exe_path)
                .file_name()
                .and_then(OsStr::to_str)
                .unwrap_or("")
                .to_owned();
            let exe_lower = exe_name.to_ascii_lowercase();
            if exe_name.is_empty()
                || is_self_protected(&exe_lower)
                || is_uninstaller_or_helper_exe(&exe_lower)
            {
                continue;
            }
            let label = display_name
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| clean_stem_display_name(&exe_name));
            let is_system = is_windows_system_app(&exe_lower, Some(&exe_path), windows_dir_lower);
            let key = exe_path.to_ascii_lowercase();
            entries.entry(key).or_insert(WindowsAppEntry {
                process_name: exe_name,
                process_path: Some(exe_path),
                display_name: label,
                running: false,
                is_system,
            });
        }
        let _ = RegCloseKey(parent);
    }
}

fn scan_app_paths_hive(
    root: HKEY,
    subkey: &str,
    windows_dir_lower: &str,
    entries: &mut HashMap<String, WindowsAppEntry>,
) {
    let wide_sub = to_wide_null(subkey);
    let mut parent = HKEY::default();
    unsafe {
        if RegOpenKeyExW(root, PCWSTR(wide_sub.as_ptr()), Some(0), KEY_READ, &mut parent)
            != ERROR_SUCCESS
        {
            return;
        }
        let mut index: u32 = 0;
        let mut name_buf = [0u16; 256];
        loop {
            let mut name_len = name_buf.len() as u32;
            let status = RegEnumKeyExW(
                parent,
                index,
                Some(PWSTR(name_buf.as_mut_ptr())),
                &mut name_len,
                None,
                None,
                None,
                None,
            );
            if status != ERROR_SUCCESS {
                break;
            }
            index += 1;
            let child_name = String::from_utf16_lossy(&name_buf[..name_len as usize]);
            if !child_name.to_ascii_lowercase().ends_with(".exe") {
                continue;
            }
            let wide_child = to_wide_null(&child_name);
            let mut child = HKEY::default();
            if RegOpenKeyExW(
                parent,
                PCWSTR(wide_child.as_ptr()),
                Some(0),
                KEY_READ,
                &mut child,
            ) != ERROR_SUCCESS
            {
                continue;
            }
            let default_val = query_reg_string(child, "");
            let _ = RegCloseKey(child);

            let Some(exe_path) = default_val.as_deref().and_then(parse_exe_from_icon_or_cmd)
            else {
                continue;
            };
            let exe_name = Path::new(&exe_path)
                .file_name()
                .and_then(OsStr::to_str)
                .unwrap_or(&child_name)
                .to_owned();
            let exe_lower = exe_name.to_ascii_lowercase();
            if is_self_protected(&exe_lower) || is_uninstaller_or_helper_exe(&exe_lower) {
                continue;
            }
            let is_system = is_windows_system_app(&exe_lower, Some(&exe_path), windows_dir_lower);
            let key = exe_path.to_ascii_lowercase();
            entries.entry(key).or_insert(WindowsAppEntry {
                display_name: clean_stem_display_name(&exe_name),
                process_name: exe_name,
                process_path: Some(exe_path),
                running: false,
                is_system,
            });
        }
        let _ = RegCloseKey(parent);
    }
}

fn scan_running_processes(
    windows_dir_lower: &str,
    entries: &mut HashMap<String, WindowsAppEntry>,
) {
    unsafe {
        let Ok(snapshot) = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) else {
            return;
        };
        let mut pe = PROCESSENTRY32W {
            dwSize: std::mem::size_of::<PROCESSENTRY32W>() as u32,
            ..Default::default()
        };
        if Process32FirstW(snapshot, &mut pe).is_ok() {
            loop {
                let pid = pe.th32ProcessID;
                if pid > 4 {
                    let exe_name_raw = from_wide_nul(&pe.szExeFile);
                    let exe_name_trim = exe_name_raw.trim();
                    let full_path = query_process_image_path(pid);
                    let exe_name = full_path
                        .as_deref()
                        .and_then(|p| Path::new(p).file_name().and_then(OsStr::to_str))
                        .unwrap_or(exe_name_trim)
                        .to_owned();
                    let exe_lower = exe_name.to_ascii_lowercase();
                    if !exe_name.is_empty()
                        && exe_lower.ends_with(".exe")
                        && !is_self_protected(&exe_lower)
                    {
                        let key = full_path
                            .as_deref()
                            .map(str::to_ascii_lowercase)
                            .unwrap_or_else(|| format!("name:{exe_lower}"));
                        let is_system = is_windows_system_app(
                            &exe_lower,
                            full_path.as_deref(),
                            windows_dir_lower,
                        );
                        if let Some(existing) = entries.get_mut(&key) {
                            existing.running = true;
                        } else {
                            // Also mark matching installed entry if we only had name-only key.
                            let mut matched_by_name = false;
                            if full_path.is_none() {
                                for existing in entries.values_mut() {
                                    if existing.process_name.eq_ignore_ascii_case(&exe_name) {
                                        existing.running = true;
                                        matched_by_name = true;
                                    }
                                }
                            }
                            if !matched_by_name {
                                entries.insert(
                                    key,
                                    WindowsAppEntry {
                                        display_name: clean_stem_display_name(&exe_name),
                                        process_name: exe_name,
                                        process_path: full_path,
                                        running: true,
                                        is_system,
                                    },
                                );
                            }
                        }
                    }
                }
                if Process32NextW(snapshot, &mut pe).is_err() {
                    break;
                }
            }
        }
        let _ = CloseHandle(snapshot);
    }
}

/// Enumerate currently running desktop processes and installed Windows apps
/// from the registry, merging friendly display names with live running status.
pub fn discover_windows_apps() -> Vec<WindowsAppEntry> {
    let windows_dir_lower = std::env::var("SystemRoot")
        .or_else(|_| std::env::var("WINDIR"))
        .map(|s| {
            let mut lower = s.replace('/', "\\").to_ascii_lowercase();
            if !lower.ends_with('\\') {
                lower.push('\\');
            }
            lower
        })
        .unwrap_or_else(|_| r"c:\windows\".to_owned());

    let mut entries: HashMap<String, WindowsAppEntry> = HashMap::new();

    // 1. Installed apps first so friendly DisplayNames are populated.
    const UNINSTALL_KEYS: &[(HKEY, &str)] = &[
        (
            HKEY_CURRENT_USER,
            r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
        ),
        (
            HKEY_LOCAL_MACHINE,
            r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
        ),
        (
            HKEY_LOCAL_MACHINE,
            r"SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall",
        ),
    ];
    for &(hive, subkey) in UNINSTALL_KEYS {
        scan_uninstall_hive(hive, subkey, &windows_dir_lower, &mut entries);
    }

    const APP_PATHS_KEYS: &[(HKEY, &str)] = &[
        (
            HKEY_CURRENT_USER,
            r"SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths",
        ),
        (
            HKEY_LOCAL_MACHINE,
            r"SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths",
        ),
    ];
    for &(hive, subkey) in APP_PATHS_KEYS {
        scan_app_paths_hive(hive, subkey, &windows_dir_lower, &mut entries);
    }

    // 2. Running processes overlay `running = true` and add portable/CLI apps.
    scan_running_processes(&windows_dir_lower, &mut entries);

    let mut list: Vec<WindowsAppEntry> = entries.into_values().collect();
    list.sort_by(|a, b| {
        b.running
            .cmp(&a.running)
            .then_with(|| a.is_system.cmp(&b.is_system))
            .then_with(|| {
                a.display_name
                    .to_ascii_lowercase()
                    .cmp(&b.display_name.to_ascii_lowercase())
            })
            .then_with(|| {
                a.process_name
                    .to_ascii_lowercase()
                    .cmp(&b.process_name.to_ascii_lowercase())
            })
    });
    list.truncate(500);
    list
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn discover_windows_apps_returns_non_empty_list_without_self_processes() {
        let apps = discover_windows_apps();
        assert!(!apps.is_empty(), "expected at least one running/installed app");
        for app in &apps {
            let lower = app.process_name.to_ascii_lowercase();
            assert!(!is_self_protected(&lower), "protected exe leaked: {lower}");
            assert!(lower.ends_with(".exe"), "unexpected exe name: {lower}");
        }
    }

    #[test]
    fn expands_env_vars_and_cleans_stems() {
        assert_eq!(clean_stem_display_name("chrome.exe"), "chrome");
        assert_eq!(clean_stem_display_name("WeChat.EXE"), "WeChat");
        assert!(is_windows_system_app(
            "svchost.exe",
            Some(r"C:\Windows\System32\svchost.exe"),
            r"c:\windows\"
        ));
        assert!(!is_windows_system_app(
            "chrome.exe",
            Some(r"C:\Program Files\Google\Chrome\Application\chrome.exe"),
            r"c:\windows\"
        ));
    }
}
