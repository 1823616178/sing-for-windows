use crate::app::TuiApp;
use crate::ui::{
    format_duration, format_rate, phase_label_and_color, AMBER, CRIMSON, EMERALD, GOLD, MUTED, TEXT,
};
use chengliu_contract::ProxyMode;
use ratatui::{
    layout::{Constraint, Direction, Layout, Rect},
    style::{Modifier, Style},
    text::{Line, Span},
    widgets::{Block, Borders, Paragraph, Sparkline, Wrap},
    Frame,
};

fn volume(n: u64) -> String {
    if n < 1024 {
        format!("{n} B")
    } else {
        format_rate(Some(n)).trim_end_matches("/s").to_owned()
    }
}

pub fn render(frame: &mut Frame, app: &TuiApp, area: Rect) {
    let rows = Layout::default()
        .direction(Direction::Vertical)
        .constraints([
            Constraint::Length(9),
            Constraint::Length(6),
            Constraint::Min(4),
        ])
        .split(area);

    // Top row: Connection Summary + Proxy Env / Mode
    let top_cols = Layout::default()
        .direction(Direction::Horizontal)
        .constraints([Constraint::Percentage(52), Constraint::Percentage(48)])
        .split(rows[0]);

    let (phase_txt, phase_color) = phase_label_and_color(app.snapshot.phase);
    let active = app.active_profile();
    let profile_name = match &app.snapshot.running_profile {
        Some(r) => format!(
            "{} r{} · 待用 r{}",
            r.name,
            r.revision,
            active.map_or(0, |a| a.revision)
        ),
        None => active
            .map(|p| format!("{} r{}", p.name, p.revision))
            .unwrap_or_else(|| "按 3 导入或登录".into()),
    };
    let active_node = app
        .snapshot
        .active_node
        .as_deref()
        .or(app.snapshot.preferred_node.as_deref())
        .unwrap_or("—");
    let core_txt = if app.snapshot.core.verified {
        format!(
            "v{} ({}) ✓",
            app.snapshot.core.target_version, app.snapshot.core.target_arch
        )
    } else {
        format!("v{} 未安装（按 K 安装）", app.snapshot.core.target_version)
    };

    let summary_lines = vec![
        Line::from(vec![
            Span::styled("状态  : ", Style::default().fg(MUTED)),
            Span::styled(
                phase_txt,
                Style::default()
                    .fg(phase_color)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::styled("   时长: ", Style::default().fg(MUTED)),
            Span::styled(
                format_duration(app.snapshot.elapsed_secs),
                Style::default().fg(TEXT),
            ),
        ]),
        Line::from(vec![
            Span::styled("配置  : ", Style::default().fg(MUTED)),
            Span::styled(profile_name, Style::default().fg(TEXT)),
        ]),
        Line::from(vec![
            Span::styled("节点  : ", Style::default().fg(MUTED)),
            Span::styled(
                active_node,
                Style::default().fg(GOLD).add_modifier(Modifier::BOLD),
            ),
        ]),
        Line::from(vec![
            Span::styled("核心  : ", Style::default().fg(MUTED)),
            Span::styled(
                core_txt,
                Style::default().fg(if app.snapshot.core.verified {
                    EMERALD
                } else {
                    AMBER
                }),
            ),
        ]),
        Line::from(vec![
            Span::styled("速率  : ", Style::default().fg(MUTED)),
            Span::styled(
                format!("↓ {}", format_rate(app.snapshot.download_bps)),
                Style::default().fg(EMERALD),
            ),
            Span::raw("   "),
            Span::styled(
                format!("↑ {}", format_rate(app.snapshot.upload_bps)),
                Style::default().fg(GOLD),
            ),
        ]),
        Line::from(format!(
            "累计约: ↓ {}  ↑ {}",
            volume(app.snapshot.traffic_totals.down),
            volume(app.snapshot.traffic_totals.up)
        )),
        Line::from(vec![
            Span::styled("操作  : ", Style::default().fg(MUTED)),
            Span::styled(
                if app.is_connected_or_degraded() {
                    "[c] 断开  [s] 重新同步"
                } else if app.is_busy_connecting() {
                    "[x] 取消启动"
                } else {
                    "[Enter/c] 启动连接"
                },
                Style::default().fg(GOLD),
            ),
        ]),
    ];

    frame.render_widget(
        Paragraph::new(summary_lines)
            .block(
                Block::default()
                    .borders(Borders::ALL)
                    .border_style(Style::default().fg(MUTED))
                    .title({
                        #[cfg(unix)]
                        let pid = app.service.daemon_pid();
                        #[cfg(not(unix))]
                        let pid: Option<u32> = None;
                        pid.map_or_else(
                            || " 连接概览 ".to_owned(),
                            |p| format!(" 连接概览 · PID {p} "),
                        )
                    }),
            )
            .wrap(Wrap { trim: true }),
        top_cols[0],
    );

    let mode_label = match app.effective_proxy_mode() {
        ProxyMode::LocalProxy => "本地代理 (LocalProxy)",
        ProxyMode::Tun => "全局网卡 (Linux TUN)",
    };
    let routing_label = if app.effective_proxy_mode() == ProxyMode::Tun {
        "按配置规则"
    } else {
        app.effective_routing_mode().as_clash_mode()
    };
    let port = app.effective_local_port();
    let export_cmd = format!(
        "export http_proxy=http://127.0.0.1:{port} https_proxy=http://127.0.0.1:{port} all_proxy=socks5h://127.0.0.1:{port}"
    );
    let access_lines = vec![
        Line::from(vec![
            Span::styled("接入模式: ", Style::default().fg(MUTED)),
            Span::styled(mode_label, Style::default().fg(TEXT)),
        ]),
        Line::from(vec![
            Span::styled("分流模式: ", Style::default().fg(MUTED)),
            Span::styled(routing_label, Style::default().fg(GOLD)),
            Span::styled(
                if app.effective_proxy_mode() == ProxyMode::Tun {
                    "  [m]换接入"
                } else {
                    "  [r]切换"
                },
                Style::default().fg(MUTED),
            ),
        ]),
        Line::from(vec![
            Span::styled("Shell代理: ", Style::default().fg(MUTED)),
            Span::styled(
                if app.effective_proxy_mode() == ProxyMode::LocalProxy {
                    export_cmd
                } else {
                    "TUN 接管全机流量，无需设置代理环境变量".to_string()
                },
                Style::default().fg(EMERALD),
            ),
        ]),
        Line::from(vec![
            Span::styled("DNS环境 : ", Style::default().fg(MUTED)),
            Span::styled(&app.env_report.dns_summary, Style::default().fg(TEXT)),
        ]),
    ];

    frame.render_widget(
        Paragraph::new(access_lines)
            .block(
                Block::default()
                    .borders(Borders::ALL)
                    .border_style(Style::default().fg(MUTED))
                    .title(" 接入与环境 "),
            )
            .wrap(Wrap { trim: false }),
        top_cols[1],
    );

    // Middle row: 60s Traffic Sparkline
    let down_data: Vec<u64> = app
        .snapshot
        .traffic_history
        .iter()
        .map(|p| p.download_bps)
        .collect();
    let spark = Sparkline::default()
        .block(
            Block::default()
                .borders(Borders::ALL)
                .border_style(Style::default().fg(MUTED))
                .title(format!(
                    " 实时下行 · 最近 {} 个采样 · ↓{} ↑{} ",
                    down_data.len(),
                    format_rate(app.snapshot.download_bps),
                    format_rate(app.snapshot.upload_bps)
                )),
        )
        .data(&down_data)
        .style(Style::default().fg(EMERALD));
    frame.render_widget(spark, rows[1]);

    // Bottom row: Error / Recovery / Recent Logs
    let mut bottom_lines: Vec<Line> = Vec::new();
    if !app.snapshot.recovery_items.is_empty() {
        bottom_lines.push(Line::from(Span::styled(
            format!(
                "⚠ 发现 {} 项未清理残留（按 R 重新核查）：",
                app.snapshot.recovery_items.len()
            ),
            Style::default().fg(CRIMSON).add_modifier(Modifier::BOLD),
        )));
        for item in app.snapshot.recovery_items.iter().take(3) {
            bottom_lines.push(Line::from(format!(
                "  - [{}] {}",
                item.category, item.description
            )));
        }
    } else if let Some(err) = &app.snapshot.last_error {
        bottom_lines.push(Line::from(Span::styled(
            format!("✗ 最近错误 [{:?}]: {}", err.code, err.user_message),
            Style::default().fg(CRIMSON),
        )));
    }
    for log in app.snapshot.logs.iter().take(4) {
        let color = match log.level {
            chengliu_contract::LogLevel::Error => CRIMSON,
            chengliu_contract::LogLevel::Warn => AMBER,
            chengliu_contract::LogLevel::Info => MUTED,
        };
        bottom_lines.push(Line::from(Span::styled(
            format!("  • {}", log.message),
            Style::default().fg(color),
        )));
    }
    if bottom_lines.is_empty() {
        bottom_lines.push(Line::from(Span::styled(
            "一切就绪。按 3 导入配置或登录 SBM，按 c 启动连接。",
            Style::default().fg(MUTED),
        )));
    }

    frame.render_widget(
        Paragraph::new(bottom_lines)
            .block(
                Block::default()
                    .borders(Borders::ALL)
                    .border_style(Style::default().fg(MUTED))
                    .title(" 状态动态与诊断 "),
            )
            .wrap(Wrap { trim: true }),
        rows[2],
    );
}
