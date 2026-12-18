import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../desktop/log_export.dart';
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
  bool _diagnosticsOnly = false;
  bool _exporting = false;

  Future<void> _exportLogs() async {
    if (_exporting) return;
    setState(() => _exporting = true);
    final controller = widget.controller;
    try {
      final report = await controller.exportSanitizedLogs();
      if (!mounted) return;
      final save = await showOrbitModal<bool>(
        context: context,
        title: '导出安全日志',
        icon: LucideIcons.fileText,
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '包含最近 500 条运行记录和最近 20 次启动故障记录（已自动隐藏密码、密钥等隐私信息）。软件不会自动上传，你可另存为 TXT 发给管理员排查问题。',
            ),
            const Divider(height: 24),
            SelectableText(
              report,
              style: OrbitFonts.mono(
                context,
                size: 12,
                color: context.orbit.textSecondary,
              ),
            ),
          ],
        ),
        actions: [
          OrbitButton(
            label: '取消',
            onPressed: () => Navigator.of(context).pop(),
          ),
          OrbitButton(
            label: '另存为 TXT',
            icon: LucideIcons.download,
            style: OrbitButtonStyle.primary,
            onPressed: () => Navigator.of(context).pop(true),
          ),
        ],
      );
      if (!mounted || save != true) return;
      if (await saveLogReport(report) && mounted) {
        controller.showToast('已保存日志，可将 TXT 文件发给管理员排查问题');
      }
    } on ClientError {
      if (mounted) controller.showToast('暂时无法生成日志内容，请重试');
    } on FormatException {
      if (mounted) controller.showToast('请使用 .txt 文件扩展名重新导出');
    } catch (_) {
      if (mounted) controller.showToast('日志保存失败，请更换文件名或保存位置后重试');
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  void _selectLevel(LogLevel? level) {
    setState(() => _diagnosticsOnly = false);
    widget.controller.setLogLevelFilter(level);
  }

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
    final filter = _diagnosticsOnly ? null : uiState.logLevelFilter;
    final (live, history) = ref.watch(
      clientControllerProvider.select(
        (s) => (s.snapshot.logs, s.snapshot.startupDiagnostics),
      ),
    );
    final logs = controller.pausedLogs ?? live;
    final diagnostics = controller.pausedStartupDiagnostics ?? history;
    final source = _diagnosticsOnly ? diagnostics : logs;
    final frozen = _diagnosticsOnly
        ? controller.pausedStartupDiagnostics
        : controller.pausedLogs;
    final count = frozen == null
        ? 0
        : (_diagnosticsOnly ? history : live)
              .where((e) => e.seq > (frozen.firstOrNull?.seq ?? 0))
              .length;

    int infoCount = 0;
    int warnCount = 0;
    int errorCount = 0;
    for (final e in logs) {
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
              !'${e.formattedDate} ${e.formattedTime}'.contains(needle)) {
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
                  count: logs.length,
                  selected: !_diagnosticsOnly && filter == null,
                  onTap: () => _selectLevel(null),
                ),
                _LevelFilterChip(
                  label: 'INFO',
                  count: infoCount,
                  dotColor: t.accentSecondary,
                  selected: filter == LogLevel.info,
                  onTap: () => _selectLevel(LogLevel.info),
                ),
                _LevelFilterChip(
                  label: 'WARN',
                  count: warnCount,
                  dotColor: t.warning,
                  selected: filter == LogLevel.warn,
                  onTap: () => _selectLevel(LogLevel.warn),
                ),
                _LevelFilterChip(
                  label: 'ERROR',
                  count: errorCount,
                  dotColor: t.error,
                  selected: filter == LogLevel.error,
                  onTap: () => _selectLevel(LogLevel.error),
                ),
                _LevelFilterChip(
                  label: '故障记录',
                  count: diagnostics.length,
                  selected: _diagnosticsOnly,
                  onTap: () => setState(() => _diagnosticsOnly = true),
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
                      hintText: '关键词、日期或时间',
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
                          : OrbitIconButton(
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
                  label: _diagnosticsOnly ? '复制故障记录' : '复制日志摘要',
                  icon: LucideIcons.copy,
                  compact: true,
                  onPressed: _diagnosticsOnly && filtered.isEmpty
                      ? null
                      : () async {
                          final copyDiagnostics = _diagnosticsOnly;
                          try {
                            final summary = copyDiagnostics
                                ? filtered.map((e) => e.details).join('\n\n')
                                : await controller.exportSanitizedLogs();
                            await Clipboard.setData(
                              ClipboardData(text: summary),
                            );
                            if (context.mounted) {
                              controller.showToast(
                                copyDiagnostics
                                    ? '已复制 ${filtered.length} 条故障记录'
                                    : '已复制安全日志摘要到剪贴板',
                              );
                            }
                          } catch (_) {
                            if (context.mounted) {
                              controller.showToast('复制失败，请检查剪贴板后重试');
                            }
                          }
                        },
                ),
                OrbitButton(
                  label: '导出日志',
                  icon: LucideIcons.download,
                  compact: true,
                  onPressed: _exporting || (live.isEmpty && history.isEmpty)
                      ? null
                      : _exportLogs,
                ),
                OrbitButton(
                  label: _diagnosticsOnly ? '清空全部日志' : '清空',
                  icon: LucideIcons.trash2,
                  style: OrbitButtonStyle.link,
                  compact: true,
                  onPressed: live.isEmpty && history.isEmpty
                      ? null
                      : controller.clearLogs,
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
                    // Log columns and local history policy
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
                                message: '仅在本机保存最近 20 次连接失败记录（已隐藏隐私信息），清空日志时会一并删除。',
                                child: const OrbitTag(
                                  icon: LucideIcons.hardDrive,
                                  label: '故障记录 · 仅存本机',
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
                                    ? '已暂停自动刷新，新日志会在后台继续记录'
                                    : '已暂停自动刷新 · 后台新增 $count 条日志',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: t.accentPrimaryHover,
                                ),
                              ),
                            ),
                            OrbitInkWell(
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
                                      _diagnosticsOnly && needle.isEmpty
                                          ? '暂无启动故障记录'
                                          : '没有匹配的日志记录',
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
                                          if (!_diagnosticsOnly) {
                                            controller.setLogLevelFilter(null);
                                          }
                                        },
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            )
                          : SelectionArea(
                              child: ListView.separated(
                                key: PageStorageKey(
                                  'logs-$_diagnosticsOnly-$filter-$needle',
                                ),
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
          '最多保留最近 500 条运行记录与最近 20 次启动故障记录（已自动隐藏隐私信息），点击「清空」可全部删除。',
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
  Widget build(BuildContext context) =>
      OrbitAction(builder: (run, busy) => _content(context, run, busy));

  Widget _content(BuildContext context, OrbitRun run, bool busy) {
    final t = context.orbit;
    final selected = widget.selected;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => run(widget.onTap),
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
