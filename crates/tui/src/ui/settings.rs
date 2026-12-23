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
                ProxyMode::LocalProxy => "本地代理".into(),
                ProxyMode::Tun => "Linux TUN".into(),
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
        ("离线内核安装", "[O] 选择归档".into()),
        (
            "自定义 IP 规则",
            format!("{} 条", prefs.ip_routing.rules.len()),
        ),
        (
            "自定义进程规则",
            format!("{} 条", prefs.app_routing.rules.len()),
        ),
        (
            "在线安装内核 [K]",
            if app.snapshot.core.verified {
                format!("v{} 就绪", app.snapshot.core.target_version)
            } else {
                format!("v{} 未安装", app.snapshot.core.target_version)
            },
        ),
        (
            "检查更新 [U]",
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

    let table = Table::new(
        rows,
        [Constraint::Percentage(56), Constraint::Percentage(44)],
    )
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
        Span::styled("可用 (root)", Style::default().fg(EMERALD))
    } else if env.tun_device_exists {
        Span::styled(
            "需要 root 权限（请使用 sudo chengliu-tui 启动）",
            Style::default().fg(AMBER),
        )
    } else {
        Span::styled("缺少 /dev/net/tun", Style::default().fg(AMBER))
    };

    let mut env_lines = vec![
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
    ];
    let selected = app.settings_selected;
    if matches!(selected, 4 | 5) {
        let values: Vec<_> = if selected == 4 {
            prefs
                .ip_routing
                .rules
                .iter()
                .map(|r| format!("{} → {:?}", r.cidr, r.target))
                .collect()
        } else {
            prefs
                .app_routing
                .rules
                .iter()
                .map(|r| format!("{} → {:?}", r.value, r.target))
                .collect()
        };
        env_lines = vec![
            Line::from("Enter 新增 · ←/→ 选择规则"),
            Line::from("e 编辑 · d 删除 · X 清空"),
            Line::from("保存后需重连生效"),
            Line::from(""),
        ];
        if values.is_empty() {
            env_lines.push(Line::from("尚无自定义规则"));
        }
        let start = app.rule_cursor.saturating_sub(2);
        for (idx, text) in values.iter().enumerate().skip(start) {
            let current = idx == app.rule_cursor;
            env_lines.push(Line::from(Span::styled(
                format!("{} {}. {text}", if current { "▶" } else { " " }, idx + 1),
                Style::default().fg(if current { GOLD } else { TEXT }),
            )));
        }
    } else {
        env_lines.push(Line::from("TUN 自动排除上方宿主网段"));
        if app
            .snapshot
            .active_local_proxy_port
            .is_some_and(|p| p != prefs.local_proxy_port)
        {
            env_lines.push(Line::from("端口变更待重连生效"));
        }
    }

    frame.render_widget(
        Paragraph::new(env_lines)
            .style(Style::default().fg(TEXT))
            .block(
                Block::default()
                    .borders(Borders::ALL)
                    .border_style(Style::default().fg(MUTED))
                    .title(if matches!(selected, 4 | 5) {
                        " 分流规则 "
                    } else {
                        " 运行环境探测 "
                    }),
            )
            .wrap(Wrap { trim: false }),
        cols[1],
    );
}
