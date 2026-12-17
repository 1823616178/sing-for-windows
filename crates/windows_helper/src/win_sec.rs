use chengliu_contract::{AppError, ErrorCode, ErrorStage};
use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use windows::core::{PCWSTR, PWSTR};
use windows::Win32::Foundation::{
    CloseHandle, FreeLibrary, LocalFree, ERROR_SUCCESS, HANDLE, HLOCAL, INVALID_HANDLE_VALUE, LUID,
};
use windows::Win32::Security::Authorization::{
    ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW,
    GetNamedSecurityInfoW, SetNamedSecurityInfoW, SDDL_REVISION_1, SE_FILE_OBJECT,
};
use windows::Win32::Security::{
    AclSizeInformation, AdjustTokenPrivileges, CreateWellKnownSid, GetAce, GetAclInformation,
    GetSecurityDescriptorDacl, GetSidSubAuthority, GetSidSubAuthorityCount, GetTokenInformation,
    IsWellKnownSid, LookupPrivilegeValueW, RevertToSelf, TokenElevation, TokenIntegrityLevel,
    TokenUser, WinBuiltinAdministratorsSid, WinLocalSystemSid, ACCESS_ALLOWED_ACE, ACE_HEADER, ACL,
    ACL_SIZE_INFORMATION, DACL_SECURITY_INFORMATION, LUID_AND_ATTRIBUTES,
    OWNER_SECURITY_INFORMATION, PROTECTED_DACL_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR, PSID,
    SECURITY_ATTRIBUTES, SE_PRIVILEGE_ENABLED, SE_TAKE_OWNERSHIP_NAME, TOKEN_ADJUST_PRIVILEGES,
    TOKEN_ELEVATION, TOKEN_MANDATORY_LABEL, TOKEN_PRIVILEGES, TOKEN_QUERY, TOKEN_USER,
    WELL_KNOWN_SID_TYPE,
};
use windows::Win32::Storage::FileSystem::{
    CreateDirectoryW, FILE_APPEND_DATA, FILE_WRITE_DATA, WRITE_DAC, WRITE_OWNER,
};
use windows::Win32::Storage::FileSystem::{
    GetFileAttributesW, FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_FIRST_PIPE_INSTANCE,
    INVALID_FILE_ATTRIBUTES, PIPE_ACCESS_DUPLEX,
};
use windows::Win32::System::Console::{SetConsoleCtrlHandler, CTRL_BREAK_EVENT};
use windows::Win32::System::LibraryLoader::{
    FindResourceW, LoadLibraryExW, LoadResource, LockResource, SetDefaultDllDirectories,
    SetDllDirectoryW, SizeofResource, LOAD_LIBRARY_AS_DATAFILE, LOAD_LIBRARY_AS_IMAGE_RESOURCE,
    LOAD_LIBRARY_SEARCH_SYSTEM32,
};
use windows::Win32::System::Pipes::{
    CreateNamedPipeW, GetNamedPipeClientProcessId, GetNamedPipeClientSessionId,
    ImpersonateNamedPipeClient, PIPE_READMODE_BYTE, PIPE_REJECT_REMOTE_CLIENTS, PIPE_TYPE_BYTE,
    PIPE_WAIT,
};
use windows::Win32::System::RemoteDesktop::ProcessIdToSessionId;
use windows::Win32::System::SystemInformation::OSVERSIONINFOW;
use windows::Win32::System::Threading::{
    GetCurrentProcess, GetCurrentProcessId, GetCurrentThread, OpenProcess, OpenProcessToken,
    OpenThreadToken, QueryFullProcessImageNameW, PROCESS_NAME_FORMAT,
    PROCESS_QUERY_LIMITED_INFORMATION,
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

#[link(name = "ntdll")]
unsafe extern "system" {
    fn RtlGetVersion(version: *mut OSVERSIONINFOW) -> i32;
}

pub fn ensure_supported_windows10() -> Result<(), AppError> {
    let mut version = OSVERSIONINFOW {
        dwOSVersionInfoSize: std::mem::size_of::<OSVERSIONINFOW>() as u32,
        ..Default::default()
    };
    let status = unsafe { RtlGetVersion(&mut version) };
    if status < 0 || version.dwMajorVersion < 10 {
        return Err(AppError::new(
            ErrorCode::ValidationFailed,
            ErrorStage::Privilege,
            "澄流仅支持 Windows 10 及更高版本（x64），已停止启动",
        ));
    }
    Ok(())
}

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

unsafe fn token_user_sid_string(token: HANDLE) -> Result<String, AppError> {
    let mut needed = 0u32;
    let _ = GetTokenInformation(token, TokenUser, None, 0, &mut needed);
    if needed == 0 {
        return Err(AppError::new(
            ErrorCode::IpcAuthFailed,
            ErrorStage::Privilege,
            "无法获取当前用户 SID 缓冲区大小",
        ));
    }

    let mut buf = vec![0u8; needed as usize];
    GetTokenInformation(
        token,
        TokenUser,
        Some(buf.as_mut_ptr().cast()),
        needed,
        &mut needed,
    )
    .map_err(|_| {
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
        let result = token_user_sid_string(token);
        let _ = CloseHandle(token);
        result
    }
}

pub(crate) fn named_pipe_client_user_sid(pipe_handle: HANDLE) -> Result<String, AppError> {
    unsafe {
        ImpersonateNamedPipeClient(pipe_handle).map_err(|_| {
            AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法模拟管道客户端以核验用户身份",
            )
        })?;
        let result = (|| {
            let mut token = HANDLE::default();
            OpenThreadToken(GetCurrentThread(), TOKEN_QUERY, true, &mut token).map_err(|_| {
                AppError::new(
                    ErrorCode::IpcAuthFailed,
                    ErrorStage::Privilege,
                    "无法读取管道客户端用户令牌",
                )
            })?;
            let result = token_user_sid_string(token);
            let _ = CloseHandle(token);
            result
        })();
        RevertToSelf().map_err(|_| {
            AppError::new(
                ErrorCode::IpcAuthFailed,
                ErrorStage::Privilege,
                "无法恢复服务进程身份",
            )
        })?;
        result
    }
}

/// Validate a SID string before interpolating into an SDDL descriptor.
fn validate_sid_syntax(sid: &str) -> Result<(), AppError> {
    let valid = sid.starts_with("S-1-")
        && sid.len() <= 128
        && sid
            .chars()
            .all(|c| c.is_ascii_digit() || c == 'S' || c == '-');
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
pub fn create_restricted_named_pipe(pipe_name: &str, owner_sid: &str) -> Result<HANDLE, AppError> {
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
pub fn verify_pipe_client(pipe_handle: HANDLE, expected_pid: Option<u32>) -> Result<u32, AppError> {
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

/// An opened client process handle used for all identity checks.
///
/// Holding one handle for the whole verification closes the PID-reuse window that
/// exists when a PID is re-resolved separately for each query.
pub struct ClientProcessHandle(HANDLE);

impl ClientProcessHandle {
    /// Open the process behind the given PID for limited query access.
    pub fn open(pid: u32) -> Result<Self, AppError> {
        let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) }
            .map_err(|_| {
                AppError::new(
                    ErrorCode::IpcAuthFailed,
                    ErrorStage::Privilege,
                    "无法打开对端进程句柄进行身份核验",
                )
            })?;
        Ok(Self(handle))
    }

    /// Full Win32 executable path of this process.
    pub fn image_path(&self) -> Result<PathBuf, AppError> {
        unsafe {
            let mut buf = vec![0u16; 1024];
            let mut size = buf.len() as u32;
            QueryFullProcessImageNameW(
                self.0,
                PROCESS_NAME_FORMAT(0),
                PWSTR(buf.as_mut_ptr()),
                &mut size,
            )
            .map_err(|_| {
                AppError::new(
                    ErrorCode::IpcAuthFailed,
                    ErrorStage::Privilege,
                    "无法读取对端进程镜像路径",
                )
            })?;
            Ok(PathBuf::from(String::from_utf16_lossy(
                &buf[..size as usize],
            )))
        }
    }

    /// Mandatory Integrity Level RID of this process (e.g. 0x2000 = Medium).
    pub fn integrity_rid(&self) -> Result<u32, AppError> {
        unsafe {
            let mut token = HANDLE::default();
            OpenProcessToken(self.0, TOKEN_QUERY, &mut token).map_err(|_| {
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
}

impl Drop for ClientProcessHandle {
    fn drop(&mut self) {
        unsafe {
            let _ = CloseHandle(self.0);
        }
    }
}

/// Query the full Win32 executable path of a running process by PID.
pub fn query_process_image_path(pid: u32) -> Result<PathBuf, AppError> {
    ClientProcessHandle::open(pid)?.image_path()
}

/// Query the Mandatory Integrity Level RID of a running process (e.g. 0x2000 = Medium).
pub fn query_process_integrity_rid(pid: u32) -> Result<u32, AppError> {
    ClientProcessHandle::open(pid)?.integrity_rid()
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
) -> Result<(), AppError> {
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

    // Resolve the PID once and keep a single handle for every following check so a
    // PID reused between queries cannot be substituted mid-verification.
    let client = ClientProcessHandle::open(client_pid)?;

    let integrity = client.integrity_rid()?;
    if integrity < SECURITY_MANDATORY_MEDIUM_RID {
        return Err(AppError::new(
            ErrorCode::IpcAuthFailed,
            ErrorStage::Privilege,
            "拒绝低完整性或沙箱进程连接到 TUN 服务",
        ));
    }

    let actual_exe = client.image_path()?;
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

    Ok(())
}

/// Protected DACL for the elevated runtime directory under %ProgramData%:
/// only SYSTEM and Built-in Administrators may write. Inheritance is blocked so a
/// pre-created directory with a permissive inherited ACL cannot stay writable.
pub const PROTECTED_ROOT_SDDL: &str = "D:P(A;OICI;GA;;;SY)(A;OICI;GA;;;BA)";

/// Access bits that would let a non-privileged principal tamper with protected state.
const UNSAFE_WRITE_MASK: u32 = FILE_WRITE_DATA.0
    | FILE_APPEND_DATA.0
    | WRITE_DAC.0
    | WRITE_OWNER.0
    | 0x0001_0000 // DELETE
    | 0x0000_0080 // FILE_DELETE_CHILD
    | 0x4000_0000 // GENERIC_WRITE
    | 0x1000_0000; // GENERIC_ALL

fn protected_root_error() -> AppError {
    AppError::new(
        ErrorCode::CoreIntegrityFailed,
        ErrorStage::Privilege,
        "受保护运行目录的访问控制不安全，拒绝使用",
    )
}

/// Report whether the current process token is elevated (full administrator token).
pub fn is_process_elevated() -> bool {
    unsafe {
        let mut token = HANDLE::default();
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token).is_err() {
            return false;
        }
        let mut elevation = TOKEN_ELEVATION::default();
        let mut needed = 0u32;
        let ok = GetTokenInformation(
            token,
            TokenElevation,
            Some((&mut elevation as *mut TOKEN_ELEVATION).cast()),
            std::mem::size_of::<TOKEN_ELEVATION>() as u32,
            &mut needed,
        );
        let _ = CloseHandle(token);
        ok.is_ok() && elevation.TokenIsElevated != 0
    }
}
/// Enable SeTakeOwnershipPrivilege so an elevated helper can repair ownership of a
/// directory that a non-privileged user created before the service existed.
unsafe fn enable_take_ownership() {
    let mut token = HANDLE::default();
    if OpenProcessToken(
        GetCurrentProcess(),
        TOKEN_QUERY | TOKEN_ADJUST_PRIVILEGES,
        &mut token,
    )
    .is_err()
    {
        return;
    }
    let mut luid = LUID::default();
    if LookupPrivilegeValueW(PCWSTR::null(), SE_TAKE_OWNERSHIP_NAME, &mut luid).is_err() {
        let _ = CloseHandle(token);
        return;
    }
    let privileges = TOKEN_PRIVILEGES {
        PrivilegeCount: 1,
        Privileges: [LUID_AND_ATTRIBUTES {
            Luid: luid,
            Attributes: SE_PRIVILEGE_ENABLED,
        }],
    };
    let _ = AdjustTokenPrivileges(token, false, Some(&privileges), 0, None, None);
    let _ = CloseHandle(token);
}

/// Owned buffer holding a well-known SID so the pointer stays valid for the caller.
///
/// `CreateWellKnownSid` writes into caller-provided storage, so returning a bare
/// `PSID` that points into a function-local buffer would dangle once the function
/// returns. Keeping the buffer alive here avoids that use-after-free.
struct OwnedWellKnownSid {
    buf: [u8; 68],
}

impl OwnedWellKnownSid {
    unsafe fn new(kind: WELL_KNOWN_SID_TYPE) -> Result<Self, AppError> {
        let mut buf = [0u8; 68];
        let mut size = buf.len() as u32;
        let sid = PSID(buf.as_mut_ptr().cast());
        CreateWellKnownSid(kind, None, Some(sid), &mut size).map_err(|_| protected_root_error())?;
        Ok(Self { buf })
    }

    fn as_psid(&self) -> PSID {
        PSID(self.buf.as_ptr().cast_mut().cast())
    }
}

/// Create (or re-secure) `path` with `PROTECTED_ROOT_SDDL`.
/// Safe to call on an existing directory: it repairs a permissive inherited ACL
/// instead of failing, then verifies the result. Reassigning ownership to SYSTEM is
/// best effort; `verify_protected_directory` is the gate that refuses an unsafe root.
pub fn harden_protected_directory(path: &Path) -> Result<(), AppError> {
    reject_reparse_points(path)?;
    let wide = to_wide_null(path.as_os_str());

    unsafe {
        let sd = OwnedSecurityDescriptor::from_sddl(PROTECTED_ROOT_SDDL)?;
        let sa = SECURITY_ATTRIBUTES {
            nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: sd.as_raw().0,
            bInheritHandle: false.into(),
        };
        // Succeeds when absent; ERROR_ALREADY_EXISTS is expected on later runs.
        let _ = CreateDirectoryW(PCWSTR(wide.as_ptr()), Some(&sa));

        let mut dacl: *mut ACL = std::ptr::null_mut();
        let mut dacl_present = windows::core::BOOL::default();
        let mut dacl_defaulted = windows::core::BOOL::default();
        GetSecurityDescriptorDacl(
            sd.as_raw(),
            &mut dacl_present,
            &mut dacl,
            &mut dacl_defaulted,
        )
        .map_err(|_| protected_root_error())?;

        // Apply the protected DACL on its own. Combining it with an owner change makes
        // the whole call fail when ownership cannot be reassigned, which would leave a
        // pre-existing permissive ACL untouched.
        let dacl_status = SetNamedSecurityInfoW(
            PCWSTR(wide.as_ptr()),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
            None,
            None,
            Some(dacl),
            None,
        );
        if dacl_status != ERROR_SUCCESS {
            return Err(protected_root_error());
        }

        // Best effort: reclaim ownership from a non-privileged user who pre-created the
        // directory. Failure is not fatal — verify_protected_directory below refuses an
        // unsafe directory, so this only decides recovery versus fail-closed.
        enable_take_ownership();
        if let Ok(system_sid) = OwnedWellKnownSid::new(WinLocalSystemSid) {
            let _ = SetNamedSecurityInfoW(
                PCWSTR(wide.as_ptr()),
                SE_FILE_OBJECT,
                OWNER_SECURITY_INFORMATION,
                Some(system_sid.as_psid()),
                None,
                None,
                None,
            );
        }
    }

    verify_protected_directory(path)
}

/// Reject a protected directory owned by, or writable by, a non-privileged principal.
pub fn verify_protected_directory(path: &Path) -> Result<(), AppError> {
    reject_reparse_points(path)?;
    let wide = to_wide_null(path.as_os_str());

    unsafe {
        let mut owner = PSID::default();
        let mut dacl: *mut ACL = std::ptr::null_mut();
        let mut sd = PSECURITY_DESCRIPTOR::default();
        let status = GetNamedSecurityInfoW(
            PCWSTR(wide.as_ptr()),
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            Some(&mut owner),
            None,
            Some(&mut dacl),
            None,
            &mut sd,
        );
        if status != ERROR_SUCCESS {
            return Err(protected_root_error());
        }

        let result = (|| {
            if !IsWellKnownSid(owner, WinLocalSystemSid).as_bool()
                && !IsWellKnownSid(owner, WinBuiltinAdministratorsSid).as_bool()
            {
                return Err(protected_root_error());
            }
            // A NULL DACL grants everyone full access.
            if dacl.is_null() {
                return Err(protected_root_error());
            }

            let mut info = ACL_SIZE_INFORMATION::default();
            GetAclInformation(
                dacl,
                (&mut info as *mut ACL_SIZE_INFORMATION).cast(),
                std::mem::size_of::<ACL_SIZE_INFORMATION>() as u32,
                AclSizeInformation,
            )
            .map_err(|_| protected_root_error())?;

            for index in 0..info.AceCount {
                let mut ace: *mut core::ffi::c_void = std::ptr::null_mut();
                GetAce(dacl, index, &mut ace).map_err(|_| protected_root_error())?;
                if ace.is_null() {
                    return Err(protected_root_error());
                }
                let header = &*(ace as *const ACE_HEADER);
                // Only allow-entries grant access; deny entries are always safe.
                if u32::from(header.AceType) != 0 {
                    continue;
                }
                let allowed = &*(ace as *const ACCESS_ALLOWED_ACE);
                if allowed.Mask & UNSAFE_WRITE_MASK == 0 {
                    continue;
                }
                let sid = PSID((&allowed.SidStart as *const u32).cast_mut().cast());
                if !IsWellKnownSid(sid, WinLocalSystemSid).as_bool()
                    && !IsWellKnownSid(sid, WinBuiltinAdministratorsSid).as_bool()
                {
                    return Err(protected_root_error());
                }
            }
            Ok(())
        })();

        let _ = LocalFree(Some(HLOCAL(sd.0.cast())));
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_directory_owned_by_non_privileged_principal() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("loose");
        std::fs::create_dir_all(&path).unwrap();
        // A temp directory inherits a permissive ACL granting write access to
        // non-privileged principals, so verification must refuse it.
        assert!(verify_protected_directory(&path).is_err());
    }

    #[test]
    fn windows_10_version_gate_accepts_supported_hosts() {
        ensure_supported_windows10().unwrap();
    }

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
    fn hardens_and_verifies_when_elevated() {
        if !is_process_elevated() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("protected");
        harden_protected_directory(&path).unwrap();
        verify_protected_directory(&path).unwrap();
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
