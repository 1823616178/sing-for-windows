use chengliu_windows_helper::pipe_server::{run_pipe_server, PipeServerConfig};
use chengliu_windows_helper::session::HelperController;
use chengliu_windows_helper::win_sec::{
    current_user_sid_string, ensure_supported_windows10, harden_dll_search,
    ignore_ctrl_break_in_helper, reject_reparse_points,
};
use chengliu_windows_helper::win_service::{configure_service_acl, run_windows_service};
use std::fs;
use std::path::PathBuf;
use std::process::ExitCode;

// Service mode builds its own runtime inside Windows ServiceMain; per-session UAC /
// LocalProxy mode enters the single-client pipe server loop directly.
fn main() -> ExitCode {
    if ensure_supported_windows10().is_err() {
        return ExitCode::from(12);
    }
    harden_dll_search();
    ignore_ctrl_break_in_helper();

    let args: Vec<String> = std::env::args().collect();
    if args.len() == 4 && args[1] == "--watch-local-proxy" {
        return match chengliu_windows_helper::session::watch_local_proxy(
            std::path::Path::new(&args[2]), &args[3],
        ) {
            Ok(()) => ExitCode::SUCCESS,
            Err(_) => ExitCode::from(13),
        };
    }
    if args.len() == 2 {
        match args[1].as_str() {
            "--service" => {
                return match run_windows_service() {
                    Ok(()) => ExitCode::SUCCESS,
                    Err(_) => ExitCode::from(10),
                };
            }
            "--configure-service-acl" => {
                return match configure_service_acl() {
                    Ok(()) => ExitCode::SUCCESS,
                    Err(_) => ExitCode::from(11),
                };
            }
            _ => return ExitCode::from(2),
        }
    }

    let Ok(runtime) = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
    else {
        return ExitCode::from(1);
    };
    runtime.block_on(run_ephemeral_helper(args))
}

async fn run_ephemeral_helper(args: Vec<String>) -> ExitCode {
    let mut pipe_name: Option<String> = None;
    let mut session_id: Option<String> = None;
    let mut nonce_file: Option<PathBuf> = None;
    let mut owner_sid: Option<String> = None;
    let mut expected_pid: Option<u32> = None;
    let mut protected_root: Option<PathBuf> = None;

    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--pipe" if i + 1 < args.len() => {
                pipe_name = Some(args[i + 1].clone());
                i += 2;
            }
            "--session-id" if i + 1 < args.len() => {
                session_id = Some(args[i + 1].clone());
                i += 2;
            }
            "--nonce-file" if i + 1 < args.len() => {
                nonce_file = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--owner-sid" if i + 1 < args.len() => {
                owner_sid = Some(args[i + 1].clone());
                i += 2;
            }
            "--expected-pid" if i + 1 < args.len() => {
                expected_pid = args[i + 1].parse().ok();
                i += 2;
            }
            "--protected-root" if i + 1 < args.len() => {
                protected_root = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            _ => {
                // Reject unknown CLI arguments (helper only accepts a fixed bounded interface).
                return ExitCode::from(2);
            }
        }
    }

    let (Some(pipe_name), Some(session_id), Some(nonce_file)) =
        (pipe_name, session_id, nonce_file)
    else {
        return ExitCode::from(2);
    };

    if !pipe_name.starts_with(r"\\.\pipe\chengliu-helper-") {
        return ExitCode::from(3);
    }

    if reject_reparse_points(&nonce_file).is_err() {
        return ExitCode::from(4);
    }
    let nonce_hex = match fs::read_to_string(&nonce_file) {
        Ok(s) => s.trim().to_string(),
        Err(_) => return ExitCode::from(5),
    };
    let _ = fs::remove_file(&nonce_file);

    if nonce_hex.len() < 32 {
        return ExitCode::from(6);
    }

    let sid = match owner_sid {
        Some(s) => s,
        None => match current_user_sid_string() {
            Ok(s) => s,
            Err(_) => return ExitCode::from(7),
        },
    };

    let root = protected_root.unwrap_or_else(HelperController::default_protected_root);

    match run_pipe_server(PipeServerConfig {
        pipe_name,
        session_id,
        nonce_hex,
        owner_sid: sid,
        expected_pid,
        protected_root: root,
    })
    .await
    {
        Ok(()) => ExitCode::SUCCESS,
        Err(_) => ExitCode::from(1),
    }
}
