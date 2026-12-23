use crate::app::TuiApp;
use crate::ui::{AMBER, EMERALD, GOLD, MUTED, TEXT};
use chengliu_contract::ProxyMode;
use ratatui::{
    layout::{Constraint, Direction, Layout, Rect},
    style::{Modifier, Style},
    text::{Line, Span},
    widgets::{Block, Borders, Cell, Paragraph, Row, Table, TableState, Wrap},
    Frame,
};

pub fn render(frame: &mut Frame, app: &TuiApp, area: Rect) {
    let cols = Layout::default()
        .direction(Direction::Horizontal)
        .constraints([Constraint::Percentage(56), Constraint::Percentage(44)])
        .split(area);

    let prefs = &app.snapshot.preferences;
    let items: [(&str, String); 8] = [
        (
            "代理接入模式",
            match prefs.proxy_mode {
                ProxyMode::LocalProxy => "本地代理 (LocalProxy · 免 root)".into(),
                ProxyMode::Tun => "全局网卡 (Linux TUN)".into(),
            },
        ),
        (
            "本地代理分流模式",
            prefs.local_proxy_routing_mode.as_clash_mode().to_string(),
        ),
        (
            "本地代理端口",
            format!("127.0.0.1:{}", prefs.local_proxy_port),
        ),
        (
            "绕过局域网地址",
            if prefs.bypass_local_addresses {
                "开启".into()
            } else {
                "关闭".into()
            },
        ),
        (
            "自定义 IP 规则 (Enter 添加 / X 清空)",
            format!("{} 条", prefs.ip_routing.rules.len()),
        ),
        (
            "自定义进程规则 (Enter 添加 / X 清空)",
            format!("{} 条", prefs.app_routing.rules.len()),
        ),
        (
            "代理核心 sing-box (Enter/K 安装校验)",
            if app.snapshot.core.verified {
                format!(
                    "v{} ({}) 已就绪",
                    app.snapshot.core.target_version, app.snapshot.core.target_arch
                )
            } else {
                format!("v{} 未安装", app.snapshot.core.target_version)
            },
        ),
        (
            "应用更新检查 (Enter/U 检查)",
            app.snapshot
                .app_update
                .message
                .clone()
                .unwrap_or_else(|| format!("当前 v{}", app.snapshot.app_version)),
        ),
    ];

    let rows: Vec<Row> = items
        .iter()
        .map(|(k, v)| Row::new(vec![Cell::from(*k), Cell::from(v.clone())]))
        .collect();

    let table = Table::new(rows, [Constraint::Percentage(56), Constraint::Percentage(44)])
        .header(
            Row::new(["设置项", "当前值"])
                .style(Style::default().fg(GOLD).add_modifier(Modifier::BOLD)),
        )
        .block(
            Block::default()
                .borders(Borders::ALL)
                .border_style(Style::default().fg(MUTED))
                .title(" 参数与内核管理 "),
        )
        .row_highlight_style(
            Style::default()
                .bg(ratatui::style::Color::Rgb(36, 42, 40))
                .fg(GOLD)
                .add_modifier(Modifier::BOLD),
        )
        .highlight_symbol("▶ ");

    let mut state = TableState::default().with_selected(Some(app.settings_selected));
    frame.render_stateful_widget(table, cols[0], &mut state);

    let env = &app.env_report;
    let tun_status = if app.snapshot.capabilities.supports_tun {
        Span::styled("可用 (root 或 CAP_NET_ADMIN)", Style::default().fg(EMERALD))
    } else if env.tun_device_exists {
        Span::styled(
            "需提权（sudo 启动或对 sing-box 执行 setcap）",
            Style::default().fg(AMBER),
        )
    } else {
        Span::styled("缺少 /dev/net/tun", Style::default().fg(AMBER))
    };

    let env_lines = vec![
        Line::from(format!("系统: {}", env.os_pretty_name)),
        Line::from(format!("内核: {}", env.kernel_release)),
        Line::from(format!(
            "环境: {}",
            if env.is_wsl {
                format!("WSL2 ({})", env.wsl_distro.as_deref().unwrap_or("default"))
            } else {
                "无头 Linux".into()
            }
        )),
        Line::from(vec![Span::raw("TUN : "), tun_status]),
        Line::from(format!("DNS : {}", env.dns_summary)),
        Line::from(format!(
            "IPv6: {}",
            if env.has_ipv6_default_route {
                "双栈"
            } else {
                "仅 IPv4（自动收敛）"
            }
        )),
        Line::from(format!(
            "排除网段 ({}): {}",
            env.host_route_excludes.len(),
            if env.host_route_excludes.is_empty() {
                "无".to_string()
            } else {
                env.host_route_excludes.join(", ")
            }
        )),
        Line::from(""),
        Line::from(Span::styled(
            "自定义 IP 规则预览：",
            Style::default().fg(GOLD),
        )),
        Line::from(if prefs.ip_routing.rules.is_empty() {
            "  （空）".to_string()
        } else {
            prefs
                .ip_routing
                .rules
                .iter()
                .take(4)
                .map(|r| format!("{} -> {:?}", r.cidr, r.target))
                .collect::<Vec<_>>()
                .join("; ")
        }),
        Line::from(Span::styled(
            "自定义进程规则预览：",
            Style::default().fg(GOLD),
        )),
        Line::from(if prefs.app_routing.rules.is_empty() {
            "  （空）".to_string()
        } else {
            prefs
                .app_routing
                .rules
                .iter()
                .take(4)
                .map(|r| format!("{} -> {:?}", r.value, r.target))
                .collect::<Vec<_>>()
                .join("; ")
        }),
    ];

    frame.render_widget(
        Paragraph::new(env_lines)
            .style(Style::default().fg(TEXT))
            .block(
                Block::default()
                    .borders(Borders::ALL)
                    .border_style(Style::default().fg(MUTED))
                    .title(" 运行环境探测 "),
            )
            .wrap(Wrap { trim: false }),
        cols[1],
    );
}
