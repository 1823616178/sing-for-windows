use crate::app::TuiApp;
use crate::ui::{AMBER, CRIMSON, GOLD, MUTED, TEXT};
use chengliu_contract::LogLevel;
use chrono::{Local, TimeZone};
use ratatui::{
    layout::{Constraint, Direction, Layout, Rect},
    style::{Modifier, Style},
    text::{Line, Span},
    widgets::{Block, Borders, Paragraph, Wrap},
    Frame,
};

pub fn render(frame: &mut Frame, app: &TuiApp, area: Rect) {
    let rows = Layout::default()
        .direction(Direction::Vertical)
        .constraints([Constraint::Length(3), Constraint::Min(6)])
        .split(area);

    let level_label = match app.log_level_filter {
        None => "全部",
        Some(LogLevel::Info) => "INFO",
        Some(LogLevel::Warn) => "WARN",
        Some(LogLevel::Error) => "ERROR",
    };
    let paused = app.frozen_logs.is_some();
    let source_snapshot = app.frozen_logs.as_deref().unwrap_or(&app.snapshot);
    let bar = Line::from(vec![
        Span::styled(" 视图: ", Style::default().fg(MUTED)),
        Span::styled(
            if app.show_startup_diag {
                "启动诊断"
            } else {
                "运行日志"
            },
            Style::default().fg(GOLD).add_modifier(Modifier::BOLD),
        ),
        Span::styled("  │  [f]级别: ", Style::default().fg(MUTED)),
        Span::styled(level_label, Style::default().fg(TEXT)),
        Span::styled("  │  ", Style::default().fg(MUTED)),
        Span::styled(
            if paused { "已暂停" } else { "实时" },
            Style::default().fg(if paused { AMBER } else { MUTED }),
        ),
        Span::styled(
            format!(
                "  /{}{}",
                app.log_query,
                if app.log_searching { "▏" } else { "" }
            ),
            Style::default().fg(GOLD),
        ),
    ]);
    frame.render_widget(
        Paragraph::new(bar).block(
            Block::default()
                .borders(Borders::ALL)
                .border_style(Style::default().fg(MUTED))
                .title(" 日志控制 "),
        ),
        rows[0],
    );

    let source = if app.show_startup_diag {
        &source_snapshot.startup_diagnostics
    } else {
        &source_snapshot.logs
    };

    let query = app.log_query.to_lowercase();
    let filtered: Vec<_> = source
        .iter()
        .filter(|e| app.log_level_filter.is_none_or(|lvl| e.level == lvl))
        .filter(|e| query.is_empty() || e.message.to_lowercase().contains(&query))
        .collect();

    let mut lines: Vec<Line> = Vec::new();
    if app.show_startup_diag && !source_snapshot.recovery_items.is_empty() {
        lines.push(Line::from(Span::styled(
            "--- 当前未恢复残留项 ---",
            Style::default().fg(CRIMSON).add_modifier(Modifier::BOLD),
        )));
        for item in &source_snapshot.recovery_items {
            lines.push(Line::from(Span::styled(
                format!(
                    "[{}] {} : {}",
                    item.category, item.identifier, item.description
                ),
                Style::default().fg(CRIMSON),
            )));
        }
        lines.push(Line::from(""));
    }

    let skip = app.log_scroll.min(filtered.len().saturating_sub(1));
    for entry in filtered.iter().skip(skip).take(rows[1].height as usize) {
        let ts = Local
            .timestamp_millis_opt(entry.timestamp_ms)
            .single()
            .map(|dt| dt.format("%H:%M:%S").to_string())
            .unwrap_or_else(|| "--:--:--".to_string());
        let (tag, color) = match entry.level {
            LogLevel::Info => ("INFO ", MUTED),
            LogLevel::Warn => ("WARN ", AMBER),
            LogLevel::Error => ("ERROR", CRIMSON),
        };
        lines.push(Line::from(vec![
            Span::styled(format!("{ts} "), Style::default().fg(MUTED)),
            Span::styled(format!("[{tag}] "), Style::default().fg(color)),
            Span::styled(entry.message.clone(), Style::default().fg(TEXT)),
        ]));
    }

    if lines.is_empty() {
        lines.push(Line::from(Span::styled(
            "暂无匹配日志记录。",
            Style::default().fg(MUTED),
        )));
    }

    frame.render_widget(
        Paragraph::new(lines)
            .block(
                Block::default()
                    .borders(Borders::ALL)
                    .border_style(Style::default().fg(MUTED))
                    .title(format!(" 记录数: {} (偏移 {}) ", filtered.len(), skip)),
            )
            .wrap(Wrap { trim: false }),
        rows[1],
    );
}
