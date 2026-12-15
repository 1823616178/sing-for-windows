import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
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
  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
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
    final count = frozen == null
        ? 0
        : live.where((e) => e.seq > (frozen.firstOrNull?.seq ?? 0)).length;
    final filtered = (frozen ?? live)
        .where((e) => filter == null || e.level == filter)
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
              children: [
                _FilterBtn(
                  label: '全部',
                  selected: filter == null,
                  onTap: () => controller.setLogLevelFilter(null),
                ),
                _FilterBtn(
                  label: 'INFO',
                  selected: filter == LogLevel.info,
                  onTap: () => controller.setLogLevelFilter(LogLevel.info),
                ),
                _FilterBtn(
                  label: 'WARN',
                  selected: filter == LogLevel.warn,
                  onTap: () => controller.setLogLevelFilter(LogLevel.warn),
                ),
                _FilterBtn(
                  label: 'ERROR',
                  selected: filter == LogLevel.error,
                  onTap: () => controller.setLogLevelFilter(LogLevel.error),
                ),
              ],
            ),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                OrbitButton(
                  label: uiState.pauseLogScroll
                      ? (count == 0 ? '继续滚动' : '继续滚动 · $count 条新日志')
                      : '暂停滚动',
                  icon: uiState.pauseLogScroll
                      ? LucideIcons.play
                      : LucideIcons.pause,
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
                  style: OrbitButtonStyle.link,
                  compact: true,
                  onPressed: controller.clearLogs,
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 14),
        Expanded(
          child: OrbitBox(
            backgroundColor: t.appBg,
            padding: EdgeInsets.symmetric(
              horizontal: narrow ? 12 : 16,
              vertical: 8,
            ),
            child: filtered.isEmpty
                ? Padding(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    child: Text(
                      '暂无匹配的运行事件',
                      style: TextStyle(fontSize: 12.5, color: t.textMuted),
                    ),
                  )
                : ListView.separated(
                    key: PageStorageKey('logs-$filter'),
                    controller: _scroll,
                    primary: false,
                    itemCount: filtered.length,
                    separatorBuilder: (_, _) =>
                        Divider(height: 1, thickness: 1, color: t.borderSubtle),
                    itemBuilder: (_, i) =>
                        LogRowWidget(entry: filtered[i], narrow: narrow),
                  ),
          ),
        ),
        const SizedBox(height: 10),
        Text(
          '日志仅保留在内存环形队列（最近 500 条），不记录订阅地址、节点凭据或配置原文。',
          style: TextStyle(fontSize: 12, color: t.textSecondary),
        ),
      ],
    );
  }
}

class _FilterBtn extends StatelessWidget {
  const _FilterBtn({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return OrbitButton(
      label: label,
      compact: true,
      style: selected ? OrbitButtonStyle.primary : OrbitButtonStyle.secondary,
      onPressed: onTap,
    );
  }
}
