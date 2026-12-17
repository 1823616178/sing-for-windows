pub mod dpapi;
pub mod elevation;
pub mod pipe_client;
pub mod service_client;
pub mod storage;

pub use dpapi::{protect_current_user, unprotect_current_user};
pub use elevation::{
    is_tun_service_available, launch_helper, launch_helper_with_privilege,
    try_connect_tun_service, HelperLaunchMode, LaunchedHelper,
};
pub use pipe_client::HelperPipeClient;
pub use chengliu_windows_helper::win_sec::ensure_supported_windows10;
pub use storage::{
    EphemeralHandoffFile, ProfileRevisionRecord, ProfileStore, StoredIndex, StoredProfileRecord,
};

/// Only a process with no Windows package identity can be updated by MSI.
/// If Windows cannot identify the process, keep the installer disabled.
pub fn supports_msi_update() -> bool {
    use windows::Win32::Foundation::APPMODEL_ERROR_NO_PACKAGE;
    use windows::Win32::Storage::Packaging::Appx::GetCurrentPackageFullName;
    let mut length = 0;
    unsafe { GetCurrentPackageFullName(&mut length, None) == APPMODEL_ERROR_NO_PACKAGE }
}
