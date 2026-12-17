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
pub use storage::{ProfileRevisionRecord, ProfileStore, StoredIndex, StoredProfileRecord};
