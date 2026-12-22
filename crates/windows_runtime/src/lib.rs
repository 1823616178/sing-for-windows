pub mod dpapi;
pub mod elevation;
pub mod pipe_client;
pub mod service_client;
pub mod storage;
pub mod win_apps;

pub use dpapi::{protect_current_user, unprotect_current_user};
pub use elevation::{
    is_tun_service_available, launch_helper, launch_helper_with_privilege,
    try_connect_tun_service, HelperLaunchMode, LaunchedHelper,
};
pub use pipe_client::HelperPipeClient;
pub use chengliu_windows_helper::session::purge_profile_caches_in_dir;
pub use chengliu_windows_helper::win_sec::ensure_supported_windows10;
pub use storage::{
    EphemeralHandoffFile, ProfileRevisionRecord, ProfileStore, StoredIndex, StoredProfileRecord,
};
pub use win_apps::discover_windows_apps;

// The marker lives beside the executable, independent of the working directory.
fn portable_data_dir(directory: &std::path::Path) -> Option<std::path::PathBuf> {
    directory
        .join("chengliu.portable")
        .is_file()
        .then(|| directory.join("ChengliuData"))
}

fn uses_msi_channel(directory: &std::path::Path) -> bool {
    ["chengliu.portable", "chengliu.setup"]
        .iter()
        .all(|name| matches!(directory.join(name).try_exists(), Ok(false)))
}

/// Never install an MSI over the portable, standalone Setup or packaged edition.
pub fn supports_msi_update() -> bool {
    use windows::Win32::Foundation::APPMODEL_ERROR_NO_PACKAGE;
    use windows::Win32::Storage::Packaging::Appx::GetCurrentPackageFullName;
    let Ok(exe) = std::env::current_exe() else {
        return false;
    };
    if !exe.parent().is_some_and(uses_msi_channel) {
        return false;
    }
    let mut length = 0;
    unsafe { GetCurrentPackageFullName(&mut length, None) == APPMODEL_ERROR_NO_PACKAGE }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn desktop_editions_keep_data_and_upgrade_channels_separate() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path();
        assert!(uses_msi_channel(dir));
        assert_eq!(portable_data_dir(dir), None);
        std::fs::write(dir.join("chengliu.setup"), b"setup").unwrap();
        assert!(!uses_msi_channel(dir));
        assert_eq!(portable_data_dir(dir), None);
        std::fs::remove_file(dir.join("chengliu.setup")).unwrap();
        std::fs::write(dir.join("chengliu.portable"), b"portable").unwrap();
        assert!(!uses_msi_channel(dir));
        assert_eq!(portable_data_dir(dir), Some(dir.join("ChengliuData")));
    }
}
