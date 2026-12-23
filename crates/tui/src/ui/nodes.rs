use crate::app::TuiApp;
use crate::ui::{AMBER, CRIMSON, EMERALD, GOLD, MUTED, TEXT};
use ratatui::{
    layout::{Constraint, Direction, Layout, Rect},
    style::{Modifier, Style},
    text::{Line, Span},
    widgets::{Block, Borders, Cell, Paragraph, Row, Table, TableState},
    Frame,
};

pub fn render(frame: &mut Frame, app: &TuiApp, area: Rect) {
    let rows = Layout::default()
        .direction(Direction::Vertical)
        .constraints([Constraint::Length(3), Constraint::Min(6)])
        .split(area);

    let search_style = if app.node_searching { GOLD } else { MUTED };
    let search_line = Line::from(vec![
        Span::styled(
            if app.node_searching {
                " 搜索(输入中): "
            } else {
                " [/]搜索: "
            },
            Style::default().fg(search_style),
        ),
        Span::styled(
            if app.node_search.is_empty() {
                "（全部）"
            } else {
                app.node_search.as_str()
            },
            Style::default().fg(TEXT),
        ),
        Span::styled(
            if app.sort_delay {
                " │ [t]延迟优先 [f]"
            } else {
                " │ [f]协议 "
            },
            Style::default().fg(MUTED),
        ),
        Span::styled(app.protocol_filter.label(), Style::default().fg(GOLD)),
        Span::styled("   │  ", Style::default().fg(MUTED)),
        Span::styled(
            app.probe_summary
                .as_deref()
                .unwrap_or("按 p 单测 / P 全测 / b 测速优选"),
            Style::default().fg(if app.probing { AMBER } else { MUTED }),
        ),
    ]);
    frame.render_widget(
        Paragraph::new(search_line).block(
            Block::default()
                .borders(Borders::ALL)
                .border_style(Style::default().fg(search_style))
                .title(" 节点筛选与测速 "),
        ),
        rows[0],
    );

    let nodes = app.filtered_nodes();
    if nodes.is_empty() {
        let empty = Paragraph::new("暂无匹配节点。请先在「3 配置/账号」导入并启用配置。")
            .style(Style::default().fg(MUTED))
            .block(
                Block::default()
                    .borders(Borders::ALL)
                    .border_style(Style::default().fg(MUTED))
                    .title(" 节点列表 "),
            );
        frame.render_widget(empty, rows[1]);
        return;
    }

    let visible = (rows[1].height as usize).saturating_sub(3).max(1);
    let first = (app.node_selected + 1).saturating_sub(visible);
    let table_rows: Vec<Row> = nodes
        .iter()
        .skip(first)
        .take(visible)
        .map(|node| {
            let status_mark = if node.is_active {
                Span::styled("●", Style::default().fg(EMERALD))
            } else if node.is_selected {
                Span::styled("◎", Style::default().fg(GOLD))
            } else {
                Span::styled(" ", Style::default().fg(MUTED))
            };
            let display = node
                .portal
                .as_ref()
                .map(|p| p.display_name.as_str())
                .unwrap_or(&node.tag);
            let country = app
                .probe_countries
                .get(&node.tag)
                .map(String::as_str)
                .unwrap_or("—");
            let delay_cell = match app.probe_delays.get(&node.tag) {
                Some(Some(ms)) => {
                    let c = if *ms < 150 {
                        EMERALD
                    } else if *ms < 350 {
                        AMBER
                    } else {
                        CRIMSON
                    };
                    Cell::from(Span::styled(format!("{ms} ms"), Style::default().fg(c)))
                }
                Some(None) => Cell::from(Span::styled("不可达", Style::default().fg(CRIMSON))),
                None => Cell::from(Span::styled("—", Style::default().fg(MUTED))),
            };

            Row::new(vec![
                Cell::from(Line::from(status_mark)),
                Cell::from(display.to_string()),
                Cell::from(node.protocol.clone()),
                Cell::from(country.to_string()),
                delay_cell,
            ])
        })
        .collect();

    let header = Row::new(["状态", "节点名称", "协议", "地区", "延迟"])
        .style(Style::default().fg(GOLD).add_modifier(Modifier::BOLD))
        .bottom_margin(0);

    let table = Table::new(
        table_rows,
        [
            Constraint::Length(4),
            Constraint::Min(24),
            Constraint::Length(11),
            Constraint::Length(6),
            Constraint::Length(10),
        ],
    )
    .header(header)
    .block(
        Block::default()
            .borders(Borders::ALL)
            .border_style(Style::default().fg(MUTED))
            .title(format!(" 节点列表 ({}) ", nodes.len())),
    )
    .row_highlight_style(
        Style::default()
            .bg(ratatui::style::Color::Rgb(36, 42, 40))
            .fg(GOLD)
            .add_modifier(Modifier::BOLD),
    )
    .highlight_symbol("▶ ");

    let mut state =
        TableState::default().with_selected(Some(app.node_selected.saturating_sub(first)));
    frame.render_stateful_widget(table, rows[1], &mut state);
}
