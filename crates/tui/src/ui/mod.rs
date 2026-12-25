mod logs;
mod nodes;
mod overview;
mod profiles;
mod settings;

use crate::app::{ModalState, Tab, TuiApp};
use chengliu_contract::{AppRuleTarget, ConnectionPhase, ProxyMode};
use ratatui::{
    layout::{Constraint, Direction, Layout, Rect},
    style::{Color, Modifier, Style},
    text::{Line, Span},
    widgets::{Block, Borders, Clear, Paragraph, Tabs, Wrap},
    Frame,
};

pub const GOLD: Color = Color::Rgb(212, 175, 55);
pub const EMERALD: Color = Color::Rgb(56, 211, 159);
pub const AMBER: Color = Color::Rgb(245, 180, 65);
pub const CRIMSON: Color = Color::Rgb(239, 83, 80);
pub const MUTED: Color = Color::DarkGray;
pub const TEXT: Color = Color::White;

pub fn phase_label_and_color(phase: ConnectionPhase) -> (&'static str, Color) {
    match phase {
        ConnectionPhase::MissingCore => ("缺少内核", CRIMSON),
        ConnectionPhase::MissingProfile => ("缺少配置", AMBER),
        ConnectionPhase::ProfileNeedsReview => ("配置待审", AMBER),
        ConnectionPhase::Disconnected => ("已断开", MUTED),
        ConnectionPhase::Preparing => ("准备中", AMBER),
        ConnectionPhase::AwaitingElevation => ("等待授权", AMBER),
        ConnectionPhase::Starting => ("启动中", AMBER),
        ConnectionPhase::Connected => ("已连接", EMERALD),
        ConnectionPhase::ControlApiLost => ("接口降级", AMBER),
        ConnectionPhase::Disconnecting => ("正在断开", AMBER),
        ConnectionPhase::Failed => ("连接失败", CRIMSON),
        ConnectionPhase::RecoveryPending => ("恢复待查", CRIMSON),
    }
}

pub fn format_rate(bps: Option<u64>) -> String {
    let Some(v) = bps else {
        return "—".to_string();
    };
    const KB: f64 = 1024.0;
    const MB: f64 = 1024.0 * 1024.0;
    const GB: f64 = 1024.0 * 1024.0 * 1024.0;
    let f = v as f64;
    if f >= GB {
        format!("{:.2} GB/s", f / GB)
    } else if f >= MB {
        format!("{:.2} MB/s", f / MB)
    } else if f >= KB {
        format!("{:.1} KB/s", f / KB)
    } else {
        format!("{v} B/s")
    }
}

pub fn format_duration(secs: u64) -> String {
    let h = secs / 3600;
    let m = (secs % 3600) / 60;
    let s = secs % 60;
    format!("{h:02}:{m:02}:{s:02}")
}

pub fn render(frame: &mut Frame, app: &TuiApp) {
    let area = frame.area();
    let has_banner = app.busy_message.is_some() || app.toast.is_some();

    let mut constraints = vec![Constraint::Length(3), Constraint::Min(10)];
    if has_banner {
        constraints.push(Constraint::Length(1));
    }
    constraints.push(Constraint::Length(2));

    let chunks = Layout::default()
        .direction(Direction::Vertical)
        .constraints(constraints)
        .split(area);

    render_header(frame, app, chunks[0]);

    let body_area = chunks[1];
    match app.tab {
        Tab::Overview => overview::render(frame, app, body_area),
        Tab::Nodes => nodes::render(frame, app, body_area),
        Tab::Profiles => profiles::render(frame, app, body_area),
        Tab::Logs => logs::render(frame, app, body_area),
        Tab::Settings => settings::render(frame, app, body_area),
    }

    let footer_idx = if has_banner {
        render_banner(frame, app, chunks[2]);
        3
    } else {
        2
    };
    render_footer(frame, app, chunks[footer_idx]);

    if let Some(modal) = &app.modal {
        // Always leave the action/result line and the keyboard hints visible.
        let modal_area = Rect {
            height: area.height.saturating_sub(3),
            ..area
        };
        render_modal(frame, modal, modal_area, app);
    }
}

fn render_header(frame: &mut Frame, app: &TuiApp, area: Rect) {
    let cols = Layout::default()
        .direction(Direction::Horizontal)
        .constraints([Constraint::Min(46), Constraint::Length(33)])
        .split(area);

    let titles: Vec<Line> = Tab::ALL.iter().map(|t| Line::from(t.title())).collect();
    let mut brand = Line::from(Span::styled(
        format!(" 澄流 TUI v{} ", app.snapshot.app_version),
        Style::default().fg(GOLD).add_modifier(Modifier::BOLD),
    ));
    let face = Span::styled(app.cat_face(), Style::default().fg(AMBER));
    let sword = Span::styled(" o=|==> ", Style::default().fg(EMERALD));
    if brand.width() + face.width() + sword.width() + 2 <= usize::from(cols[0].width) {
        brand.push_span(face);
        brand.push_span(sword);
    }
    let tabs = Tabs::new(titles)
        .block(
            Block::default()
                .borders(Borders::ALL)
                .border_style(Style::default().fg(MUTED))
                .title(brand),
        )
        .select(app.tab.index())
        .style(Style::default().fg(MUTED))
        .highlight_style(Style::default().fg(GOLD).add_modifier(Modifier::BOLD))
        .divider("│");
    frame.render_widget(tabs, cols[0]);

    let (phase_txt, phase_color) = phase_label_and_color(app.snapshot.phase);
    let mode_txt = match app.effective_proxy_mode() {
        ProxyMode::LocalProxy => format!("本地:{}", app.effective_local_port()),
        ProxyMode::Tun => "TUN".to_string(),
    };
    let status_line = Line::from(vec![
        Span::styled(
            format!(" ● {phase_txt} "),
            Style::default()
                .fg(phase_color)
                .add_modifier(Modifier::BOLD),
        ),
        Span::styled("│ ", Style::default().fg(MUTED)),
        Span::styled(mode_txt, Style::default().fg(TEXT)),
        Span::styled(" │ ", Style::default().fg(MUTED)),
        Span::styled(
            format!("↓{}", format_rate(app.snapshot.download_bps)),
            Style::default().fg(EMERALD),
        ),
    ]);
    let status = Paragraph::new(status_line).block(
        Block::default()
            .borders(Borders::ALL)
            .border_style(Style::default().fg(MUTED))
            .title(match (app.env_report.is_wsl, app.service.is_daemon()) {
                (true, true) => " WSL2·后台 ",
                (true, false) => " WSL2 ",
                (false, true) => " Linux·后台 ",
                (false, false) => " Linux ",
            }),
    );
    frame.render_widget(status, cols[1]);
}

fn render_banner(frame: &mut Frame, app: &TuiApp, area: Rect) {
    let (prefix, text, color) = if let Some(busy) = &app.busy_message {
        (" ⟳ ", busy.as_str(), AMBER)
    } else if let Some((toast, _)) = &app.toast {
        (" ℹ ", toast.as_str(), GOLD)
    } else {
        return;
    };
    let p = Paragraph::new(Line::from(vec![
        Span::styled(
            prefix,
            Style::default().fg(color).add_modifier(Modifier::BOLD),
        ),
        Span::styled(text, Style::default().fg(TEXT)),
    ]));
    frame.render_widget(p, area);
}

fn render_footer(frame: &mut Frame, app: &TuiApp, area: Rect) {
    let hint = match app.tab {
        Tab::Overview => "[c]连接/断开 [m]模式 [r]分流 [s]同步 [?]帮助",
        Tab::Nodes => "[/]搜索 [p/P]测速 [b]优选 [t]排序 [n]下个",
        Tab::Profiles => "[i/u]导入 [l]登录 [y]同步 [a]启用 [d]删除",
        Tab::Logs => "[/]搜索 [f]级别 [空格]暂停 [d]诊断 [e]导出",
        Tab::Settings => "[↑↓]选择 [Enter]修改 [K/O]内核 [U]更新",
    };
    let hint = if area.width < 72 {
        "[q]分离 [Q]断开停止 [?]帮助".into()
    } else {
        format!("{hint}  [q]分离 [Q]断开停止")
    };
    let footer = Paragraph::new(Line::from(Span::styled(hint, Style::default().fg(MUTED))))
        .block(
            Block::default()
                .borders(Borders::TOP)
                .border_style(Style::default().fg(MUTED)),
        )
        .wrap(Wrap { trim: true });
    frame.render_widget(footer, area);
}

fn centered_rect(percent_x: u16, percent_y: u16, r: Rect) -> Rect {
    let popup_v = Layout::default()
        .direction(Direction::Vertical)
        .constraints([
            Constraint::Percentage((100 - percent_y) / 2),
            Constraint::Percentage(percent_y),
            Constraint::Percentage((100 - percent_y) / 2),
        ])
        .split(r);
    Layout::default()
        .direction(Direction::Horizontal)
        .constraints([
            Constraint::Percentage((100 - percent_x) / 2),
            Constraint::Percentage(percent_x),
            Constraint::Percentage((100 - percent_x) / 2),
        ])
        .split(popup_v[1])[1]
}

fn render_modal(frame: &mut Frame, modal: &ModalState, area: Rect, app: &TuiApp) {
    let popup = if area.width < 96 || area.height < 30 {
        centered_rect(95, 84, area)
    } else {
        centered_rect(80, 76, area)
    };
    frame.render_widget(Clear, popup);

    let block = |title: &str| {
        Block::default()
            .borders(Borders::ALL)
            .border_style(Style::default().fg(GOLD))
            .title(Span::styled(
                format!(" {title} "),
                Style::default().fg(GOLD).add_modifier(Modifier::BOLD),
            ))
    };

    match modal {
        ModalState::Confirm { prompt, .. } => {
            frame.render_widget(
                Paragraph::new(format!("{prompt}\n\n[y]确认    [n/Esc]取消"))
                    .block(block("确认操作"))
                    .wrap(Wrap { trim: false }),
                popup,
            );
        }
        ModalState::OfflineCore(path) => {
            frame.render_widget(Paragraph::new(format!("请输入官方 sing-box .tar.gz 归档路径\n\n▶ {path}\n\n[Enter]校验安装   [Esc]取消"))
                .block(block("离线内核安装")).wrap(Wrap {trim:false}),popup);
        }
        ModalState::Devices {
            items, selected, ..
        } => {
            let mut lines = vec![Line::from("[↑↓]选择   [d]撤销其他设备   [Esc]返回")];
            if items.is_empty() {
                lines.push(Line::from("暂无设备记录"));
            }
            for (idx, d) in items.iter().enumerate().skip(selected.saturating_sub(3)) {
                let seen = chrono::DateTime::from_timestamp(d.last, 0)
                    .map(|t| {
                        t.with_timezone(&chrono::Local)
                            .format("%Y-%m-%d %H:%M")
                            .to_string()
                    })
                    .unwrap_or_default();
                lines.push(Line::from(Span::styled(
                    format!(
                        "{} {} {}  {}",
                        if *selected == idx { "▶" } else { " " },
                        d.name,
                        if d.current { "(当前)" } else { "" },
                        seen
                    ),
                    Style::default().fg(if *selected == idx { GOLD } else { TEXT }),
                )));
            }
            frame.render_widget(Paragraph::new(lines).block(block("SBM 设备管理")), popup);
        }
        ModalState::Help => {
            let help = [
                "1–5 / Tab / Shift+Tab   切换页面     ? 或 Esc 关闭帮助",
                "q / Ctrl+C 分离界面并保留连接     Q 断开并停止后台",
                "",
                "概览   c 连接或断开   x 取消启动   s 同步   R 核查恢复",
                "       m 切换接入方式   r 本地代理分流   K 在线安装内核",
                "节点   / 搜索   f 协议   t 延迟排序   Enter 选中   n 下个",
                "       p 单测   P 全测   b 测速优选   Esc 清除搜索或取消测速",
                "配置   i 文件   u 订阅   a 启用   y 刷新   b 回退   d 删除",
                "       l 登录   L 退出   A 公告   M 标已读   D 设备管理",
                "预览   F2 授权 HTTP 规则   F3 仅保存   Enter 检查 / 提交",
                "日志   / 搜索   f 级别   空格 暂停/追踪   g 顶部   d 诊断",
                "       j/k 滚动   e 导出   C 清空   Esc 清除搜索",
                "设置   K 在线安装   O 离线安装   U 检查更新",
                "规则   Enter 新增   ←/→ 选择   e 编辑   d 删除   X 清空",
            ]
            .join("\n");
            render_text(
                frame,
                popup,
                block("快捷键 · ↑↓ 滚动"),
                &help,
                app.modal_scroll,
            );
        }
        ModalState::ImportFile { path, name, focus } => {
            let f0 = if *focus == 0 { GOLD } else { TEXT };
            let f1 = if *focus == 1 { GOLD } else { TEXT };
            let lines = vec![
                Line::from("请输入本地 sing-box JSON 配置文件绝对或相对路径："),
                Line::from(""),
                Line::from(Span::styled(
                    format!("{} 文件路径: {path}", if *focus == 0 { "▶" } else { " " }),
                    Style::default().fg(f0),
                )),
                Line::from(Span::styled(
                    format!(
                        "{} 配置名称(可选): {name}",
                        if *focus == 1 { "▶" } else { " " }
                    ),
                    Style::default().fg(f1),
                )),
                Line::from(""),
                Line::from(Span::styled(
                    "[Tab]切换输入框  [Enter]预览并检查  [Esc]取消",
                    Style::default().fg(MUTED),
                )),
            ];
            frame.render_widget(
                Paragraph::new(lines)
                    .block(block("导入本地配置文件"))
                    .wrap(Wrap { trim: false }),
                popup,
            );
        }
        ModalState::ImportUrl {
            url,
            name,
            allow_http,
            focus,
        } => {
            let lines = vec![
                Line::from("请输入远程配置订阅地址（推荐使用 HTTPS）："),
                Line::from(""),
                Line::from(Span::styled(
                    format!("{} 订阅 URL: {url}", if *focus == 0 { "▶" } else { " " }),
                    Style::default().fg(if *focus == 0 { GOLD } else { TEXT }),
                )),
                Line::from(Span::styled(
                    format!(
                        "{} 配置名称(可选): {name}",
                        if *focus == 1 { "▶" } else { " " }
                    ),
                    Style::default().fg(if *focus == 1 { GOLD } else { TEXT }),
                )),
                Line::from(Span::styled(
                    format!(
                        "{} 允许明文 HTTP (Space 切换): [{}]",
                        if *focus == 2 { "▶" } else { " " },
                        if *allow_http { "x" } else { " " }
                    ),
                    Style::default().fg(if *focus == 2 { GOLD } else { TEXT }),
                )),
                Line::from(""),
                Line::from(Span::styled(
                    "[Tab]切换  [Space]勾选HTTP  [Enter]拉取预览  [Esc]取消",
                    Style::default().fg(MUTED),
                )),
            ];
            frame.render_widget(
                Paragraph::new(lines)
                    .block(block("从 URL 导入配置"))
                    .wrap(Wrap { trim: false }),
                popup,
            );
        }
        ModalState::PortalLogin {
            base_url,
            username,
            password,
            focus,
        } => {
            let masked = "*".repeat(password.chars().count());
            let lines = vec![
                Line::from("登录 SBM 用户门户获取授权节点配置（密码不落盘）："),
                Line::from(""),
                Line::from(Span::styled(
                    format!(
                        "{} 门户地址: {base_url}",
                        if *focus == 0 { "▶" } else { " " }
                    ),
                    Style::default().fg(if *focus == 0 { GOLD } else { TEXT }),
                )),
                Line::from(Span::styled(
                    format!(
                        "{} 用户名  : {username}",
                        if *focus == 1 { "▶" } else { " " }
                    ),
                    Style::default().fg(if *focus == 1 { GOLD } else { TEXT }),
                )),
                Line::from(Span::styled(
                    format!("{} 密码    : {masked}", if *focus == 2 { "▶" } else { " " }),
                    Style::default().fg(if *focus == 2 { GOLD } else { TEXT }),
                )),
                Line::from(""),
                Line::from(Span::styled(
                    "[Tab]切换  [Enter]登录并预览配置  [Esc]取消",
                    Style::default().fg(MUTED),
                )),
            ];
            frame.render_widget(
                Paragraph::new(lines)
                    .block(block("登录 SBM 账号"))
                    .wrap(Wrap { trim: false }),
                popup,
            );
        }
        ModalState::PortalWaiting {
            applied,
            enabled,
            reason,
            servers,
            selected,
            ..
        } => {
            let mut lines = vec![
                Line::from(format!(
                    "每 10 秒自动复查 · 生效 {applied}/{enabled}（{reason}）"
                )),
                Line::from(""),
            ];
            if servers.is_empty() {
                lines.push(Line::from("暂无已就绪地区，可稍后按 r 重新检查。"));
            } else {
                lines.push(Line::from("可先选择以下已就绪地区导入："));
                for (i, (id, label)) in servers.iter().enumerate() {
                    let prefix = if i == *selected { "▶ " } else { "  " };
                    lines.push(Line::from(Span::styled(
                        format!("{prefix}{label} ({id})"),
                        Style::default().fg(if i == *selected { GOLD } else { TEXT }),
                    )));
                }
            }
            lines.push(Line::from(""));
            lines.push(Line::from(Span::styled(
                "[r]重新检查全量  [Enter]导入选中地区  [Esc]取消并撤销会话",
                Style::default().fg(MUTED),
            )));
            frame.render_widget(
                Paragraph::new(lines)
                    .block(block("等待 SBM 节点下发"))
                    .wrap(Wrap { trim: false }),
                popup,
            );
        }
        ModalState::PreviewConfirm {
            preview,
            profile_name,
            stage_result,
            staging,
        } => {
            let sum = &preview.summary;
            let mut lines = vec![
                Line::from(format!("配置名称（可直接编辑）: {profile_name}")),
                Line::from(format!(
                    "节点数: {}  ·  规则集: {}  ·  路由规则: {}  ·  DNS: {}",
                    sum.node_count, sum.rule_set_count, sum.route_rule_count, sum.dns_server_count
                )),
                Line::from(format!(
                    "选择组: {}  ·  默认节点: {}",
                    sum.selector_tag.as_deref().unwrap_or("无"),
                    sum.default_node.as_deref().unwrap_or("无")
                )),
            ];
            if !preview.risks.is_empty() {
                lines.push(Line::from(""));
                lines.push(Line::from(Span::styled(
                    "风险提示：",
                    Style::default().fg(AMBER),
                )));
                for r in preview.risks.iter().take(4) {
                    lines.push(Line::from(format!("  ! {r}")));
                }
            }
            if !sum.blocking_issues.is_empty() {
                lines.push(Line::from(""));
                lines.push(Line::from(Span::styled(
                    "阻断项（不可启用，仅可按 F3 保存查看）：",
                    Style::default().fg(CRIMSON),
                )));
                for issue in sum.blocking_issues.iter().take(4) {
                    lines.push(Line::from(format!(
                        "  ✗ [{}] {}",
                        issue.field_path, issue.message
                    )));
                }
            }
            lines.push(Line::from(""));
            if preview.summary.has_http_rules && stage_result.is_none() {
                let hosts = preview
                    .summary
                    .rule_sources
                    .iter()
                    .filter(|r| r.is_http)
                    .filter_map(|r| r.host.as_deref())
                    .collect::<Vec<_>>();
                lines.push(Line::from(Span::styled(
                    format!(
                        "[F2] 允许明文 HTTP 规则 [{}] · {}",
                        if app.http_rules_confirmed { "x" } else { " " },
                        hosts.join(", ")
                    ),
                    Style::default().fg(AMBER),
                )));
            }
            if *staging {
                lines.push(Line::from(Span::styled(
                    "⟳ 正在下载规则快照并运行 sing-box check，请稍候…",
                    Style::default().fg(AMBER),
                )));
            } else if let Some(staged) = stage_result {
                for diff in staged.diff_summary.iter().take(3) {
                    lines.push(Line::from(format!("变更 · {diff}")));
                }
                if !staged.changed_rules.is_empty() {
                    lines.push(Line::from(format!(
                        "变更规则 · {}",
                        staged.changed_rules.join(", ")
                    )));
                }
                lines.push(Line::from(Span::styled(
                    format!(
                        "✓ 规则已暂存 ({}/{}) · {}",
                        staged.staged_count, staged.total_count, staged.kernel_check_message
                    ),
                    Style::default().fg(EMERALD),
                )));
                lines.push(Line::from(Span::styled(
                    "[Enter]保存并设为当前配置  [Esc]取消",
                    Style::default().fg(GOLD),
                )));
            } else {
                lines.push(Line::from(Span::styled(
                    "[Enter]确认下载规则并检查  [F3]仅保存  [Esc]放弃",
                    Style::default().fg(GOLD),
                )));
            }
            frame.render_widget(
                Paragraph::new(lines)
                    .block(block("配置导入预览与安全确认"))
                    .wrap(Wrap { trim: false }),
                popup,
            );
        }
        ModalState::SetPort { port_text } => {
            let lines = vec![
                Line::from("设置本地代理（HTTP + SOCKS5 mixed）监听端口（1024–65535）："),
                Line::from(""),
                Line::from(Span::styled(
                    format!("▶ 端口: {port_text}"),
                    Style::default().fg(GOLD),
                )),
                Line::from(""),
                Line::from(Span::styled(
                    "[Enter]保存  [Esc]取消",
                    Style::default().fg(MUTED),
                )),
            ];
            frame.render_widget(
                Paragraph::new(lines)
                    .block(block("修改本地代理端口"))
                    .wrap(Wrap { trim: false }),
                popup,
            );
        }
        ModalState::AddIpRule {
            cidr,
            target_proxy,
            focus,
        } => {
            let lines = vec![
                Line::from("新增自定义 IP / CIDR 分流规则（例如 10.0.0.0/8 或 1.1.1.1/32）："),
                Line::from(""),
                Line::from(Span::styled(
                    format!("{} CIDR/IP: {cidr}", if *focus == 0 { "▶" } else { " " }),
                    Style::default().fg(if *focus == 0 { GOLD } else { TEXT }),
                )),
                Line::from(Span::styled(
                    format!(
                        "{} 策略 (Space 切换): {}",
                        if *focus == 1 { "▶" } else { " " },
                        if *target_proxy {
                            "走代理 (Proxy)"
                        } else {
                            "直连 (Direct)"
                        }
                    ),
                    Style::default().fg(if *focus == 1 { GOLD } else { TEXT }),
                )),
                Line::from(""),
                Line::from(Span::styled(
                    "[Tab]切换  [Space]切换策略  [Enter]添加  [Esc]取消",
                    Style::default().fg(MUTED),
                )),
            ];
            frame.render_widget(
                Paragraph::new(lines)
                    .block(block("添加自定义 IP 规则"))
                    .wrap(Wrap { trim: false }),
                popup,
            );
        }
        ModalState::AddAppRule {
            value,
            is_path,
            target,
            focus,
        } => {
            let target_str = match target {
                AppRuleTarget::Direct => "直连 (Direct)",
                AppRuleTarget::Proxy => "代理 (Proxy)",
                AppRuleTarget::Block => "拦截 (Block)",
            };
            let lines = vec![
                Line::from("新增进程分流规则（Linux 进程名如 curl，或绝对路径如 /usr/bin/curl）："),
                Line::from(""),
                Line::from(Span::styled(
                    format!(
                        "{} 进程名/路径: {value}",
                        if *focus == 0 { "▶" } else { " " }
                    ),
                    Style::default().fg(if *focus == 0 { GOLD } else { TEXT }),
                )),
                Line::from(Span::styled(
                    format!(
                        "{} 匹配方式 (Space): {}",
                        if *focus == 1 { "▶" } else { " " },
                        if *is_path {
                            "绝对路径"
                        } else {
                            "进程名"
                        }
                    ),
                    Style::default().fg(if *focus == 1 { GOLD } else { TEXT }),
                )),
                Line::from(Span::styled(
                    format!(
                        "{} 策略 (Space): {target_str}",
                        if *focus == 2 { "▶" } else { " " }
                    ),
                    Style::default().fg(if *focus == 2 { GOLD } else { TEXT }),
                )),
                Line::from(""),
                Line::from(Span::styled(
                    "[Tab]切换  [Space]切换选项  [Enter]添加  [Esc]取消",
                    Style::default().fg(MUTED),
                )),
            ];
            frame.render_widget(
                Paragraph::new(lines)
                    .block(block("添加进程分流规则"))
                    .wrap(Wrap { trim: false }),
                popup,
            );
        }
        ModalState::ConfirmExit { reason } => {
            let lines = vec![
                Line::from(Span::styled(
                    "尚未确认网络已完全还原：",
                    Style::default().fg(CRIMSON).add_modifier(Modifier::BOLD),
                )),
                Line::from(""),
                Line::from(reason.as_str()),
                Line::from(""),
                Line::from(Span::styled(
                    "[y]仍然退出  [n/Esc]留下来查看诊断",
                    Style::default().fg(GOLD),
                )),
            ];
            frame.render_widget(
                Paragraph::new(lines)
                    .block(block("退出确认"))
                    .wrap(Wrap { trim: false }),
                popup,
            );
        }
        ModalState::Message { title, body } => {
            render_text(
                frame,
                popup,
                block(&format!("{title} · ↑↓ 滚动 · Esc 关闭")),
                body,
                app.modal_scroll,
            );
        }
    }
}

fn render_text(frame: &mut Frame, popup: Rect, block: Block<'_>, body: &str, scroll: u16) {
    let inner = block.inner(popup);
    let width = usize::from(inner.width.max(1));
    let height: usize = body
        .lines()
        .map(|l| {
            unicode_width::UnicodeWidthStr::width(l)
                .max(1)
                .div_ceil(width)
        })
        .sum();
    let end = height
        .saturating_sub(inner.height as usize)
        .min(u16::MAX as usize) as u16;
    frame.render_widget(
        Paragraph::new(body)
            .wrap(Wrap { trim: false })
            .scroll((scroll.min(end), 0))
            .block(block),
        popup,
    );
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::BgMessage;
    use chengliu_app::{AppConfig, AppService, FakeKernelRuntime};
    use chengliu_linux_runtime::LinuxEnvironmentReport;
    use chengliu_storage::ProfileStore;
    use ratatui::{backend::TestBackend, Terminal};
    use std::sync::Arc;
    use tokio::sync::mpsc;

    fn make_test_app() -> (TuiApp, tempfile::TempDir) {
        let dir = tempfile::tempdir().unwrap();
        let store = ProfileStore::new(dir.path().to_path_buf()).unwrap();
        let svc = AppService::new(
            store,
            Arc::new(FakeKernelRuntime::new()),
            AppConfig::default(),
        )
        .unwrap();
        let (tx, _rx) = mpsc::unbounded_channel::<BgMessage>();
        let report = LinuxEnvironmentReport {
            os_pretty_name: "Ubuntu 26.04.1 LTS".into(),
            kernel_release: "7.0.0-generic".into(),
            is_wsl: false,
            wsl_distro: None,
            is_root: false,
            has_cap_net_admin: false,
            tun_device_exists: true,
            tun_device_accessible: true,
            has_ipv6_default_route: false,
            host_route_excludes: vec!["192.168.1.0/24".into(), "172.18.0.0/16".into()],
            existing_interfaces: vec!["lo".into(), "enp8s0".into()],
            dns_summary: "systemd-resolved (127.0.0.53)".into(),
            has_nft: true,
            has_iptables: true,
        };
        (
            TuiApp::new(
                crate::client::ServiceClient::Local(svc),
                dir.path().to_path_buf(),
                report,
                tx,
            ),
            dir,
        )
    }

    #[test]
    fn sword_cat_blinks_for_one_tick_and_tracks_the_connection() {
        let (mut app, _dir) = make_test_app();
        app.snapshot.phase = ConnectionPhase::Connected;
        assert_eq!(app.cat_face(), "=^.^=");
        for _ in 0..14 {
            assert!(!app.tick());
        }
        assert!(app.tick());
        assert_eq!(app.cat_face(), "=-.-=");
        assert!(app.tick());
        assert_eq!(app.cat_face(), "=^.^=");
        app.snapshot.phase = ConnectionPhase::Failed;
        assert_eq!(app.cat_face(), "=x.x=");
    }

    #[test]
    fn renders_all_tabs_and_help_modal_at_80x24_and_120x40() {
        let (mut app, _dir) = make_test_app();
        for (w, h) in [(80, 24), (120, 40)] {
            let backend = TestBackend::new(w, h);
            let mut terminal = Terminal::new(backend).unwrap();
            for tab in Tab::ALL {
                app.tab = tab;
                terminal.draw(|f| render(f, &app)).unwrap();
                let row = |y| -> String {
                    (0..w)
                        .map(|x| terminal.backend().buffer()[(x, y)].symbol())
                        .collect()
                };
                let footer = row(h - 1);
                assert!(row(0).contains(app.cat_face()));
                assert!(
                    footer.contains("[q]") && footer.contains("[Q]"),
                    "{tab:?} {footer}"
                );
            }
            let buf = terminal.backend().buffer();
            let top_rows: String = (0..3)
                .map(|y| {
                    let mut row = String::new();
                    let mut x = 0u16;
                    while x < w {
                        let sym = buf[(x, y)].symbol();
                        row.push_str(sym);
                        let step = unicode_width::UnicodeWidthStr::width(sym).max(1) as u16;
                        x = x.saturating_add(step);
                    }
                    row
                })
                .collect::<Vec<_>>()
                .join("\n");
            assert!(
                top_rows.contains("1概览") && top_rows.contains("5设置"),
                "All 5 tabs must be visible at {w}x{h}, got:\n{top_rows}"
            );
            app.modal = Some(ModalState::Help);
            app.set_toast("retry-message");
            terminal.draw(|f| render(f, &app)).unwrap();
            let result: String = (0..w)
                .map(|x| terminal.backend().buffer()[(x, h - 3)].symbol())
                .collect();
            assert!(result.contains("retry-message"), "{result}");
            app.toast = None;
            app.modal = None;
        }
    }
}
