use crate::service::{
    import_file_and_commit, import_url_and_commit, phase_label, routing_mode_label, short_notice,
};
use chengliu_app::AppService;
use chengliu_contract::{ConnectionPhase, LocalProxyRoutingMode};
use std::future::Future;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::runtime::Handle;
use windows::core::{w, PCWSTR};
use windows::Win32::Foundation::{HINSTANCE, HWND, LPARAM, LRESULT, POINT, WPARAM};
use windows::Win32::Graphics::Gdi::{
    GetStockObject, UpdateWindow, COLOR_WINDOW, DEFAULT_GUI_FONT, HBRUSH,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Input::KeyboardAndMouse::EnableWindow;
use windows::Win32::UI::Shell::{
    DragAcceptFiles, DragFinish, DragQueryFileW, Shell_NotifyIconW, HDROP, NIF_ICON, NIF_MESSAGE,
    NIF_TIP, NIM_ADD, NIM_DELETE, NOTIFYICONDATAW,
};
use windows::Win32::UI::WindowsAndMessaging::*;

const ID_STATUS_LBL: u16 = 1001;
const ID_RADIO_RULE: u16 = 1010;
const ID_RADIO_GLOBAL: u16 = 1011;
const ID_RADIO_DIRECT: u16 = 1012;
const ID_CMB_PROFILES: u16 = 1020;
const ID_LST_NODES: u16 = 1021;
const ID_BTN_CONNECT: u16 = 1030;
const ID_EDT_URL: u16 = 1040;
const ID_BTN_URL: u16 = 1041;
const ID_EDT_FILE: u16 = 1042;
const ID_BTN_FILE: u16 = 1043;
const ID_BTN_CORE: u16 = 1050;
const ID_BTN_RECHECK: u16 = 1055;
const ID_LBL_NOTICE: u16 = 1060;
const ID_LBL_HINT: u16 = 1061;

const WM_APP_REFRESH: u32 = WM_APP + 1;
const WM_APP_TRAY: u32 = WM_APP + 2;
const WM_APP_QUIT_NOW: u32 = WM_APP + 4;
const WM_APP_REQUEST_EXIT: u32 = WM_APP + 5;

const SMOKE_TIMER_ID: usize = 42;
const MENU_TRAY_SHOW: usize = 1;
const MENU_TRAY_TOGGLE: usize = 2;
const MENU_TRAY_EXIT: usize = 3;

struct UiShared {
    snap: chengliu_contract::AppSnapshot,
    busy: bool,
    exiting: bool,
    notice: String,
    exit_code: i32,
}

pub struct Ui {
    hwnd: HWND,
    svc: Arc<AppService>,
    rt: Handle,
    shared: Arc<Mutex<UiShared>>,
    data_dir: PathBuf,
    smoke_exit: bool,
    tray_ok: bool,
    r_rule: HWND,
    r_global: HWND,
    r_direct: HWND,
    status_lbl: HWND,
    cmb_profiles: HWND,
    lst_nodes: HWND,
    btn_connect: HWND,
    edt_url: HWND,
    btn_url: HWND,
    edt_file: HWND,
    btn_file: HWND,
    btn_core: HWND,
    btn_recheck: HWND,
    lbl_notice: HWND,
    lbl_hint: HWND,
    profile_ids: Vec<String>,
    profile_key: Vec<String>,
    node_cache_key: (String, Vec<String>),
    node_tags: Vec<String>,
    last_reported_node: Option<String>,
}

fn wide_null(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

fn hwnd_from_bits(bits: usize) -> HWND {
    HWND(bits as *mut std::ffi::c_void)
}

fn lo_u16(v: usize) -> u16 {
    (v & 0xFFFF) as u16
}

fn hi_u16(v: usize) -> u16 {
    ((v >> 16) & 0xFFFF) as u16
}

#[allow(clippy::too_many_arguments)]
unsafe fn child(
    parent: HWND,
    class: PCWSTR,
    text: PCWSTR,
    style_u32: u32,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    id: u16,
) -> HWND {
    let hmenu = HMENU(id as usize as *mut std::ffi::c_void);
    CreateWindowExW(
        WINDOW_EX_STYLE(0),
        class,
        text,
        WINDOW_STYLE(style_u32),
        x,
        y,
        w,
        h,
        Some(parent),
        Some(hmenu),
        None,
        None,
    )
    .unwrap_or_default()
}

unsafe fn control_text(hwnd: HWND) -> String {
    let mut buf = vec![0u16; 8192];
    let n = GetWindowTextW(hwnd, &mut buf);
    if n <= 0 {
        String::new()
    } else {
        String::from_utf16_lossy(&buf[..(n as usize).min(buf.len())])
    }
}

unsafe fn set_text_if_changed(hwnd: HWND, text: &str) {
    if control_text(hwnd) != text {
        let w = wide_null(text);
        let _ = SetWindowTextW(hwnd, PCWSTR(w.as_ptr()));
    }
}

unsafe fn combo_add(combo: HWND, text: &str) {
    let w = wide_null(text);
    SendMessageW(combo, CB_ADDSTRING, None, Some(LPARAM(w.as_ptr() as isize)));
}

unsafe fn list_add(list: HWND, text: &str) {
    let w = wide_null(text);
    SendMessageW(list, LB_ADDSTRING, None, Some(LPARAM(w.as_ptr() as isize)));
}

unsafe fn combo_sel(combo: HWND) -> Option<usize> {
    let r = SendMessageW(combo, CB_GETCURSEL, None, None).0 as isize;
    if r < 0 {
        None
    } else {
        Some(r as usize)
    }
}

unsafe fn list_sel(list: HWND) -> Option<usize> {
    let r = SendMessageW(list, LB_GETCURSEL, None, None).0 as isize;
    if r < 0 {
        None
    } else {
        Some(r as usize)
    }
}

fn post_refresh(hwnd_bits: usize) {
    unsafe {
        let _ = PostMessageW(
            Some(hwnd_from_bits(hwnd_bits)),
            WM_APP_REFRESH,
            WPARAM(0),
            LPARAM(0),
        );
    }
}

impl Ui {
    unsafe fn build_controls(&mut self) {
        let p = self.hwnd;
        let gui_font = GetStockObject(DEFAULT_GUI_FONT).0 as isize;

        self.status_lbl = child(
            p,
            w!("STATIC"),
            w!("正在加载状态…"),
            WS_CHILD.0 | WS_VISIBLE.0,
            20,
            12,
            650,
            50,
            ID_STATUS_LBL,
        );

        child(
            p,
            w!("BUTTON"),
            w!("代理分流模式（系统代理）"),
            WS_CHILD.0 | WS_VISIBLE.0 | BS_GROUPBOX as u32,
            20,
            68,
            360,
            56,
            0,
        );
        self.r_rule = child(
            p,
            w!("BUTTON"),
            w!("规则"),
            WS_CHILD.0 | WS_VISIBLE.0 | WS_TABSTOP.0 | WS_GROUP.0 | BS_AUTORADIOBUTTON as u32,
            38,
            94,
            100,
            24,
            ID_RADIO_RULE,
        );
        self.r_global = child(
            p,
            w!("BUTTON"),
            w!("全局"),
            WS_CHILD.0 | WS_VISIBLE.0 | WS_TABSTOP.0 | BS_AUTORADIOBUTTON as u32,
            148,
            94,
            100,
            24,
            ID_RADIO_GLOBAL,
        );
        self.r_direct = child(
            p,
            w!("BUTTON"),
            w!("直连"),
            WS_CHILD.0 | WS_VISIBLE.0 | WS_TABSTOP.0 | BS_AUTORADIOBUTTON as u32,
            258,
            94,
            100,
            24,
            ID_RADIO_DIRECT,
        );
        self.btn_connect = child(
            p,
            w!("BUTTON"),
            w!("连接"),
            WS_CHILD.0 | WS_VISIBLE.0 | WS_TABSTOP.0,
            396,
            74,
            274,
            48,
            ID_BTN_CONNECT,
        );

        let _pl = child(
            p,
            w!("STATIC"),
            w!("当前配置"),
            WS_CHILD.0 | WS_VISIBLE.0,
            20,
            138,
            84,
            24,
            0,
        );
        self.cmb_profiles = child(
            p,
            w!("COMBOBOX"),
            w!(""),
            WS_CHILD.0 | WS_VISIBLE.0 | WS_TABSTOP.0 | CBS_DROPDOWNLIST as u32,
            108,
            132,
            562,
            300,
            ID_CMB_PROFILES,
        );

        let _nl = child(
            p,
            w!("STATIC"),
            w!("节点列表（点击选择；未连接时记为下次首选节点）"),
            WS_CHILD.0 | WS_VISIBLE.0,
            20,
            168,
            640,
            20,
            0,
        );
        self.lst_nodes = child(
            p,
            w!("LISTBOX"),
            w!(""),
            WS_CHILD.0
                | WS_VISIBLE.0
                | WS_BORDER.0
                | WS_VSCROLL.0
                | WS_TABSTOP.0
                | LBS_NOTIFY as u32,
            20,
            190,
            650,
            140,
            ID_LST_NODES,
        );

        self.edt_url = child(
            p,
            w!("EDIT"),
            w!(""),
            WS_CHILD.0 | WS_VISIBLE.0 | WS_BORDER.0 | WS_TABSTOP.0 | ES_AUTOHSCROLL as u32,
            20,
            344,
            505,
            28,
            ID_EDT_URL,
        );
        self.btn_url = child(
            p,
            w!("BUTTON"),
            w!("导入订阅"),
            WS_CHILD.0 | WS_VISIBLE.0 | WS_TABSTOP.0,
            540,
            342,
            130,
            32,
            ID_BTN_URL,
        );
        self.edt_file = child(
            p,
            w!("EDIT"),
            w!(""),
            WS_CHILD.0 | WS_VISIBLE.0 | WS_BORDER.0 | WS_TABSTOP.0 | ES_AUTOHSCROLL as u32,
            20,
            386,
            505,
            28,
            ID_EDT_FILE,
        );
        self.btn_file = child(
            p,
            w!("BUTTON"),
            w!("导入文件"),
            WS_CHILD.0 | WS_VISIBLE.0 | WS_TABSTOP.0,
            540,
            384,
            130,
            32,
            ID_BTN_FILE,
        );
        self.btn_core = child(
            p,
            w!("BUTTON"),
            w!("安装/更新内核"),
            WS_CHILD.0 | WS_VISIBLE.0 | WS_TABSTOP.0,
            20,
            430,
            180,
            32,
            ID_BTN_CORE,
        );
        self.btn_recheck = child(
            p,
            w!("BUTTON"),
            w!("重新检查网络"),
            WS_CHILD.0 | WS_VISIBLE.0 | WS_TABSTOP.0,
            212,
            430,
            170,
            32,
            ID_BTN_RECHECK,
        );

        self.lbl_notice = child(
            p,
            w!("STATIC"),
            w!(""),
            WS_CHILD.0 | WS_VISIBLE.0,
            20,
            474,
            650,
            62,
            ID_LBL_NOTICE,
        );
        self.lbl_hint = child(
            p,
            w!("STATIC"),
            w!("提示：上方输入框可直接填写订阅 URL 或配置文件路径，也可把 .json 文件拖入窗口。"),
            WS_CHILD.0 | WS_VISIBLE.0,
            20,
            540,
            650,
            44,
            ID_LBL_HINT,
        );

        let font_controls = [
            self.status_lbl,
            self.r_rule,
            self.r_global,
            self.r_direct,
            self.btn_connect,
            self.cmb_profiles,
            self.lst_nodes,
            self.edt_url,
            self.btn_url,
            self.edt_file,
            self.btn_file,
            self.btn_core,
            self.btn_recheck,
            self.lbl_notice,
            self.lbl_hint,
            _pl,
            _nl,
        ];
        for c in font_controls {
            if !c.0.is_null() {
                SendMessageW(
                    c,
                    WM_SETFONT,
                    Some(WPARAM(gui_font as usize)),
                    Some(LPARAM(1)),
                );
            }
        }
    }

    unsafe fn add_tray_icon(&mut self) {
        let icon = LoadIconW(None, IDI_APPLICATION).unwrap_or_default();
        let mut tip = [0u16; 128];
        let label: Vec<u16> = "澄流 32 位预览（系统代理）"
            .encode_utf16()
            .take(127)
            .collect();
        for (i, ch) in label.into_iter().enumerate() {
            tip[i] = ch;
        }
        let nid = NOTIFYICONDATAW {
            cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
            hWnd: self.hwnd,
            uID: 1,
            uFlags: NIF_MESSAGE | NIF_ICON | NIF_TIP,
            uCallbackMessage: WM_APP_TRAY,
            hIcon: icon,
            szTip: tip,
            ..Default::default()
        };
        let ok = Shell_NotifyIconW(NIM_ADD, &nid).as_bool();
        self.tray_ok = ok;
    }

    unsafe fn remove_tray_icon(&mut self) {
        if self.tray_ok {
            let nid = NOTIFYICONDATAW {
                cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
                hWnd: self.hwnd,
                uID: 1,
                ..Default::default()
            };
            let _ = Shell_NotifyIconW(NIM_DELETE, &nid);
            self.tray_ok = false;
        }
    }

    unsafe fn show_window(&self) {
        let _ = ShowWindow(self.hwnd, SW_SHOW);
        let _ = ShowWindow(self.hwnd, SW_RESTORE);
        let _ = SetForegroundWindow(self.hwnd);
    }

    unsafe fn refresh_controls(&mut self) {
        let (snap, busy, exiting, notice) = match self.shared.lock() {
            Ok(g) => (g.snap.clone(), g.busy, g.exiting, g.notice.clone()),
            Err(_) => return,
        };

        let sys_proxy_text = if snap.system_proxy_active {
            format!(
                "开启（127.0.0.1:{}）",
                snap.active_local_proxy_port
                    .unwrap_or(snap.preferences.local_proxy_port)
            )
        } else {
            "关闭".to_string()
        };
        let cur_mode = snap
            .active_routing_mode
            .unwrap_or(snap.preferences.local_proxy_routing_mode);
        let node_text = snap
            .active_node
            .as_deref()
            .or(snap.preferred_node.as_deref())
            .unwrap_or("-");
        let core_state = if snap.core.verified {
            "已就绪"
        } else {
            "未安装"
        };
        let status = format!(
            "状态：{}　|　系统代理：{}　|　分流：{}\r\n内核：v{}（{}，{}）　|　节点：{}",
            phase_label(snap.phase),
            sys_proxy_text,
            routing_mode_label(cur_mode),
            snap.core.target_version,
            snap.core.target_arch,
            core_state,
            node_text
        );
        set_text_if_changed(self.status_lbl, &status);

        let _ = SendMessageW(
            self.r_rule,
            BM_SETCHECK,
            Some(WPARAM(usize::from(cur_mode == LocalProxyRoutingMode::Rule))),
            None,
        );
        let _ = SendMessageW(
            self.r_global,
            BM_SETCHECK,
            Some(WPARAM(usize::from(
                cur_mode == LocalProxyRoutingMode::Global,
            ))),
            None,
        );
        let _ = SendMessageW(
            self.r_direct,
            BM_SETCHECK,
            Some(WPARAM(usize::from(
                cur_mode == LocalProxyRoutingMode::Direct,
            ))),
            None,
        );

        let active_pid = snap.active_profile_id.clone().unwrap_or_default();
        let prof_key: Vec<String> = snap
            .profiles
            .iter()
            .map(|p| format!("{} (rev {})", p.name, p.revision))
            .collect();
        let prof_ids: Vec<String> = snap.profiles.iter().map(|p| p.id.clone()).collect();
        let mut list_rebuilt = false;
        if prof_key != self.profile_key || prof_ids != self.profile_ids {
            let _ = SendMessageW(self.cmb_profiles, CB_RESETCONTENT, None, None);
            for label in &prof_key {
                combo_add(self.cmb_profiles, label);
            }
            self.profile_key = prof_key;
            self.profile_ids = prof_ids;
            list_rebuilt = true;
        }
        let want_prof_sel = snap
            .active_profile_id
            .as_ref()
            .and_then(|id| self.profile_ids.iter().position(|p| p == id));
        if list_rebuilt {
            let _ = SendMessageW(
                self.cmb_profiles,
                CB_SETCURSEL,
                Some(WPARAM(want_prof_sel.unwrap_or(usize::MAX))),
                None,
            );
        } else if let Some(idx) = want_prof_sel {
            if combo_sel(self.cmb_profiles) != Some(idx) {
                let _ = SendMessageW(self.cmb_profiles, CB_SETCURSEL, Some(WPARAM(idx)), None);
            }
        }

        let active_profile = snap
            .profiles
            .iter()
            .find(|p| p.id == active_pid)
            .or_else(|| snap.profiles.iter().find(|p| p.is_active));
        let (prof_id_key, tags) = match active_profile {
            Some(p) => (
                p.id.clone(),
                p.nodes.iter().map(|n| n.tag.clone()).collect::<Vec<_>>(),
            ),
            None => (String::new(), Vec::new()),
        };
        let node_key = (prof_id_key, tags.clone());
        let mut nodes_rebuilt = false;
        if node_key != self.node_cache_key {
            let _ = SendMessageW(self.lst_nodes, LB_RESETCONTENT, None, None);
            for t in &tags {
                list_add(self.lst_nodes, t);
            }
            self.node_cache_key = node_key;
            self.node_tags = tags;
            nodes_rebuilt = true;
        }
        let sel_node_tag = snap.active_node.as_ref().or(snap.preferred_node.as_ref());
        if nodes_rebuilt || sel_node_tag.cloned() != self.last_reported_node {
            if let Some(tag) = sel_node_tag {
                if let Some(idx) = self.node_tags.iter().position(|t| t == tag) {
                    let _ = SendMessageW(self.lst_nodes, LB_SETCURSEL, Some(WPARAM(idx)), None);
                }
            }
            self.last_reported_node = sel_node_tag.cloned();
        }

        let can_connect_click = !busy
            && !exiting
            && matches!(
                snap.phase,
                ConnectionPhase::Connected
                    | ConnectionPhase::Disconnected
                    | ConnectionPhase::Failed
                    | ConnectionPhase::MissingCore
                    | ConnectionPhase::MissingProfile
            );
        let _ = EnableWindow(self.btn_connect, can_connect_click);
        let btn_text = match snap.phase {
            ConnectionPhase::Connected => "断开",
            ConnectionPhase::Disconnecting => "断开中…",
            ConnectionPhase::Starting
            | ConnectionPhase::Preparing
            | ConnectionPhase::AwaitingElevation => "连接中…",
            _ => "连接",
        };
        set_text_if_changed(self.btn_connect, btn_text);

        let _ = EnableWindow(self.btn_url, !busy && !exiting);
        let _ = EnableWindow(self.btn_file, !busy && !exiting);
        let _ = EnableWindow(self.btn_core, !busy && !exiting);
        let _ = EnableWindow(self.btn_recheck, !busy && !exiting);
        let _ = EnableWindow(self.r_rule, !busy && !exiting);
        let _ = EnableWindow(self.r_global, !busy && !exiting);
        let _ = EnableWindow(self.r_direct, !busy && !exiting);

        let mut notice_text = notice;
        if snap.phase == ConnectionPhase::Failed {
            if let Some(err) = &snap.last_error {
                if !notice_text.contains(&err.user_message) {
                    notice_text = format!("连接失败：{}\n{}", err.user_message, notice_text);
                }
            }
        }
        if snap.phase == ConnectionPhase::RecoveryPending {
            if let Some(item) = snap.recovery_items.first() {
                notice_text = format!(
                    "{}
提示：请点击「重新检查网络」恢复网络设置。",
                    item.description
                );
            }
        }
        set_text_if_changed(self.lbl_notice, &short_notice(&notice_text, 260));
    }

    fn start_busy_action<F>(&mut self, pending_notice: &str, fut: F)
    where
        F: Future<Output = Result<String, String>> + Send + 'static,
    {
        {
            let Ok(mut g) = self.shared.lock() else {
                return;
            };
            if g.busy || g.exiting {
                return;
            }
            g.busy = true;
            g.notice = pending_notice.to_string();
        }
        self.refresh_controls_safe();
        let shared = Arc::clone(&self.shared);
        let svc = Arc::clone(&self.svc);
        let hwnd_bits = self.hwnd.0 as usize;
        self.rt.spawn(async move {
            let res = tokio::time::timeout(Duration::from_secs(180), fut).await;
            let msg = match res {
                Ok(Ok(s)) => s,
                Ok(Err(e)) => e,
                Err(_) => "操作超时，请检查网络后重试".to_string(),
            };
            if let Ok(mut g) = shared.lock() {
                g.busy = false;
                g.notice = short_notice(&msg, 260);
                g.snap = svc.get_snapshot();
            }
            post_refresh(hwnd_bits);
        });
    }

    unsafe fn change_routing_mode(&mut self, mode: LocalProxyRoutingMode) {
        let svc = Arc::clone(&self.svc);
        self.start_busy_action("正在切换分流模式…", async move {
            svc.set_routing_mode(mode)
                .await
                .map(|_| format!("分流模式已切换为「{}」", routing_mode_label(mode)))
                .map_err(|e| e.user_message)
        });
    }

    unsafe fn toggle_connect(&mut self) {
        let snap = self.svc.get_snapshot();
        match snap.phase {
            ConnectionPhase::Connected => {
                let svc = Arc::clone(&self.svc);
                let sid = snap.session_id.clone();
                self.start_busy_action("正在断开并恢复系统代理…", async move {
                    svc.disconnect(sid)
                        .await
                        .map(|_| "已断开连接，Windows 系统代理已恢复".to_string())
                        .map_err(|e| e.user_message)
                });
            }
            ConnectionPhase::Disconnected
            | ConnectionPhase::Failed
            | ConnectionPhase::MissingCore
            | ConnectionPhase::MissingProfile
            | ConnectionPhase::RecoveryPending => {
                if !snap.core.verified {
                    if let Ok(mut g) = self.shared.lock() {
                        g.notice =
                            "代理核心尚未安装或校验未通过，请先点击「安装/更新内核」".to_string();
                    }
                    post_refresh(self.hwnd.0 as usize);
                    return;
                }
                let profile = snap
                    .active_profile_id
                    .as_ref()
                    .and_then(|id| snap.profiles.iter().find(|p| &p.id == id))
                    .or_else(|| snap.profiles.iter().find(|p| p.can_activate))
                    .cloned();
                let Some(p) = profile else {
                    if let Ok(mut g) = self.shared.lock() {
                        g.notice = "请先导入订阅链接或配置文件".to_string();
                    }
                    post_refresh(self.hwnd.0 as usize);
                    return;
                };
                if !p.can_activate {
                    let msg = p
                        .blocking_issues
                        .first()
                        .map(|b| b.message.clone())
                        .unwrap_or_else(|| "当前配置不可连接".to_string());
                    if let Ok(mut g) = self.shared.lock() {
                        g.notice = msg;
                    }
                    post_refresh(self.hwnd.0 as usize);
                    return;
                }
                let svc = Arc::clone(&self.svc);
                let shared = Arc::clone(&self.shared);
                let hwnd_bits = self.hwnd.0 as usize;
                if let Ok(mut g) = shared.lock() {
                    g.notice = format!("正在使用配置「{}」连接（仅系统代理）…", p.name);
                }
                self.rt.spawn(async move {
                    match svc.connect(p.id, p.revision).await {
                        Ok(_) => {
                            if let Ok(mut g) = shared.lock() {
                                g.snap = svc.get_snapshot();
                            }
                        }
                        Err(e) => {
                            if let Ok(mut g) = shared.lock() {
                                g.notice = format!("启动连接失败：{}", e.user_message);
                            }
                        }
                    }
                    post_refresh(hwnd_bits);
                });
            }
            _ => {}
        }
    }

    unsafe fn start_recheck_recovery(&mut self) {
        let svc = Arc::clone(&self.svc);
        self.start_busy_action("正在检查并恢复系统代理与网络设置…", async move {
            svc.recheck_recovery()
                .await
                .map(|snap| {
                    if snap.recovery_items.is_empty() {
                        "网络检查通过，代理与系统设置已恢复正常".to_string()
                    } else {
                        format!(
                            "仍有 {} 项未恢复，请查看详情或检查权限",
                            snap.recovery_items.len()
                        )
                    }
                })
                .map_err(|e| e.user_message)
        });
    }

    unsafe fn start_import_url(&mut self) {
        let url = control_text(self.edt_url);
        let svc = Arc::clone(&self.svc);
        self.start_busy_action("正在下载订阅并校验配置…", async move {
            import_url_and_commit(&svc, url).await
        });
    }

    unsafe fn start_import_file(&mut self) {
        let h_edit = GetDlgItem(Some(self.hwnd), ID_EDT_FILE as i32).unwrap_or(self.edt_file);
        let path = control_text(h_edit);
        if path.trim().is_empty() {
            if let Ok(mut g) = self.shared.lock() {
                g.notice = "请先填写或拖入 JSON 配置文件路径".to_string();
            }
            self.refresh_controls_safe();
            return;
        }
        let svc = Arc::clone(&self.svc);
        self.start_busy_action("正在校验并导入配置文件…", async move {
            import_file_and_commit(&svc, path).await
        });
    }

    unsafe fn start_install_core(&mut self) {
        let svc = Arc::clone(&self.svc);
        self.start_busy_action("正在安装并校验官方代理内核…", async move {
            let info = svc
                .prepare_core_online()
                .await
                .map_err(|e| e.user_message)?;
            if info.verified {
                Ok(format!(
                    "代理内核已安装并通过校验：v{}（{}）",
                    info.installed_version.unwrap_or(info.target_version),
                    info.installed_arch.unwrap_or(info.target_arch)
                ))
            } else {
                Err("内核安装后仍未通过完整性校验".to_string())
            }
        });
    }

    unsafe fn on_profile_changed(&mut self) {
        let Some(idx) = combo_sel(self.cmb_profiles) else {
            return;
        };
        let Some(pid) = self.profile_ids.get(idx).cloned() else {
            return;
        };
        if self.svc.get_snapshot().active_profile_id.as_deref() == Some(pid.as_str()) {
            return;
        }
        let svc = Arc::clone(&self.svc);
        self.start_busy_action("正在切换当前配置…", async move {
            svc.activate_profile(pid, false)
                .await
                .map(|_| "已切换当前配置".to_string())
                .map_err(|e| e.user_message)
        });
    }

    unsafe fn on_node_selected(&mut self) {
        let Some(idx) = list_sel(self.lst_nodes) else {
            return;
        };
        let Some(tag) = self.node_tags.get(idx).cloned() else {
            return;
        };
        let snap = self.svc.get_snapshot();
        let group = snap
            .profiles
            .iter()
            .find(|p| Some(&p.id) == snap.active_profile_id.as_ref() || p.is_active)
            .and_then(|p| p.selector_tag.clone())
            .unwrap_or_else(|| "节点选择".to_string());
        let session_id = if snap.phase == ConnectionPhase::Connected {
            snap.session_id.clone()
        } else {
            None
        };
        let svc = Arc::clone(&self.svc);
        self.start_busy_action("正在切换节点…", async move {
            svc.select_node(session_id, group, tag.clone())
                .await
                .map(|_| format!("已选择节点「{tag}」"))
                .map_err(|e| e.user_message)
        });
    }

    unsafe fn on_dropfiles(&mut self, lparam: LPARAM) {
        let hdrop = HDROP(lparam.0 as *mut std::ffi::c_void);
        let count = DragQueryFileW(hdrop, 0xFFFF_FFFF, None);
        if count > 0 {
            let mut buf = vec![0u16; 1024];
            let n = DragQueryFileW(hdrop, 0, Some(&mut buf));
            if n > 0 {
                let path = String::from_utf16_lossy(&buf[..n as usize]);
                let w = wide_null(&path);
                let _ = SetWindowTextW(self.edt_file, PCWSTR(w.as_ptr()));
                let svc = Arc::clone(&self.svc);
                self.start_busy_action("正在校验并导入配置文件…", async move {
                    import_file_and_commit(&svc, path).await
                });
            }
        }
        DragFinish(hdrop);
    }

    unsafe fn on_tray_message(&mut self, lparam: LPARAM) {
        let msg = lo_u16(lparam.0 as usize) as u32;
        match msg {
            WM_LBUTTONUP | WM_LBUTTONDBLCLK => self.show_window(),
            WM_RBUTTONUP => {
                let Ok(menu) = CreatePopupMenu() else { return };
                let _ = AppendMenuW(menu, MF_STRING, MENU_TRAY_SHOW, w!("显示窗口"));
                let label = if self.svc.get_snapshot().phase == ConnectionPhase::Connected {
                    w!("断开")
                } else {
                    w!("连接")
                };
                let _ = AppendMenuW(menu, MF_STRING, MENU_TRAY_TOGGLE, label);
                let _ = AppendMenuW(menu, MF_STRING, MENU_TRAY_EXIT, w!("退出"));
                let mut pt = POINT::default();
                let _ = GetCursorPos(&mut pt);
                let _ = SetForegroundWindow(self.hwnd);
                let cmd = TrackPopupMenu(
                    menu,
                    TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_BOTTOMALIGN,
                    pt.x,
                    pt.y,
                    None,
                    self.hwnd,
                    None,
                )
                .0 as usize;
                let _ = PostMessageW(Some(self.hwnd), WM_NULL, WPARAM(0), LPARAM(0));
                let _ = DestroyMenu(menu);
                match cmd {
                    x if x == MENU_TRAY_SHOW => self.show_window(),
                    x if x == MENU_TRAY_TOGGLE => self.toggle_connect(),
                    x if x == MENU_TRAY_EXIT => self.request_exit(),
                    _ => {}
                }
            }
            _ => {}
        }
    }

    fn request_exit(&mut self) {
        {
            let Ok(mut g) = self.shared.lock() else {
                return;
            };
            if g.exiting {
                return;
            }
            g.exiting = true;
            g.notice = "正在断开并恢复系统代理，随后退出…".to_string();
        }
        self.refresh_controls_safe();
        let svc = Arc::clone(&self.svc);
        let hwnd_bits = self.hwnd.0 as usize;
        self.rt.spawn(async move {
            let _ = tokio::time::timeout(Duration::from_secs(15), async {
                let snap = svc.get_snapshot();
                if snap.session_id.is_some()
                    || matches!(
                        snap.phase,
                        ConnectionPhase::Connected
                            | ConnectionPhase::Starting
                            | ConnectionPhase::Preparing
                            | ConnectionPhase::AwaitingElevation
                    )
                {
                    let _ = svc.disconnect(None).await;
                }
            })
            .await;
            unsafe {
                let _ = PostMessageW(
                    Some(hwnd_from_bits(hwnd_bits)),
                    WM_APP_QUIT_NOW,
                    WPARAM(0),
                    LPARAM(0),
                );
            }
        });
    }

    fn refresh_controls_safe(&mut self) {
        unsafe { self.refresh_controls() };
    }

    fn on_smoke_timer(&mut self) {
        let snap = self.svc.get_snapshot();
        let payload = serde_json::json!({
            "ok": true,
            "pid": std::process::id(),
            "core_target_version": snap.core.target_version,
            "core_target_arch": snap.core.target_arch,
            "phase": format!("{:?}", snap.phase),
            "profiles_count": snap.profiles.len(),
        });
        if std::fs::write(
            self.data_dir.join("smoke-result.json"),
            serde_json::to_vec_pretty(&payload).unwrap_or_default(),
        )
        .is_err()
        {
            if let Ok(mut g) = self.shared.lock() {
                g.exit_code = 3;
            }
        }
        self.request_exit();
    }

    unsafe fn on_command(&mut self, wparam: WPARAM, _lparam: LPARAM) {
        let id = lo_u16(wparam.0);
        let notify = hi_u16(wparam.0) as u32;
        match id {
            ID_RADIO_RULE if notify == BN_CLICKED => {
                self.change_routing_mode(LocalProxyRoutingMode::Rule)
            }
            ID_RADIO_GLOBAL if notify == BN_CLICKED => {
                self.change_routing_mode(LocalProxyRoutingMode::Global)
            }
            ID_RADIO_DIRECT if notify == BN_CLICKED => {
                self.change_routing_mode(LocalProxyRoutingMode::Direct)
            }
            ID_BTN_CONNECT if notify == BN_CLICKED => self.toggle_connect(),
            ID_BTN_URL if notify == BN_CLICKED => self.start_import_url(),
            ID_BTN_FILE if notify == BN_CLICKED => self.start_import_file(),
            ID_BTN_CORE if notify == BN_CLICKED => self.start_install_core(),
            ID_BTN_RECHECK if notify == BN_CLICKED => self.start_recheck_recovery(),
            ID_CMB_PROFILES if notify == CBN_SELCHANGE => self.on_profile_changed(),
            ID_LST_NODES if notify == LBN_SELCHANGE => self.on_node_selected(),
            _ => {}
        }
    }
}

impl Drop for Ui {
    fn drop(&mut self) {
        unsafe {
            self.remove_tray_icon();
        }
    }
}

unsafe extern "system" fn wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    unsafe {
        if msg == WM_NCCREATE {
            let cs = lparam.0 as *const CREATESTRUCTW;
            if !cs.is_null() {
                SetWindowLongPtrW(hwnd, GWLP_USERDATA, (*cs).lpCreateParams as _);
            }
        }

        let ptr = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *mut Ui;
        if msg == WM_NCDESTROY {
            let r = DefWindowProcW(hwnd, msg, wparam, lparam);
            if !ptr.is_null() {
                SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0 as _);
                drop(Box::from_raw(ptr));
            }
            return r;
        }

        if !ptr.is_null() {
            let ui = &mut *ptr;
            match msg {
                WM_APP_REFRESH => {
                    ui.refresh_controls();
                    return LRESULT(0);
                }
                WM_COMMAND => {
                    ui.on_command(wparam, lparam);
                    return LRESULT(0);
                }
                WM_DROPFILES => {
                    ui.on_dropfiles(lparam);
                    return LRESULT(0);
                }
                WM_APP_TRAY => {
                    ui.on_tray_message(lparam);
                    return LRESULT(0);
                }
                WM_APP_REQUEST_EXIT => {
                    ui.request_exit();
                    return LRESULT(0);
                }
                WM_APP_QUIT_NOW => {
                    ui.remove_tray_icon();
                    let _ = DestroyWindow(hwnd);
                    return LRESULT(0);
                }
                WM_TIMER if wparam.0 == SMOKE_TIMER_ID => {
                    let _ = KillTimer(Some(hwnd), SMOKE_TIMER_ID);
                    ui.on_smoke_timer();
                    return LRESULT(0);
                }
                WM_CLOSE => {
                    if ui.smoke_exit {
                        ui.request_exit();
                    } else {
                        let _ = ShowWindow(hwnd, SW_HIDE);
                    }
                    return LRESULT(0);
                }
                WM_DESTROY => {
                    PostQuitMessage(0);
                    return LRESULT(0);
                }
                _ => {}
            }
        }

        DefWindowProcW(hwnd, msg, wparam, lparam)
    }
}

pub fn run_ui(
    svc: Arc<AppService>,
    rt: Handle,
    data_dir: PathBuf,
    initial_notice: String,
    smoke_exit_ms: Option<u32>,
) -> i32 {
    unsafe {
        let Ok(hmod) = GetModuleHandleW(None) else {
            return 10;
        };
        let hinst = HINSTANCE(hmod.0);
        let class_name = w!("ChengliuWin32PreviewWindow");

        let brush_color: HBRUSH = {
            let c = COLOR_WINDOW.0 as usize;
            HBRUSH((c + 1) as *mut std::ffi::c_void)
        };
        let wc = WNDCLASSEXW {
            cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
            style: CS_HREDRAW | CS_VREDRAW,
            lpfnWndProc: Some(wnd_proc),
            hInstance: hinst,
            hIcon: LoadIconW(None, IDI_APPLICATION).unwrap_or_default(),
            hCursor: LoadCursorW(None, IDC_ARROW).unwrap_or_default(),
            hbrBackground: brush_color,
            lpszClassName: class_name,
            ..Default::default()
        };
        let _ = RegisterClassExW(&wc);

        let initial_snap = svc.get_snapshot();
        let shared = Arc::new(Mutex::new(UiShared {
            snap: initial_snap,
            busy: false,
            exiting: false,
            notice: initial_notice,
            exit_code: 0,
        }));

        let ui = Ui {
            hwnd: HWND::default(),
            svc: Arc::clone(&svc),
            rt: rt.clone(),
            shared: Arc::clone(&shared),
            data_dir: data_dir.clone(),
            smoke_exit: smoke_exit_ms.is_some(),
            tray_ok: false,
            r_rule: HWND::default(),
            r_global: HWND::default(),
            r_direct: HWND::default(),
            status_lbl: HWND::default(),
            cmb_profiles: HWND::default(),
            lst_nodes: HWND::default(),
            btn_connect: HWND::default(),
            edt_url: HWND::default(),
            btn_url: HWND::default(),
            edt_file: HWND::default(),
            btn_file: HWND::default(),
            btn_core: HWND::default(),
            btn_recheck: HWND::default(),
            lbl_notice: HWND::default(),
            lbl_hint: HWND::default(),
            profile_ids: Vec::new(),
            profile_key: Vec::new(),
            node_cache_key: (String::new(), Vec::new()),
            node_tags: Vec::new(),
            last_reported_node: None,
        };

        let raw_ui = Box::into_raw(Box::new(ui));
        let wstyle = WS_OVERLAPPED.0
            | WS_CAPTION.0
            | WS_SYSMENU.0
            | WS_MINIMIZEBOX.0
            | WS_CLIPCHILDREN.0
            | WS_VISIBLE.0;
        let hwnd_res = CreateWindowExW(
            WINDOW_EX_STYLE(0),
            class_name,
            w!("澄流 32 位预览（系统代理）"),
            WINDOW_STYLE(wstyle),
            120,
            60,
            706,
            650,
            None,
            None,
            Some(hinst),
            Some(raw_ui as *const std::ffi::c_void),
        );

        let Ok(hwnd) = hwnd_res else {
            drop(Box::from_raw(raw_ui));
            let _ = MessageBoxW(None, w!("无法创建主窗口"), w!("澄流 32 位预览"), MB_OK);
            return 11;
        };

        if let Some(ui) = (GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *mut Ui).as_mut() {
            ui.hwnd = hwnd;
            ui.build_controls();
            ui.add_tray_icon();
            ui.refresh_controls();
        }

        let _ = ShowWindow(hwnd, SW_SHOW);
        let _ = UpdateWindow(hwnd);
        DragAcceptFiles(hwnd, true);

        let hwnd_bits = hwnd.0 as usize;
        let shared_bg = Arc::clone(&shared);
        let svc_bg = Arc::clone(&svc);
        rt.spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_millis(500)).await;
                let stop = shared_bg.lock().map(|g| g.exiting).unwrap_or(true);
                if stop {
                    break;
                }
                let snap = svc_bg.get_snapshot();
                if let Ok(mut g) = shared_bg.lock() {
                    g.snap = snap;
                }
                post_refresh(hwnd_bits);
            }
        });

        if let Some(ms) = smoke_exit_ms {
            let _ = SetTimer(Some(hwnd), SMOKE_TIMER_ID, ms, None);
        }

        let mut msg = MSG::default();
        loop {
            let r = GetMessageW(&mut msg, None, 0, 0).0;
            if r == 0 {
                break;
            }
            if r < 0 {
                if let Ok(mut g) = shared.lock() {
                    g.exit_code = 12;
                }
                break;
            }
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }

        shared.lock().map(|g| g.exit_code).unwrap_or(13)
    }
}
