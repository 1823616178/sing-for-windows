#![cfg(windows)]

use chengliu_app::{AppConfig, AppService, KernelRuntime, WindowsKernelRuntime};
use chengliu_contract::{
    AppSnapshot, ConnectionPhase, LocalProxyRoutingMode, ProxyMode, UserPreferences,
};
use chengliu_core_dist::{current_manifest, download_official_zip, version_install_dir};
use chengliu_windows_runtime::{HelperLaunchMode, ProfileStore};
use serde_json::json;
use std::io::{Read, Write};
use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4, TcpListener, TcpStream};
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};
use tokio::time::sleep;
use windows::core::PCWSTR;
use windows::Win32::Foundation::{CloseHandle, ERROR_SUCCESS, STILL_ACTIVE};
use windows::Win32::System::Registry::{
    RegCloseKey, RegOpenKeyExW, RegQueryValueExW, HKEY, HKEY_CURRENT_USER, KEY_READ,
};
use windows::Win32::System::Threading::{
    GetExitCodeProcess, OpenProcess, TerminateProcess, PROCESS_QUERY_LIMITED_INFORMATION,
    PROCESS_TERMINATE,
};

const CREATE_NO_WINDOW: u32 = 0x0800_0000;
const TEST_UUID: &str = "00000000-0000-4000-8000-000000000001";
const PROBE_PATH: &str = "/chengliu-smoke-probe";
const GROUP_TAG: &str = "节点选择";
const NODE1_TAG: &str = "节点一";
const NODE2_TAG: &str = "节点二";

#[path = "../../../tests/helper_binary.rs"]
mod helper_binary;

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

fn push_event(events: &Arc<Mutex<Vec<String>>>, msg: String) {
    if let Ok(mut g) = events.lock() {
        if g.len() >= 200 {
            g.remove(0);
        }
        g.push(msg);
    }
}

fn read_headers(stream: &mut TcpStream) -> std::io::Result<Vec<u8>> {
    let mut out = Vec::with_capacity(256);
    let mut byte = [0u8; 1];
    while out.len() < 16 * 1024 {
        stream.read_exact(&mut byte)?;
        out.push(byte[0]);
        if out.ends_with(b"\r\n\r\n") {
            return Ok(out);
        }
    }
    Err(std::io::Error::new(
        std::io::ErrorKind::InvalidData,
        "HTTP header block too large",
    ))
}

fn write_http_body(stream: &mut TcpStream, label: &str) -> std::io::Result<()> {
    let body = label.as_bytes();
    let head = format!(
        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(head.as_bytes())?;
    stream.write_all(body)?;
    stream.flush()
}

fn handle_marker_conn(
    mut stream: TcpStream,
    label: &str,
    count_probe: bool,
    hits: &AtomicUsize,
    events: &Arc<Mutex<Vec<String>>>,
) {
    let _ = stream.set_nonblocking(false);
    let _ = stream.set_read_timeout(Some(Duration::from_secs(8)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(8)));
    let Ok(head) = read_headers(&mut stream) else {
        push_event(events, format!("{label}: failed to read first headers"));
        return;
    };
    let is_probe = String::from_utf8_lossy(&head).contains(PROBE_PATH);
    let inner_probe = if head.starts_with(b"CONNECT ") {
        if stream
            .write_all(b"HTTP/1.1 200 Connection established\r\n\r\n")
            .is_err()
        {
            push_event(events, format!("{label}: failed to send CONNECT 200"));
            return;
        }
        match read_headers(&mut stream) {
            Ok(inner) => {
                let found = String::from_utf8_lossy(&inner).contains(PROBE_PATH);
                push_event(events, format!("{label}: CONNECT read inner probe={found}"));
                found
            }
            Err(e) => {
                push_event(events, format!("{label}: inner headers err {e}"));
                false
            }
        }
    } else {
        is_probe
    };

    if inner_probe {
        if count_probe {
            hits.fetch_add(1, Ordering::SeqCst);
        }
        push_event(events, format!("{label}: serving marker body"));
        let _ = write_http_body(&mut stream, label);
    } else {
        push_event(events, format!("{label}: non-probe request ignored/closed"));
    }
}

struct MarkerServer {
    port: u16,
    hits: Arc<AtomicUsize>,
    events: Arc<Mutex<Vec<String>>>,
    stop: Arc<AtomicBool>,
    handle: Option<thread::JoinHandle<()>>,
}

impl MarkerServer {
    fn start(label: &str, count_probe: bool) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let port = listener.local_addr().unwrap().port();
        let hits = Arc::new(AtomicUsize::new(0));
        let events = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let label_owned = label.to_string();
        let handle = {
            let hits_bg = Arc::clone(&hits);
            let events_bg = Arc::clone(&events);
            let stop_bg = Arc::clone(&stop);
            thread::spawn(move || {
                while !stop_bg.load(Ordering::SeqCst) {
                    match listener.accept() {
                        Ok((stream, _)) => {
                            let hits_c = Arc::clone(&hits_bg);
                            let events_c = Arc::clone(&events_bg);
                            let lbl = label_owned.clone();
                            thread::spawn(move || {
                                handle_marker_conn(stream, &lbl, count_probe, &hits_c, &events_c)
                            });
                        }
                        Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                            thread::sleep(Duration::from_millis(20));
                        }
                        Err(_) => break,
                    }
                }
            })
        };
        Self {
            port,
            hits,
            events,
            stop,
            handle: Some(handle),
        }
    }

    fn count(&self) -> usize {
        self.hits.load(Ordering::SeqCst)
    }

    fn events_text(&self) -> Vec<String> {
        self.events.lock().map(|g| g.clone()).unwrap_or_default()
    }
}

impl Drop for MarkerServer {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

struct UpstreamNode {
    child: Option<Child>,
    marker: MarkerServer,
    vless_port: u16,
    dir: tempfile::TempDir,
}

impl UpstreamNode {
    fn start(exe: &Path, label: &str) -> Self {
        let marker = MarkerServer::start(label, true);
        let vless_port = free_port();
        let dir = tempfile::tempdir().unwrap();
        let cfg = json!({
            "log": {"level": "warn"},
            "inbounds": [{
                "type": "vless",
                "tag": "in",
                "listen": "127.0.0.1",
                "listen_port": vless_port,
                "users": [{"name": "smoke", "uuid": TEST_UUID}]
            }],
            "outbounds": [{
                "type": "http",
                "tag": "marker",
                "server": "127.0.0.1",
                "server_port": marker.port
            }],
            "route": {"final": "marker"}
        });
        let cfg_path = dir.path().join("upstream.json");
        std::fs::write(&cfg_path, serde_json::to_vec_pretty(&cfg).unwrap()).unwrap();
        let stdout_file = std::fs::File::create(dir.path().join("stdout.log")).unwrap();
        let stderr_file = std::fs::File::create(dir.path().join("stderr.log")).unwrap();
        let child = Command::new(exe)
            .arg("run")
            .arg("-c")
            .arg(&cfg_path)
            .current_dir(exe.parent().unwrap())
            .stdin(Stdio::null())
            .stdout(Stdio::from(stdout_file))
            .stderr(Stdio::from(stderr_file))
            .creation_flags(CREATE_NO_WINDOW)
            .spawn()
            .expect("spawn upstream sing-box process");
        let node = Self {
            child: Some(child),
            marker,
            vless_port,
            dir,
        };
        assert!(
            port_listening_within(vless_port, Duration::from_secs(15)),
            "upstream sing-box did not listen on {vless_port}"
        );
        node
    }

    fn vless_port(&self) -> u16 {
        self.vless_port
    }

    fn marker_hits(&self) -> usize {
        self.marker.count()
    }

    fn diag_logs(&self) -> String {
        let p = self.dir.path();
        format!(
            "stdout={}\nstderr={}\nmarker_events={:?}",
            std::fs::read_to_string(p.join("stdout.log")).unwrap_or_default(),
            std::fs::read_to_string(p.join("stderr.log")).unwrap_or_default(),
            self.marker.events_text()
        )
    }
}

impl Drop for UpstreamNode {
    fn drop(&mut self) {
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

fn port_listening_within(port: u16, timeout: Duration) -> bool {
    let addr = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST, port));
    let deadline = Instant::now() + timeout;
    loop {
        if TcpStream::connect_timeout(&addr, Duration::from_millis(300)).is_ok() {
            return true;
        }
        if Instant::now() >= deadline {
            return false;
        }
        thread::sleep(Duration::from_millis(100));
    }
}

fn port_is_accepting(port: u16) -> bool {
    let addr = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST, port));
    TcpStream::connect_timeout(&addr, Duration::from_millis(300)).is_ok()
}

async fn ensure_cached_official_zip() -> PathBuf {
    let manifest = current_manifest();
    let repo_cache = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../target/core-cache")
        .join(manifest.zip_name);
    if repo_cache.is_file() {
        return repo_cache;
    }
    let cache_dir = std::env::temp_dir().join("chengliu-m0-official-cache");
    std::fs::create_dir_all(&cache_dir).unwrap();
    let zip_path = cache_dir.join(manifest.zip_name);
    if !zip_path.is_file() {
        download_official_zip(manifest, &zip_path, |_, _| {})
            .await
            .unwrap_or_else(|e| {
                panic!(
                    "download official core {} failed: {}",
                    manifest.zip_name, e.user_message
                )
            });
    }
    zip_path
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct ProxyRegistryState {
    enable: u32,
    server: Option<String>,
}

fn wide_null(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

fn read_proxy_registry() -> ProxyRegistryState {
    unsafe {
        let subkey = wide_null(r"Software\Microsoft\Windows\CurrentVersion\Internet Settings");
        let mut key = HKEY::default();
        let status = RegOpenKeyExW(
            HKEY_CURRENT_USER,
            PCWSTR(subkey.as_ptr()),
            Some(0),
            KEY_READ,
            &mut key,
        );
        assert_eq!(status, ERROR_SUCCESS, "open Internet Settings failed");
        let mut enable = 0u32;
        let mut dword_size = std::mem::size_of::<u32>() as u32;
        let enable_name = wide_null("ProxyEnable");
        let st1 = RegQueryValueExW(
            key,
            PCWSTR(enable_name.as_ptr()),
            None,
            None,
            Some(&mut enable as *mut u32 as *mut u8),
            Some(&mut dword_size),
        );
        if st1 != ERROR_SUCCESS {
            enable = 0;
        }
        let mut buf = [0u16; 512];
        let mut size = (buf.len() * 2) as u32;
        let server_name = wide_null("ProxyServer");
        let st2 = RegQueryValueExW(
            key,
            PCWSTR(server_name.as_ptr()),
            None,
            None,
            Some(buf.as_mut_ptr() as *mut u8),
            Some(&mut size),
        );
        let server = if st2 == ERROR_SUCCESS && size >= 2 {
            let len = (size as usize / 2).saturating_sub(1);
            Some(String::from_utf16_lossy(&buf[..len]))
        } else {
            None
        };
        let _ = RegCloseKey(key);
        ProxyRegistryState { enable, server }
    }
}

fn read_proxy_via_reg_exe() -> String {
    let out = Command::new("reg.exe")
        .args([
            "query",
            r"HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings",
            "/v",
            "ProxyServer",
        ])
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .expect("run reg.exe query");
    String::from_utf8_lossy(&out.stdout).to_string()
}

fn is_pid_running(pid: u32) -> bool {
    unsafe {
        let Ok(h) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) else {
            return false;
        };
        let mut code = 0u32;
        let ok = GetExitCodeProcess(h, &mut code).is_ok() && code == STILL_ACTIVE.0 as u32;
        let _ = CloseHandle(h);
        ok
    }
}

fn force_kill_pid(pid: u32) {
    unsafe {
        if let Ok(h) = OpenProcess(PROCESS_TERMINATE, false, pid) {
            let _ = TerminateProcess(h, 1);
            let _ = CloseHandle(h);
        }
    }
}

fn pids_by_image_and_cmdline(image_name: &str, needle: &str) -> Vec<u32> {
    let script = format!(
        "Get-CimInstance Win32_Process -Filter \"Name = '{image_name}'\" | Where-Object {{ $_.CommandLine -like '*{needle}*' }} | Select-Object -ExpandProperty ProcessId"
    );
    let out = Command::new("powershell.exe")
        .args(["-NoProfile", "-NonInteractive", "-Command", &script])
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .expect("query process PID via powershell");
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(|l| l.trim().parse::<u32>().ok())
        .collect()
}

fn http_get_via_local_proxy(
    proxy_port: u16,
    host: &str,
    target_port: u16,
) -> Result<String, String> {
    let addr = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST, proxy_port));
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_secs(3))
        .map_err(|e| format!("connect local proxy: {e}"))?;
    stream.set_read_timeout(Some(Duration::from_secs(12))).ok();
    stream.set_write_timeout(Some(Duration::from_secs(10))).ok();
    let req = format!(
        "GET http://{host}:{target_port}{PROBE_PATH} HTTP/1.1\r\nHost: {host}:{target_port}\r\nConnection: close\r\nUser-Agent: chengliu-smoke\r\n\r\n"
    );
    stream
        .write_all(req.as_bytes())
        .map_err(|e| format!("write proxy request: {e}"))?;
    let mut buf = Vec::new();
    stream
        .read_to_end(&mut buf)
        .map_err(|e| format!("read proxy response: {e}"))?;
    let text = String::from_utf8_lossy(&buf);
    let Some((head, body)) = text.split_once("\r\n\r\n") else {
        return Err(format!("malformed HTTP response: {text:?}"));
    };
    if !head.starts_with("HTTP/1.1 200") && !head.starts_with("HTTP/1.0 200") {
        return Err(format!("non-200 response: {head}"));
    }
    Ok(body.trim().to_string())
}

fn fetch_body_retry(
    proxy_port: u16,
    host: &str,
    target_port: u16,
    expected: &str,
) -> Result<(), String> {
    let mut last = String::from("no attempt succeeded");
    for _ in 0..20 {
        match http_get_via_local_proxy(proxy_port, host, target_port) {
            Ok(body) if body == expected => return Ok(()),
            Ok(body) => last = body,
            Err(e) => last = e,
        }
        thread::sleep(Duration::from_millis(200));
    }
    Err(format!(
        "expected body {expected:?} via proxy for {host}, last result: {last:?}"
    ))
}

fn build_client_config(vport1: u16, vport2: u16) -> serde_json::Value {
    json!({
        "log": {"level": "info"},
        "dns": {
            "servers": [{
                "type": "hosts",
                "tag": "hosts",
                "predefined": {
                    "probe.test": ["127.0.0.1"],
                    "rule-only.test": ["127.0.0.1"]
                }
            }],
            "final": "hosts"
        },
        "inbounds": [{
            "type": "mixed",
            "tag": "in",
            "listen": "127.0.0.1",
            "listen_port": 7890
        }],
        "outbounds": [
            {
                "type": "selector",
                "tag": GROUP_TAG,
                "outbounds": [NODE1_TAG, NODE2_TAG],
                "default": NODE1_TAG,
                "interrupt_exist_connections": true
            },
            {
                "type": "vless",
                "tag": NODE1_TAG,
                "server": "127.0.0.1",
                "server_port": vport1,
                "uuid": TEST_UUID
            },
            {
                "type": "vless",
                "tag": NODE2_TAG,
                "server": "127.0.0.1",
                "server_port": vport2,
                "uuid": TEST_UUID
            },
            {"type": "direct", "tag": "direct"}
        ],
        "route": {
            "rules": [
                {"action": "sniff"},
                {"domain": ["rule-only.test"], "outbound": "direct"}
            ],
            "final": GROUP_TAG
        }
    })
}

async fn wait_for_phase(
    svc: &AppService,
    expected: ConnectionPhase,
    timeout: Duration,
) -> AppSnapshot {
    let start = Instant::now();
    loop {
        let snap = svc.get_snapshot();
        if snap.phase == expected {
            return snap;
        }
        if expected != ConnectionPhase::Failed && snap.phase == ConnectionPhase::Failed {
            panic!(
                "session entered Failed instead of {expected:?}: last_error={:?}, startup_diag={:?}, recent_logs={:?}",
                snap.last_error,
                snap.startup_diagnostics.iter().map(|l| &l.message).collect::<Vec<_>>(),
                snap.logs.iter().rev().take(15).map(|l| &l.message).collect::<Vec<_>>()
            );
        }
        assert!(
            start.elapsed() < timeout,
            "timed out waiting for {expected:?}, current={:?}, last_error={:?}, logs={:?}",
            snap.phase,
            snap.last_error,
            snap.logs
                .iter()
                .rev()
                .take(15)
                .map(|l| &l.message)
                .collect::<Vec<_>>()
        );
        sleep(Duration::from_millis(150)).await;
    }
}

async fn start_clean_session(
    svc: &Arc<AppService>,
    profile_id: &str,
    revision: u64,
) -> (String, u16) {
    svc.connect(profile_id.to_string(), revision)
        .await
        .expect("connect returns op id");
    let snap = wait_for_phase(svc, ConnectionPhase::Connected, Duration::from_secs(45)).await;
    assert!(
        snap.system_proxy_active,
        "system proxy should be active after connect"
    );
    let sid = snap.session_id.clone().expect("session id when connected");
    let port = snap
        .active_local_proxy_port
        .expect("local proxy port when connected");
    (sid, port)
}

struct SmokeCleanup {
    svc: Arc<AppService>,
    rt: Arc<WindowsKernelRuntime>,
    protected_root: PathBuf,
}

impl Drop for SmokeCleanup {
    fn drop(&mut self) {
        let svc = Arc::clone(&self.svc);
        let rt = Arc::clone(&self.rt);
        let root = self.protected_root.clone();
        let _ = thread::spawn(move || {
            if let Ok(rt2) = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            {
                rt2.block_on(async {
                    let _ = tokio::time::timeout(Duration::from_secs(15), async {
                        if let Some(sid) = svc.get_snapshot().session_id {
                            let _ = rt.stop_session(&sid, "smoke_cleanup_drop").await;
                            let _ = svc.disconnect(Some(sid)).await;
                        }
                        if root.join("recovery.json").is_file() {
                            let _ = svc.recheck_recovery().await;
                        }
                    })
                    .await;
                });
            }
        })
        .join();
    }
}

fn make_service(
    store: &ProfileStore,
    helper_exe: &Path,
    protected_root: &Path,
) -> (Arc<AppService>, Arc<WindowsKernelRuntime>) {
    let rt = Arc::new(WindowsKernelRuntime::new(
        HelperLaunchMode::DirectForTests {
            helper_exe: helper_exe.to_path_buf(),
            protected_root: protected_root.to_path_buf(),
        },
        store.clone(),
    ));
    let svc = AppService::new(
        store.clone(),
        rt.clone(),
        AppConfig {
            allow_loopback_urls_for_tests: true,
            test_no_tun: false,
            ..Default::default()
        },
    )
    .unwrap();
    (svc, rt)
}

fn watchdog_pids_for_root(root_unique: &str) -> Vec<u32> {
    let script = format!(
        "Get-CimInstance Win32_Process -Filter \"Name = 'chengliu-helper.exe'\" | Where-Object {{ $_.CommandLine -like '*--watch-local-proxy*' -and $_.CommandLine -like '*{root_unique}*' }} | Select-Object -ExpandProperty ProcessId"
    );
    let out = Command::new("powershell.exe")
        .args(["-NoProfile", "-NonInteractive", "-Command", &script])
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .expect("query watchdog PID via powershell");
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(|l| l.trim().parse::<u32>().ok())
        .collect()
}

fn wait_pids_dead(pids: &[u32]) {
    for pid in pids {
        let deadline = Instant::now() + Duration::from_secs(10);
        while is_pid_running(*pid) && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(100));
        }
        assert!(!is_pid_running(*pid), "pid {pid} still running after kill");
    }
}

#[allow(clippy::too_many_arguments)]
async fn run_crash_case(
    store: &ProfileStore,
    helper_exe: &Path,
    protected_root: &Path,
    root_unique: &str,
    profile_id: &str,
    revision: u64,
    baseline: &ProxyRegistryState,
    kill_watchdog_first: bool,
) {
    let (svc, rt) = make_service(store, helper_exe, protected_root);
    svc.inspect_recovery().await.unwrap();
    let (sid, port) = start_clean_session(&svc, profile_id, revision).await;
    assert_eq!(read_proxy_registry().enable, 1);

    let wd_pids = watchdog_pids_for_root(root_unique);
    let helper_pids = pids_by_image_and_cmdline("chengliu-helper.exe", &sid)
        .into_iter()
        .filter(|p| !wd_pids.contains(p))
        .collect::<Vec<_>>();
    let kernel_pids = pids_by_image_and_cmdline("sing-box.exe", &sid);
    assert!(
        !helper_pids.is_empty(),
        "main helper pid not found for {sid}"
    );
    assert!(
        !kernel_pids.is_empty(),
        "session kernel pid not found for {sid}"
    );
    assert!(
        !wd_pids.is_empty(),
        "watchdog pid not found for root {root_unique}"
    );

    if kill_watchdog_first {
        for pid in &wd_pids {
            force_kill_pid(*pid);
        }
        wait_pids_dead(&wd_pids);
    }

    for pid in &helper_pids {
        force_kill_pid(*pid);
    }
    wait_pids_dead(&helper_pids);
    wait_pids_dead(&kernel_pids);

    if kill_watchdog_first {
        assert_eq!(
            read_proxy_registry().enable,
            1,
            "with watchdog dead too, system proxy must remain orphaned before recovery"
        );
    } else {
        let start = Instant::now();
        while read_proxy_registry().enable != baseline.enable
            && start.elapsed() < Duration::from_secs(6)
        {
            thread::sleep(Duration::from_millis(100));
        }
        assert_eq!(
            read_proxy_registry().enable,
            baseline.enable,
            "watchdog should auto-restore ProxyEnable after helper crash"
        );
    }
    assert!(
        protected_root.join("recovery.json").exists(),
        "watchdog leaves ledger for normal recovery; ledger must exist before recheck"
    );

    drop(svc);
    drop(rt);

    let (svc_rec, _rt_rec) = make_service(store, helper_exe, protected_root);
    let recovered = svc_rec
        .recheck_recovery()
        .await
        .expect("recheck recovery on fresh service");
    assert_eq!(recovered.phase, ConnectionPhase::Disconnected);
    assert!(
        recovered.recovery_items.is_empty(),
        "{:?}",
        recovered.recovery_items
    );
    assert!(!protected_root.join("recovery.json").exists());
    assert!(
        !port_is_accepting(port),
        "session kernel port must be closed after recovery"
    );
    let after_rec = read_proxy_registry();
    assert_eq!(after_rec.enable, baseline.enable);
    assert_eq!(after_rec.server, baseline.server);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "requires real sing-box, debug helper and temporary system proxy changes"]
async fn system_proxy_modes_traffic_exit_and_crash_recovery() {
    let manifest = current_manifest();
    if cfg!(target_arch = "x86") {
        assert_eq!(manifest.arch, "386");
        assert!(manifest.zip_name.contains("-windows-386"));
    }

    let tmp = tempfile::tempdir().unwrap();
    let protected_root = tmp.path().join("protected-root");
    let store = ProfileStore::new(tmp.path().join("user-store")).unwrap();
    let helper_exe = helper_binary::helper_binary_path().canonicalize().unwrap();

    let zip = ensure_cached_official_zip().await;
    let (svc, rt) = make_service(&store, &helper_exe, &protected_root);
    let core_info = svc
        .prepare_core_offline(zip.to_string_lossy().into_owned())
        .await
        .expect("prepare core offline");
    assert!(core_info.verified);
    assert_eq!(
        core_info.installed_arch.as_deref(),
        Some(manifest.platform_arch().as_str())
    );

    let kernel_exe = version_install_dir(&store.cores_dir(), manifest).join(manifest.binary_name);
    assert!(kernel_exe.is_file());

    let up1 = UpstreamNode::start(&kernel_exe, "UP1");
    let up2 = UpstreamNode::start(&kernel_exe, "UP2");
    let target = MarkerServer::start("DIRECT_TARGET", false);
    let target_port = target.port;

    let raw_cfg = build_client_config(up1.vless_port(), up2.vless_port());
    let raw_path = tmp.path().join("client-profile.json");
    std::fs::write(&raw_path, serde_json::to_vec_pretty(&raw_cfg).unwrap()).unwrap();
    let preview = svc
        .preview_import_file(
            raw_path.to_string_lossy().into_owned(),
            Some("smoke".into()),
        )
        .expect("preview import local json");
    assert!(
        preview.summary.can_activate,
        "blocking: {:?}",
        preview.summary.blocking_issues
    );
    let staged = svc
        .stage_rules(preview.preview_id, preview.raw_sha256, true)
        .await
        .expect("stage rules and run sing-box check");
    assert!(
        staged.kernel_check_passed,
        "{}",
        staged.kernel_check_message
    );
    let profile = svc
        .commit_profile(staged.staged_id, "smoke".into(), None, true)
        .expect("commit profile");
    let selector_tag = profile
        .selector_tag
        .clone()
        .unwrap_or_else(|| GROUP_TAG.to_string());

    let proxy_port = free_port();
    let baseline = read_proxy_registry();
    assert_eq!(
        baseline.enable, 0,
        "expected baseline system proxy disabled, found {baseline:?}"
    );

    svc.update_preferences(UserPreferences {
        proxy_mode: ProxyMode::LocalProxy,
        local_proxy_routing_mode: LocalProxyRoutingMode::Rule,
        local_proxy_port: proxy_port,
        auto_set_system_proxy: true,
        ..svc.get_snapshot().preferences
    })
    .unwrap();

    let cleanup1 = SmokeCleanup {
        svc: Arc::clone(&svc),
        rt: Arc::clone(&rt),
        protected_root: protected_root.clone(),
    };

    let (sid, active_port) = start_clean_session(&svc, &profile.id, profile.revision).await;
    assert_eq!(active_port, proxy_port);
    let reg_on = read_proxy_registry();
    assert_eq!(
        reg_on.enable, 1,
        "HKCU ProxyEnable must be 1 while connected"
    );
    assert!(
        reg_on
            .server
            .as_deref()
            .unwrap_or("")
            .contains(&format!("127.0.0.1:{proxy_port}")),
        "HKCU ProxyServer must point to local mixed port: {reg_on:?}"
    );
    let reg_exe_out = read_proxy_via_reg_exe();
    assert!(
        reg_exe_out.contains(&format!("127.0.0.1:{proxy_port}")),
        "reg.exe must also observe system proxy: {reg_exe_out}"
    );

    macro_rules! fetch_expect {
        ($port:expr, $host:expr, $target:expr, $expected:expr) => {
            if let Err(err) = fetch_body_retry($port, $host, $target, $expected) {
                let st = rt.query_status(&sid).await.ok();
                let lines = st.map(|s| s.recent_log_lines);
                panic!(
                    "{err}\n--- kernel recent_log_lines ---\n{lines:#?}\n--- up1 ---\n{}\n--- up2 ---\n{}\n--- target events ---\n{:?}",
                    up1.diag_logs(),
                    up2.diag_logs(),
                    target.events_text()
                );
            }
        };
    }

    fetch_expect!(proxy_port, "probe.test", target_port, "UP1");
    fetch_expect!(proxy_port, "rule-only.test", target_port, "DIRECT_TARGET");

    let switched = svc
        .select_node(Some(sid.clone()), selector_tag.clone(), NODE2_TAG.into())
        .await
        .expect("live select node 2");
    assert_eq!(switched.active_node.as_deref(), Some(NODE2_TAG));
    fetch_expect!(proxy_port, "probe.test", target_port, "UP2");

    svc.set_routing_mode(LocalProxyRoutingMode::Global)
        .await
        .expect("switch to Global");
    fetch_expect!(proxy_port, "probe.test", target_port, "UP2");
    fetch_expect!(proxy_port, "rule-only.test", target_port, "UP2");

    let before_direct_up1 = up1.marker_hits();
    let before_direct_up2 = up2.marker_hits();
    svc.set_routing_mode(LocalProxyRoutingMode::Direct)
        .await
        .expect("switch to Direct");
    fetch_expect!(proxy_port, "probe.test", target_port, "DIRECT_TARGET");
    fetch_expect!(proxy_port, "rule-only.test", target_port, "DIRECT_TARGET");
    assert_eq!(
        up1.marker_hits(),
        before_direct_up1,
        "Direct mode must bypass upstream1"
    );
    assert_eq!(
        up2.marker_hits(),
        before_direct_up2,
        "Direct mode must bypass upstream2"
    );

    svc.set_routing_mode(LocalProxyRoutingMode::Rule)
        .await
        .expect("switch back to Rule");
    fetch_expect!(proxy_port, "probe.test", target_port, "UP2");
    fetch_expect!(proxy_port, "rule-only.test", target_port, "DIRECT_TARGET");

    let dc = svc.disconnect(None).await.expect("disconnect cleanly");
    assert_eq!(dc.phase, ConnectionPhase::Disconnected);
    assert!(!dc.system_proxy_active);
    let after_dc = read_proxy_registry();
    assert_eq!(after_dc.enable, baseline.enable);
    assert_eq!(after_dc.server, baseline.server);
    assert!(!protected_root.join("recovery.json").exists());
    drop(cleanup1);
    drop(svc);
    drop(rt);

    let root_unique = protected_root
        .parent()
        .and_then(|p| p.file_name())
        .map(|s| s.to_string_lossy().to_string())
        .expect("temp root folder name");

    run_crash_case(
        &store,
        &helper_exe,
        &protected_root,
        &root_unique,
        &profile.id,
        profile.revision,
        &baseline,
        false,
    )
    .await;

    run_crash_case(
        &store,
        &helper_exe,
        &protected_root,
        &root_unique,
        &profile.id,
        profile.revision,
        &baseline,
        true,
    )
    .await;
}
