use chengliu_contract::{AppError, ErrorCode, ErrorStage};
use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use windows::core::{PCWSTR, PWSTR};
use windows::Win32::Foundation::{
    CloseHandle, FreeLibrary, HANDLE, HLOCAL, INVALID_HANDLE_VALUE, LocalFree,
};
use windows::Win32::Security::Authorization::{
    ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1,
};
use windows::Win32::Security::{
    GetSidSubAuthority, GetSidSubAuthorityCount, GetTokenInformation, PSECURITY_DESCRIPTOR,
    SECURITY_ATTRIBUTES, TOKEN_MANDATORY_LABEL, TOKEN_QUERY, TOKEN_USER, TokenIntegrityLevel,
    TokenUser,
};
use windows::Win32::Storage::FileSystem::{
    FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_FIRST_PIPE_INSTANCE, GetFileAttributesW,
    INVALID_FILE_ATTRIBUTES, PIPE_ACCESS_DUPLEX,
};
use windows::Win32::System::Console::{CTRL_BREAK_EVENT, SetConsoleCtrlHandler};
use windows::Win32::System::LibraryLoader::{
    FindResourceW, LOAD_LIBRARY_AS_DATAFILE, LOAD_LIBRARY_AS_IMAGE_RESOURCE,
    LOAD_LIBRARY_SEARCH_SYSTEM32, LoadLibraryExW, LoadResource, LockResource,
    SetDefaultDllDirectories, SetDllDirectoryW, SizeofResource,
};
use windows::Win32::System::Pipes::{
    CreateNamedPipeW, GetNamedPipeClientProcessId, GetNamedPipeClientSessionId, PIPE_READMODE_BYTE,
    PIPE_REJECT_REMOTE_CLIENTS, PIPE_TYPE_BYTE, PIPE_WAIT,
};
use windows::Win32::System::RemoteDesktop::ProcessIdToSessionId;
use windows::Win32::System::Threading::{
    GetCurrentProcess, GetCurrentProcessId, OpenProcess, OpenProcessToken,
    PROCESS_NAME_FORMAT, PROCESS_QUERY_LIMITED_INFORMATION, QueryFullProcessImageNameW,
};

const RT_RCDATA: PCWSTR = PCWSTR(10u16 as _);
/// Minimum token integrity level accepted by the TUN service pipe (Medium Integrity = 0x2000).
pub const SECURITY_MANDATORY_MEDIUM_RID: u32 = 0x0000_2000;

/// Language-independent SDDL for the on-demand TUN Windows Service:
/// - SYSTEM & Built-in Administrators: full service management
/// - Interactive Users (IU): ONLY QueryConfig (CC), QueryStatus (LC), Start (RP),
///   Interrogate (LO), ReadControl (RC). Explicitly denies Stop, ChangeConfig, Delete, WriteDac.
pub const TUN_SERVICE_SDDL: &str =
    "D:(A;;CCLCSWRPWPDTLOCRRC;;;SY)(A;;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;BA)(A;;CCLCRPLORC;;;IU)";

/// Protected DACL for the single-instance TUN Windows Service Named Pipe:
/// allows only SYSTEM, Built-in Administrators, and local Interactive Users (IU).
pub const TUN_SERVICE_PIPE_SDDL: &str = "D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GRGW;;;IU)";

pub fn to_wide_null(s: &OsStr) -> Vec<u16> {
    s.encode_wide().chain(std::iter::once(0)).collect()
}

/// Harden DLL search order so DLLs cannot be hijacked from CWD or unsafe PATH directories.
pub fn harden_dll_search() {
    unsafe {
        let _ = SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_SYSTEM32);
        let empty: [u16; 1] = [0];
        let _ = SetDllDirectoryW(PCWSTR(empty.as_ptr()));
    }
}

/// Ignore CTRL_BREAK_EVENT in the helper process itself so sending CTRL_BREAK_EVENT to
/// the child process group on the shared hidden console never terminates the helper.
pub fn ignore_ctrl_break_in_helper() {
    unsafe extern "system" fn handler(ctrl_type: u32) -> windows::core::BOOL {
        windows::core::BOOL::from(ctrl_type == CTRL_BREAK_EVENT)
    }
    unsafe {
        let _ = SetConsoleCtrlHandler(Some(handler), true);
    }
}

/// Verify that neither `path` nor any existing ancestor component is a Windows reparse point / symlink.
pub fn reject_reparse_points(path: &Path) -> Result<(), AppError> {
    let mut cur = Some(path);
    while let Some(p) = cur {
        let wide = to_wide_null(p.as_os_str());
        let attrs = unsafe { GetFileAttributesW(PCWSTR(wide.as_ptr())) };
        if attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_REPARSE_POINT.0) != 0 {
            return Err(AppError::new(
                ErrorCode::CoreIntegrityFailed,
                ErrorStage::Privilege,
                "拒绝访问符号链接或重解析点路径",
            ));
        }
        cur = p.parent().filter(|parent| !parent.as_os_str().is_empty());
    }
    Ok(())
}

/// Return the Windows SID string (e.g. `S-1-5-21-...`) of the current process token user.
pub fn current_user_sid_string() -> Result<String, AppError> {
    unsafe {
        let mut token = HANDLE::default();
        OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token).map_err(|_| {
            AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法查询当前进程用户令牌",
            )
        })?;

        let mut needed = 0u32;
        let _ = GetTokenInformation(token, TokenUser, None, 0, &mut needed);
        if needed == 0 {
            let _ = CloseHandle(token);
            return Err(AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法获取当前用户 SID 缓冲区大小",
            ));
        }

        let mut buf = vec![0u8; needed as usize];
        let res = GetTokenInformation(
            token,
            TokenUser,
            Some(buf.as_mut_ptr().cast()),
            needed,
            &mut needed,
        );
        let _ = CloseHandle(token);
        res.map_err(|_| {
            AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法读取当前用户 SID",
            )
        })?;

        let token_user = &*(buf.as_ptr() as *const TOKEN_USER);
        let mut sid_pwstr = PWSTR::null();
        ConvertSidToStringSidW(token_user.User.Sid, &mut sid_pwstr).map_err(|_| {
            AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法格式化当前用户 SID",
            )
        })?;

        let sid_str = sid_pwstr.to_string().map_err(|_| {
            let _ = LocalFree(Some(HLOCAL(sid_pwstr.0.cast())));
            AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "用户 SID 编码无效",
            )
        })?;
        let _ = LocalFree(Some(HLOCAL(sid_pwstr.0.cast())));
        Ok(sid_str)
    }
}

/// Validate a SID string before interpolating into an SDDL descriptor.
fn validate_sid_syntax(sid: &str) -> Result<(), AppError> {
    let valid = sid.starts_with("S-1-")
        && sid.len() <= 128
        && sid.chars().all(|c| c.is_ascii_digit() || c == 'S' || c == '-');
    if !valid {
        return Err(AppError::new(
            ErrorCode::IpcAuthFailed,
            ErrorStage::Privilege,
            "发起用户的 SID 格式非法",
        ));
    }
    Ok(())
}

/// Build a Protected DACL SDDL string allowing ONLY SYSTEM, Built-in Administrators, and `owner_sid`.
pub fn build_restricted_pipe_sddl(owner_sid: &str) -> Result<String, AppError> {
    validate_sid_syntax(owner_sid)?;
    Ok(format!("D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GA;;;{owner_sid})"))
}

/// Create a single-instance, local-only Named Pipe with an explicit restricted DACL.
pub fn create_restricted_named_pipe(
    pipe_name: &str,
    owner_sid: &str,
) -> Result<HANDLE, AppError> {
    let sddl = build_restricted_pipe_sddl(owner_sid)?;
    let sddl_wide = to_wide_null(OsStr::new(&sddl));
    let pipe_wide = to_wide_null(OsStr::new(pipe_name));

    unsafe {
        let mut sd = PSECURITY_DESCRIPTOR::default();
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            PCWSTR(sddl_wide.as_ptr()),
            SDDL_REVISION_1,
            &mut sd,
            None,
        )
        .map_err(|_| {
            AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法构建受限命名管道安全描述符",
            )
        })?;

        let sa = SECURITY_ATTRIBUTES {
            nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: sd.0,
            bInheritHandle: false.into(),
        };

        let handle = CreateNamedPipeW(
            PCWSTR(pipe_wide.as_ptr()),
            PIPE_ACCESS_DUPLEX | FILE_FLAG_FIRST_PIPE_INSTANCE,
            PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
            1, // single instance only
            64 * 1024,
            64 * 1024,
            5_000,
            Some(&sa),
        );

        let _ = LocalFree(Some(HLOCAL(sd.0)));

        if handle == INVALID_HANDLE_VALUE {
            return Err(AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法创建受限控制命名管道",
            ));
        }

        Ok(handle)
    }
}

/// Verify the connecting pipe client's PID and Windows logon session ID.
pub fn verify_pipe_client(
    pipe_handle: HANDLE,
    expected_pid: Option<u32>,
) -> Result<u32, AppError> {
    unsafe {
        let mut client_pid = 0u32;
        GetNamedPipeClientProcessId(pipe_handle, &mut client_pid).map_err(|_| {
            AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法核验命名管道对端进程身份",
            )
        })?;

        if let Some(exp) = expected_pid {
            if client_pid != exp {
                return Err(AppError::new(
                    ErrorCode::IpcAuthFailed,
                    ErrorStage::Privilege,
                    "拒绝未授权进程连接到控制通道",
                ));
            }
        }

        let mut client_session = 0u32;
        GetNamedPipeClientSessionId(pipe_handle, &mut client_session).map_err(|_| {
            AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法核验命名管道对端会话编号",
            )
        })?;

        let mut my_session = 0u32;
        ProcessIdToSessionId(GetCurrentProcessId(), &mut my_session).map_err(|_| {
            AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法获取助手会话编号",
            )
        })?;

        if client_session != my_session {
            return Err(AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "拒绝跨 Windows 会话连接到控制通道",
            ));
        }

        Ok(client_pid)
    }
}

/// Constant-time comparison for handshake nonces.
pub fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Owned Windows security descriptor converted from an SDDL string; freed via `LocalFree`.
pub struct OwnedSecurityDescriptor {
    raw: PSECURITY_DESCRIPTOR,
}

impl OwnedSecurityDescriptor {
    pub fn from_sddl(sddl: &str) -> Result<Self, AppError> {
        let wide = to_wide_null(OsStr::new(sddl));
        let mut raw = PSECURITY_DESCRIPTOR::default();
        unsafe {
            ConvertStringSecurityDescriptorToSecurityDescriptorW(
                PCWSTR(wide.as_ptr()),
                SDDL_REVISION_1,
                &mut raw,
                None,
            )
            .map_err(|_| {
                AppError::new(
                    ErrorCode::IpcAuthFailed,
                    ErrorStage::Privilege,
                    "无法解析安全描述符 SDDL",
                )
            })?;
        }
        Ok(Self { raw })
    }

    pub fn as_raw(&self) -> PSECURITY_DESCRIPTOR {
        self.raw
    }
}

impl Drop for OwnedSecurityDescriptor {
    fn drop(&mut self) {
        if !self.raw.0.is_null() {
            unsafe {
                let _ = LocalFree(Some(HLOCAL(self.raw.0)));
            }
        }
    }
}

/// Normalize a Windows path for case-insensitive canonical comparison (strips `\\?\` prefix).
pub fn normalize_windows_path(path: &Path) -> String {
    let resolved = std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    let s = resolved.to_string_lossy();
    let stripped = s.strip_prefix(r"\\?\").unwrap_or(&s);
    stripped.to_ascii_lowercase()
}

/// Query the full Win32 executable path of a running process by PID.
pub fn query_process_image_path(pid: u32) -> Result<PathBuf, AppError> {
    unsafe {
        let handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid).map_err(|_| {
            AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法打开对端进程句柄进行身份核验",
            )
        })?;
        let mut buf = vec![0u16; 1024];
        let mut size = buf.len() as u32;
        let res = QueryFullProcessImageNameW(
            handle,
            PROCESS_NAME_FORMAT(0),
            PWSTR(buf.as_mut_ptr()),
            &mut size,
        );
        let _ = CloseHandle(handle);
        res.map_err(|_| {
            AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法读取对端进程镜像路径",
            )
        })?;
        Ok(PathBuf::from(String::from_utf16_lossy(&buf[..size as usize])))
    }
}

/// Query the Mandatory Integrity Level RID of a running process (e.g. 0x2000 = Medium).
pub fn query_process_integrity_rid(pid: u32) -> Result<u32, AppError> {
    unsafe {
        let proc_h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid).map_err(|_| {
            AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法查询对端进程完整性级别",
            )
        })?;
        let mut token = HANDLE::default();
        let tok_res = OpenProcessToken(proc_h, TOKEN_QUERY, &mut token);
        let _ = CloseHandle(proc_h);
        tok_res.map_err(|_| {
            AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法打开对端进程令牌",
            )
        })?;

        let mut needed = 0u32;
        let _ = GetTokenInformation(token, TokenIntegrityLevel, None, 0, &mut needed);
        if needed == 0 {
            let _ = CloseHandle(token);
            return Err(AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法获取进程完整性令牌大小",
            ));
        }
        let mut buf = vec![0u8; needed as usize];
        let ok = GetTokenInformation(
            token,
            TokenIntegrityLevel,
            Some(buf.as_mut_ptr().cast()),
            needed,
            &mut needed,
        );
        let _ = CloseHandle(token);
        ok.map_err(|_| {
            AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法读取进程完整性级别",
            )
        })?;

        let label = &*(buf.as_ptr() as *const TOKEN_MANDATORY_LABEL);
        let count_ptr = GetSidSubAuthorityCount(label.Label.Sid);
        if count_ptr.is_null() || *count_ptr == 0 {
            return Err(AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "进程完整性 SID 无效",
            ));
        }
        let rid_ptr = GetSidSubAuthority(label.Label.Sid, (*count_ptr - 1) as u32);
        if rid_ptr.is_null() {
            return Err(AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法读取进程完整性 RID",
            ));
        }
        Ok(*rid_ptr)
    }
}

/// Read the embedded `CHENGLIU_HELPER_SHA256` RCDATA resource from a PE executable
/// without executing any code (`LOAD_LIBRARY_AS_DATAFILE | LOAD_LIBRARY_AS_IMAGE_RESOURCE`).
pub fn embedded_helper_digest_from_image(exe_path: &Path) -> Option<[u8; 32]> {
    let wide = to_wide_null(exe_path.as_os_str());
    unsafe {
        let module = LoadLibraryExW(
            PCWSTR(wide.as_ptr()),
            None,
            LOAD_LIBRARY_AS_DATAFILE | LOAD_LIBRARY_AS_IMAGE_RESOURCE,
        )
        .ok()?;
        let digest = (|| {
            let res = FindResourceW(
                Some(module),
                windows::core::w!("CHENGLIU_HELPER_SHA256"),
                RT_RCDATA,
            );
            if res.is_invalid() || SizeofResource(Some(module), res) != 32 {
                return None;
            }
            let loaded = LoadResource(Some(module), res).ok()?;
            let ptr = LockResource(loaded).cast::<[u8; 32]>();
            ptr.as_ref().copied()
        })();
        let _ = FreeLibrary(module);
        digest
    }
}

/// Verify a client connected to the Session 0 Windows TUN service Named Pipe:
/// 1. Must come from a non-zero interactive desktop logon session (unless test mode).
/// 2. Must have >= Medium Integrity Level (rejects Low Integrity / AppContainer).
/// 3. Executable image path must match the exact installed sibling `chengliu.exe`
///    with zero reparse points.
/// 4. When `expected_self_sha256` is provided (production service mode), the client's
///    embedded `CHENGLIU_HELPER_SHA256` resource must match this service binary's SHA-256.
pub fn verify_service_pipe_client(
    pipe_handle: HANDLE,
    allowed_client_exe: &Path,
    expected_self_sha256: Option<[u8; 32]>,
    allow_session_zero_for_tests: bool,
) -> Result<u32, AppError> {
    let (client_pid, client_session) = unsafe {
        let mut pid = 0u32;
        GetNamedPipeClientProcessId(pipe_handle, &mut pid).map_err(|_| {
            AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法核验服务通道对端进程身份",
            )
        })?;
        let mut session = 0u32;
        GetNamedPipeClientSessionId(pipe_handle, &mut session).map_err(|_| {
            AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法核验服务通道对端会话编号",
            )
        })?;
        (pid, session)
    };

    if !allow_session_zero_for_tests && client_session == 0 {
        return Err(AppError::new(
            ErrorCode::IpcAuthFailed,
            ErrorStage::Privilege,
            "拒绝非交互式 Session 0 进程连接到 TUN 服务",
        ));
    }

    let integrity = query_process_integrity_rid(client_pid)?;
    if integrity < SECURITY_MANDATORY_MEDIUM_RID {
        return Err(AppError::new(
            ErrorCode::IpcAuthFailed,
            ErrorStage::Privilege,
            "拒绝低完整性或沙箱进程连接到 TUN 服务",
        ));
    }

    let actual_exe = query_process_image_path(client_pid)?;
    reject_reparse_points(&actual_exe)?;
    reject_reparse_points(allowed_client_exe)?;
    if normalize_windows_path(&actual_exe) != normalize_windows_path(allowed_client_exe) {
        return Err(AppError::new(
            ErrorCode::IpcAuthFailed,
            ErrorStage::Privilege,
            "拒绝未授权可执行文件连接到 TUN 服务",
        ));
    }

    if let Some(expected_digest) = expected_self_sha256 {
        let Some(embedded) = embedded_helper_digest_from_image(&actual_exe) else {
            return Err(AppError::new(
                ErrorCode::CoreIntegrityFailed,
                ErrorStage::Privilege,
                "客户端缺少内置助手摘要，拒绝连接 TUN 服务",
            ));
        };
        if !constant_time_eq(&embedded, &expected_digest) {
            return Err(AppError::new(
                ErrorCode::CoreIntegrityFailed,
                ErrorStage::Privilege,
                "客户端与已安装的 TUN 服务版本不匹配，拒绝连接",
            ));
        }
    }

    Ok(client_pid)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builds_valid_sddl_and_gets_current_sid() {
        let sid = current_user_sid_string().unwrap();
        assert!(sid.starts_with("S-1-"));
        let sddl = build_restricted_pipe_sddl(&sid).unwrap();
        assert!(sddl.contains(&sid));
        assert!(build_restricted_pipe_sddl("INVALID;DROP").is_err());
        assert!(OwnedSecurityDescriptor::from_sddl(TUN_SERVICE_SDDL).is_ok());
        assert!(OwnedSecurityDescriptor::from_sddl(TUN_SERVICE_PIPE_SDDL).is_ok());
    }

    #[test]
    fn queries_self_process_image_and_integrity_level() {
        let pid = std::process::id();
        let img = query_process_image_path(pid).unwrap();
        let cur = std::env::current_exe().unwrap();
        assert_eq!(normalize_windows_path(&img), normalize_windows_path(&cur));
        let rid = query_process_integrity_rid(pid).unwrap();
        assert!(rid >= SECURITY_MANDATORY_MEDIUM_RID);
    }
}
