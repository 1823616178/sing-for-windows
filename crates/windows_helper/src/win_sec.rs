use chengliu_contract::{AppError, ErrorCode, ErrorStage};
use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;
use std::path::Path;
use windows::core::{PCWSTR, PWSTR};
use windows::Win32::Foundation::{
    CloseHandle, HANDLE, HLOCAL, INVALID_HANDLE_VALUE, LocalFree,
};
use windows::Win32::Security::Authorization::{
    ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1,
};
use windows::Win32::Security::{
    GetTokenInformation, PSECURITY_DESCRIPTOR, SECURITY_ATTRIBUTES, TOKEN_QUERY, TOKEN_USER,
    TokenUser,
};
use windows::Win32::Storage::FileSystem::{
    FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_FIRST_PIPE_INSTANCE, GetFileAttributesW,
    INVALID_FILE_ATTRIBUTES, PIPE_ACCESS_DUPLEX,
};
use windows::Win32::System::Console::{CTRL_BREAK_EVENT, SetConsoleCtrlHandler};
use windows::Win32::System::LibraryLoader::{
    LOAD_LIBRARY_SEARCH_SYSTEM32, SetDefaultDllDirectories, SetDllDirectoryW,
};
use windows::Win32::System::Pipes::{
    CreateNamedPipeW, GetNamedPipeClientProcessId, GetNamedPipeClientSessionId, PIPE_READMODE_BYTE,
    PIPE_REJECT_REMOTE_CLIENTS, PIPE_TYPE_BYTE, PIPE_WAIT,
};
use windows::Win32::System::RemoteDesktop::ProcessIdToSessionId;
use windows::Win32::System::Threading::{
    GetCurrentProcess, GetCurrentProcessId, OpenProcessToken,
};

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
    }
}
