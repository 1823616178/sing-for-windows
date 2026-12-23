use crate::app::TuiApp;
use crate::ui::{AMBER, CRIMSON, EMERALD, GOLD, MUTED, TEXT};
use chengliu_contract::ProfileSourceKind;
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
        .constraints([Constraint::Percentage(58), Constraint::Percentage(42)])
        .split(area);

    // Left: Profiles list
    if app.snapshot.profiles.is_empty() {
        let p = Paragraph::new(
            "尚无配置。\n\n• 按 [i] 导入本地 sing-box JSON\n• 按 [u] 从远程 URL 导入\n• 按 [l] 登录 SBM 用户门户获取配置",
        )
        .style(Style::default().fg(MUTED))
        .block(
            Block::default()
                .borders(Borders::ALL)
                .border_style(Style::default().fg(MUTED))
                .title(" 本地配置列表 "),
        )
        .wrap(Wrap { trim: false });
        frame.render_widget(p, cols[0]);
    } else {
        let rows: Vec<Row> = app
            .snapshot
            .profiles
            .iter()
            .map(|p| {
                let mark = if p.is_active { "★" } else { " " };
                let source = match p.source_kind {
                    ProfileSourceKind::LocalFile => "文件",
                    ProfileSourceKind::RemoteUrl => "URL",
                    ProfileSourceKind::SbmPortal => "SBM",
                };
                let status = if !p.can_activate {
                    Cell::from(Span::styled("受阻", Style::default().fg(CRIMSON)))
                } else if p.rules_ready && p.check_passed {
                    Cell::from(Span::styled("就绪", Style::default().fg(EMERALD)))
                } else {
                    Cell::from(Span::styled("待检", Style::default().fg(AMBER)))
                };
                Row::new(vec![
                    Cell::from(mark),
                    Cell::from(p.name.clone()),
                    Cell::from(source),
                    Cell::from(format!("r{}", p.revision)),
                    Cell::from(format!("{}", p.node_count)),
                    status,
                ])
            })
            .collect();

        let table = Table::new(
            rows,
            [
                Constraint::Length(3),
                Constraint::Min(14),
                Constraint::Length(5),
                Constraint::Length(4),
                Constraint::Length(5),
                Constraint::Length(6),
            ],
        )
        .header(
            Row::new(["", "名称", "来源", "版", "节点", "状态"])
                .style(Style::default().fg(GOLD).add_modifier(Modifier::BOLD)),
        )
        .block(
            Block::default()
                .borders(Borders::ALL)
                .border_style(Style::default().fg(MUTED))
                .title(format!(" 配置列表 ({}) ", app.snapshot.profiles.len())),
        )
        .row_highlight_style(
            Style::default()
                .bg(ratatui::style::Color::Rgb(36, 42, 40))
                .fg(GOLD)
                .add_modifier(Modifier::BOLD),
        )
        .highlight_symbol("▶");

        let mut state = TableState::default().with_selected(Some(app.profile_selected));
        frame.render_stateful_widget(table, cols[0], &mut state);
    }

    // Right: SBM Portal account info + selected profile detail
    let mut lines: Vec<Line> = Vec::new();
    if app.snapshot.portal_profile_id.is_some() {
        lines.push(Line::from(Span::styled(
            "● SBM 账号已登录",
            Style::default().fg(EMERALD).add_modifier(Modifier::BOLD),
        )));
        if let Some(ov) = &app.portal_overview {
            let account = &ov.account;
            let user = if account.display_name.trim().is_empty() {
                &account.user_name
            } else {
                &account.display_name
            };
            let group = if account.groups.is_empty() {
                "—".into()
            } else {
                account.groups.join("、")
            };
            lines.push(Line::from(format!("账号 {user} · 用户组 {group}")));
            lines.push(Line::from(format!("本期流量 {}", account.usage())));
            let expiry = account
                .expires_ts
                .and_then(|ts| chrono::DateTime::from_timestamp(ts, 0))
                .map(|dt| {
                    dt.with_timezone(&chrono::Local)
                        .format("%Y-%m-%d")
                        .to_string()
                })
                .unwrap_or_else(|| "未设置".into());
            lines.push(Line::from(format!("到期 {expiry}")));
            if let Some(reason) = &account.config_blocked_reason {
                lines.push(Line::from(Span::styled(
                    format!("⚠ 限制原因: {reason}"),
                    Style::default().fg(CRIMSON),
                )));
            }
        } else if let Some(err) = &app.portal_error {
            lines.push(Line::from(Span::styled(
                format!("状态刷新失败: {err}"),
                Style::default().fg(AMBER),
            )));
        } else {
            lines.push(Line::from(Span::styled(
                "正在获取账号概览…",
                Style::default().fg(MUTED),
            )));
        }

        if let Some(ann) = &app.portal_announcements {
            let unread = ann
                .get("unread_count")
                .and_then(|v| v.as_u64())
                .unwrap_or(0);
            let total = ann
                .get("items")
                .and_then(|v| v.as_array())
                .map(|a| a.len())
                .unwrap_or(0);
            lines.push(Line::from(format!(
                "公告: 共 {total} 条（未读 {unread} 条，按 A 查看）"
            )));
        }
        lines.push(Line::from(Span::styled(
            "[y]同步 [D]设备 [M]已读 [L]退出",
            Style::default().fg(GOLD),
        )));
    } else {
        lines.push(Line::from(Span::styled(
            "○ 未登录 SBM 门户账号",
            Style::default().fg(MUTED),
        )));
        lines.push(Line::from("按 [l] 输入门户地址与账密即可登录并拉取节点。"));
    }

    if let Some(p) = app.snapshot.profiles.get(app.profile_selected) {
        lines.push(Line::from(""));
        lines.push(Line::from(Span::styled(
            format!("选中配置: {}", p.name),
            Style::default().fg(GOLD).add_modifier(Modifier::BOLD),
        )));
        lines.push(Line::from(format!(
            "修订: r{}  ·  可回退: {}",
            p.revision,
            if p.has_rollback { "是 (按 b)" } else { "否" }
        )));
        lines.push(Line::from(format!(
            "节点: {} · 规则集: {} · DNS: {}",
            p.node_count, p.rule_set_count, p.dns_server_count
        )));
        if let Some(host) = &p.source_host {
            lines.push(Line::from(format!("来源主机: {host}")));
        }
        for w in p.warnings.iter().take(2) {
            lines.push(Line::from(Span::styled(
                format!("! {w}"),
                Style::default().fg(AMBER),
            )));
        }
        for issue in p.blocking_issues.iter().take(2) {
            lines.push(Line::from(Span::styled(
                format!("✗ {}", issue.message),
                Style::default().fg(CRIMSON),
            )));
        }
    }

    frame.render_widget(
        Paragraph::new(lines)
            .style(Style::default().fg(TEXT))
            .block(
                Block::default()
                    .borders(Borders::ALL)
                    .border_style(Style::default().fg(MUTED))
                    .title(" SBM 门户与配置详情 "),
            )
            .wrap(Wrap { trim: false }),
        cols[1],
    );
}
