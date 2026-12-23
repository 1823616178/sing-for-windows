mod service;

#[cfg(windows)]
mod ui;

#[cfg(not(windows))]
fn main() {
    eprintln!("chengliu-win32 仅用于 32 位 Windows（Win32 桌面客户端预览）。");
    std::process::exit(1);
}

#[cfg(windows)]
#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() {
    use std::path::PathBuf;
    use windows::core::{w, PCWSTR};
    use windows::Win32::Foundation::GetLastError;
    use windows::Win32::System::Threading::CreateMutexW;
    use windows::Win32::UI::WindowsAndMessaging::{MessageBoxW, MB_OK};

    let mut data_dir: Option<PathBuf> = None;
    let mut smoke_exit_ms: Option<u32> = None;
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--data-dir" if i + 1 < args.len() => {
                data_dir = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--smoke-exit-after-ms" if i + 1 < args.len() => {
                smoke_exit_ms = args[i + 1].parse::<u32>().ok().filter(|v| *v >= 200);
                i += 2;
            }
            _ => {
                i += 1;
            }
        }
    }

    let root = data_dir.unwrap_or_else(service::default_data_dir);
    let root_key = root.to_string_lossy().to_lowercase();
    let hash = fnv1a64(root_key.as_bytes());
    let mutex_name = format!("Local\\ChengliuWin32Preview-{hash:016x}");
    let wide_name: Vec<u16> = mutex_name
        .encode_utf16()
        .chain(std::iter::once(0))
        .collect();
    let mutex_ok = unsafe {
        CreateMutexW(None, false, PCWSTR(wide_name.as_ptr())).is_ok()
            && GetLastError() != windows::Win32::Foundation::ERROR_ALREADY_EXISTS
    };
    if !mutex_ok {
        unsafe {
            let _ = MessageBoxW(
                None,
                w!("同一数据目录下的澄流 32 位预览客户端已经在运行。"),
                w!("澄流 32 位预览"),
                MB_OK,
            );
        }
        std::process::exit(2);
    }

    let (svc, _rt_guard) = match service::init_service(&root).await {
        Ok(pair) => pair,
        Err(msg) => {
            let caption = wide_null_local("澄流 32 位预览启动失败");
            let body = wide_null_local(&msg);
            unsafe {
                let _ = MessageBoxW(None, PCWSTR(body.as_ptr()), PCWSTR(caption.as_ptr()), MB_OK);
            }
            std::process::exit(3);
        }
    };

    let initial_snap = svc.get_snapshot();
    let initial_notice = if !initial_snap.core.verified {
        format!(
            "代理内核尚未安装。请点击「安装/更新内核」（官方 sing-box v{}，{} 内核，校验 SHA-256 后安装）。",
            initial_snap.core.target_version, initial_snap.core.target_arch
        )
    } else if initial_snap.profiles.is_empty() {
        "内核已就绪。请在上方粘贴订阅 URL 后点击「导入订阅」，或拖入 sing-box 的 .json 配置文件。"
            .to_string()
    } else {
        "就绪。当前为系统代理模式（32 位第一阶段，TUN 未启用）。".to_string()
    };

    let data_for_ui = root.clone();
    let rt_handle = tokio::runtime::Handle::current();
    let code = tokio::task::spawn_blocking(move || {
        ui::run_ui(svc, rt_handle, data_for_ui, initial_notice, smoke_exit_ms)
    })
    .await
    .unwrap_or(99);
    std::process::exit(code);
}

#[cfg(windows)]
fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf29ce484222325;
    for b in bytes {
        hash ^= u64::from(*b);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}

#[cfg(windows)]
fn wide_null_local(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}
