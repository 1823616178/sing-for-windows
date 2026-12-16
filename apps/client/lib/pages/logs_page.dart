import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../theme/orbit_theme.dart';
import '../widgets/orbit_ui.dart';
import 'overview_page.dart';

class LogsPage extends ConsumerStatefulWidget {
  const LogsPage({
    super.key,
    required this.uiState,
    required this.controller,
    required this.narrow,
  });

  final ClientUiState uiState;
  final ClientController controller;
  final bool narrow;

  @override
  ConsumerState<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends ConsumerState<LogsPage> {
  final _scroll = ScrollController();
  final _searchCtrl = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _scroll.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _resumeAndJump() {
    if (_scroll.hasClients) {
      _scroll.jumpTo(0);
    }
    widget.controller.togglePauseLogScroll();
  }

  @override
  Widget build(BuildContext context) {
    final uiState = widget.uiState;
    final controller = widget.controller;
    final narrow = widget.narrow;
    final t = context.orbit;
    final filter = uiState.logLevelFilter;
    final live = ref.watch(
      clientControllerProvider.select((s) => s.snapshot.logs),
    );
    final frozen = controller.pausedLogs;
    final source = frozen ?? live;
    final count = frozen == null
        ? 0
        : live.where((e) => e.seq > (frozen.firstOrNull?.seq ?? 0)).length;

    int infoCount = 0;
    int warnCount = 0;
    int errorCount = 0;
    for (final e in source) {
      switch (e.level) {
        case LogLevel.info:
          infoCount++;
        case LogLevel.warn:
          warnCount++;
        case LogLevel.error:
          errorCount++;
      }
    }

    final needle = _query.trim().toLowerCase();
    final filtered = source
        .where((e) {
          if (filter != null && e.level != filter) return false;
          if (needle.isNotEmpty &&
              !e.message.toLowerCase().contains(needle) &&
              !e.formattedTime.contains(needle)) {
            return false;
          }
          return true;
        })
        .toList(growable: false);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                _LevelFilterChip(
                  label: '全部',
                  count: source.length,
                  selected: filter == null,
                  onTap: () => controller.setLogLevelFilter(null),
                ),
                _LevelFilterChip(
                  label: 'INFO',
                  count: infoCount,
                  dotColor: t.accentSecondary,
                  selected: filter == LogLevel.info,
                  onTap: () => controller.setLogLevelFilter(LogLevel.info),
                ),
                _LevelFilterChip(
                  label: 'WARN',
                  count: warnCount,
                  dotColor: t.warning,
                  selected: filter == LogLevel.warn,
                  onTap: () => controller.setLogLevelFilter(LogLevel.warn),
                ),
                _LevelFilterChip(
                  label: 'ERROR',
                  count: errorCount,
                  dotColor: t.error,
                  selected: filter == LogLevel.error,
                  onTap: () => controller.setLogLevelFilter(LogLevel.error),
                ),
                SizedBox(
                  width: narrow ? 156 : 196,
                  height: 30,
                  child: TextField(
                    controller: _searchCtrl,
                    onChanged: (v) => setState(() => _query = v),
                    style: TextStyle(fontSize: 12, color: t.textPrimary),
                    cursorColor: t.accentPrimary,
                    decoration: InputDecoration(
                      hintText: '筛选日志关键字',
                      hintStyle: TextStyle(fontSize: 12, color: t.textMuted),
                      prefixIcon: Icon(
                        LucideIcons.search,
                        size: 13.5,
                        color: t.textMuted,
                      ),
                      prefixIconConstraints: const BoxConstraints(
                        minWidth: 30,
                        minHeight: 30,
                      ),
                      suffixIcon: _query.isEmpty
                          ? null
                          : IconButton(
                              tooltip: '清除日志筛选',
                              padding: EdgeInsets.zero,
                              icon: Icon(
                                LucideIcons.x,
                                size: 13,
                                color: t.textMuted,
                              ),
                              onPressed: () {
                                _searchCtrl.clear();
                                setState(() => _query = '');
                              },
                            ),
                      suffixIconConstraints: const BoxConstraints(
                        maxHeight: 28,
                        maxWidth: 28,
                      ),
                      isDense: true,
                      filled: true,
                      fillColor: t.appBg,
                      contentPadding: const EdgeInsets.symmetric(vertical: 6),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(5),
                        borderSide: BorderSide(color: t.borderControl),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(5),
                        borderSide: BorderSide(
                          color: t.accentPrimary,
                          width: 1.4,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                OrbitButton(
                  label: uiState.pauseLogScroll
                      ? (count == 0 ? '继续滚动' : '继续滚动 · $count 条新日志')
                      : '暂停滚动',
                  icon: uiState.pauseLogScroll
                      ? LucideIcons.play
                      : LucideIcons.pause,
                  style: uiState.pauseLogScroll
                      ? OrbitButtonStyle.tinted
                      : OrbitButtonStyle.secondary,
                  compact: true,
                  onPressed: () {
                    if (uiState.pauseLogScroll && _scroll.hasClients) {
                      _scroll.jumpTo(0);
                    }
                    controller.togglePauseLogScroll();
                  },
                ),
                OrbitButton(
                  label: '复制脱敏摘要',
                  icon: LucideIcons.copy,
                  compact: true,
                  onPressed: () async {
                    try {
                      final summary = await controller.exportSanitizedLogs();
                      await Clipboard.setData(ClipboardData(text: summary));
                      if (context.mounted) {
                        controller.showToast('已复制脱敏运行摘要到剪贴板');
                      }
                    } catch (_) {
                      if (context.mounted) {
                        controller.showToast('复制失败，请检查剪贴板后重试');
                      }
                    }
                  },
                ),
                OrbitButton(
                  label: '清空',
                  icon: LucideIcons.trash2,
                  style: OrbitButtonStyle.link,
                  compact: true,
                  onPressed: live.isEmpty ? null : controller.clearLogs,
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 12),
        Expanded(
          child: OrbitBox(
            backgroundColor: t.appBg,
            child: LayoutBuilder(
              builder: (context, logBox) {
                final showTableHeader = logBox.maxHeight >= 110;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Terminal column header strip + zero-SSD badge
                    if (showTableHeader)
                      Container(
                        padding: EdgeInsets.fromLTRB(
                          (narrow ? 12 : 16) + 10,
                          7,
                          narrow ? 12 : 16,
                          7,
                        ),
                        decoration: BoxDecoration(
                          color: t.surfaceChrome,
                          border: Border(
                            bottom: BorderSide(color: t.borderSubtle),
                          ),
                        ),
                        child: Row(
                          children: [
                            SizedBox(
                              width: narrow ? 58 : 70,
                              child: Text(
                                '时间',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: t.textMuted,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            SizedBox(
                              width: narrow ? 44 : 50,
                              child: Text(
                                '等级',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: t.textMuted,
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                '事件内容',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: t.textMuted,
                                ),
                              ),
                            ),
                            Text(
                              '${filtered.length} / ${source.length} 条',
                              style: OrbitFonts.mono(
                                context,
                                size: 11,
                                color: t.textMuted,
                              ),
                            ),
                            if (!narrow && logBox.maxWidth >= 520) ...[
                              const SizedBox(width: 10),
                              Tooltip(
                                message:
                                    '日志仅驻留内存环形队列（上限 500 条），已禁止内核落盘并合并高频内核事件，不刷写 SSD',
                                child: const OrbitTag(
                                  icon: LucideIcons.hardDrive,
                                  label: '纯内存 · 零盘写入',
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    // Sticky amber indicator while paused
                    if (uiState.pauseLogScroll && showTableHeader)
                      Container(
                        padding: EdgeInsets.symmetric(
                          horizontal: narrow ? 12 : 16,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: t.accentPrimarySoft,
                          border: Border(
                            bottom: BorderSide(color: t.accentPrimaryRing),
                          ),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              LucideIcons.pause,
                              size: 13,
                              color: t.accentPrimary,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                count == 0
                                    ? '已冻结当前视图，新事件将在后台继续缓冲'
                                    : '已冻结当前视图 · 后台新增 $count 条事件',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: t.accentPrimaryHover,
                                ),
                              ),
                            ),
                            InkWell(
                              onTap: _resumeAndJump,
                              mouseCursor: SystemMouseCursors.click,
                              borderRadius: BorderRadius.circular(4),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                child: Text(
                                  '查看最新',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    color: t.accentPrimary,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    Expanded(
                      child: filtered.isEmpty
                          ? Center(
                              child: SingleChildScrollView(
                                padding: const EdgeInsets.all(16),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Container(
                                      width: 40,
                                      height: 40,
                                      decoration: BoxDecoration(
                                        color: t.surface1,
                                        borderRadius: BorderRadius.circular(8),
                                        border: Border.all(color: t.border),
                                      ),
                                      alignment: Alignment.center,
                                      child: Icon(
                                        LucideIcons.terminal,
                                        size: 18,
                                        color: t.textMuted,
                                      ),
                                    ),
                                    const SizedBox(height: 10),
                                    Text(
                                      '暂无匹配的运行事件',
                                      style: TextStyle(
                                        fontSize: 13,
                                        color: t.textSecondary,
                                      ),
                                    ),
                                    if (filter != null ||
                                        needle.isNotEmpty) ...[
                                      const SizedBox(height: 10),
                                      OrbitButton(
                                        label: '重置筛选',
                                        compact: true,
                                        style: OrbitButtonStyle.link,
                                        onPressed: () {
                                          _searchCtrl.clear();
                                          setState(() => _query = '');
                                          controller.setLogLevelFilter(null);
                                        },
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            )
                          : SelectionArea(
                              child: ListView.separated(
                                key: PageStorageKey('logs-$filter-$needle'),
                                controller: _scroll,
                                primary: false,
                                padding: EdgeInsets.symmetric(
                                  horizontal: narrow ? 12 : 16,
                                  vertical: 6,
                                ),
                                itemCount: filtered.length,
                                separatorBuilder: (_, _) => Divider(
                                  height: 1,
                                  thickness: 1,
                                  color: t.borderSubtle,
                                ),
                                itemBuilder: (_, i) => LogRowWidget(
                                  entry: filtered[i],
                                  narrow: narrow,
                                  onCopied: () =>
                                      controller.showToast('已复制单条日志'),
                                ),
                              ),
                            ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
        const SizedBox(height: 10),
        Text(
          '日志仅保留在内存环形队列（最近 500 条），内核强制不写盘且自动聚合高频事件，不记录订阅地址、节点凭据或配置原文。',
          style: TextStyle(fontSize: 12, color: t.textMuted),
        ),
      ],
    );
  }
}

class _LevelFilterChip extends StatefulWidget {
  const _LevelFilterChip({
    required this.label,
    required this.count,
    required this.selected,
    required this.onTap,
    this.dotColor,
  });

  final String label;
  final int count;
  final bool selected;
  final VoidCallback onTap;
  final Color? dotColor;

  @override
  State<_LevelFilterChip> createState() => _LevelFilterChipState();
}

class _LevelFilterChipState extends State<_LevelFilterChip> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final selected = widget.selected;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
          height: 30,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: selected
                ? t.accentPrimary
                : (_hovered ? t.surface2 : Colors.transparent),
            borderRadius: BorderRadius.circular(5),
            border: Border.all(
              color: selected
                  ? Colors.transparent
                  : (_hovered ? t.accentPrimaryRing : t.borderControl),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.dotColor != null) ...[
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: selected ? t.textOnAccent : widget.dotColor,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 6),
              ],
              Text(
                widget.label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: selected
                      ? t.textOnAccent
                      : (_hovered ? t.textPrimary : t.textSecondary),
                ),
              ),
              const SizedBox(width: 5),
              Text(
                '${widget.count}',
                style: OrbitFonts.mono(
                  context,
                  size: 11,
                  weight: FontWeight.w500,
                  color: selected
                      ? t.textOnAccent.withValues(alpha: 0.8)
                      : t.textMuted,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
