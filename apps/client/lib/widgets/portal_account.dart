import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../models/portal.dart';
import '../state/portal_controller.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

part 'portal_management.dart';

Future<bool> _confirm(
  BuildContext context,
  String title,
  String body,
  String action,
) async =>
    await showOrbitModal<bool>(
      context: context,
      title: title,
      icon: LucideIcons.shieldAlert,
      body: Text(
        body,
        style: TextStyle(
          color: context.orbit.textSecondary,
          fontSize: 13,
          height: 1.5,
        ),
      ),
      actions: [
        OrbitButton(
          label: '取消',
          onPressed: () => Navigator.pop(context, false),
        ),
        OrbitButton(
          label: action,
          style: OrbitButtonStyle.danger,
          onPressed: () => Navigator.pop(context, true),
        ),
      ],
    ) ??
    false;

class PortalActions extends StatefulWidget {
  const PortalActions({
    super.key,
    required this.controller,
    required this.busy,
    required this.profile,
    required this.announcement,
    required this.display,
  });
  final PortalController controller;
  final bool busy;
  final String profile, announcement, display;
  @override
  State<PortalActions> createState() => _PortalActionsState();
}

class _PortalActionsState extends State<PortalActions> {
  bool expanded = true;
  String get announcement => widget.announcement;
  String get profile => widget.profile;
  bool get busy => widget.busy;
  PortalController get controller => widget.controller;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    void open(String title, IconData icon, Widget body) {
      showOrbitModal<void>(
        context: context,
        title: title,
        icon: icon,
        body: body,
        actions: const [],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: OrbitButton(
            compact: true,
            style: OrbitButtonStyle.link,
            label: expanded ? '收起账号操作' : '展开账号操作与公告',
            icon: expanded ? LucideIcons.chevronUp : LucideIcons.chevronDown,
            onPressed: () => setState(() => expanded = !expanded),
          ),
        ),
        if (expanded && announcement.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: OrbitBox(
              backgroundColor: t.surface2,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              child: Row(
                children: [
                  Icon(LucideIcons.megaphone, size: 15, color: t.accentPrimary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      announcement,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: t.textPrimary),
                    ),
                  ),
                  OrbitButton(
                    label: '查看公告',
                    style: OrbitButtonStyle.link,
                    compact: true,
                    onPressed: () => open(
                      '中心公告',
                      LucideIcons.megaphone,
                      SelectableText(
                        announcement,
                        style: TextStyle(
                          fontSize: 13,
                          height: 1.6,
                          color: t.textPrimary,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        if (expanded)
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              OrbitButton(
                label: '流量历史',
                icon: LucideIcons.chartColumn,
                compact: true,
                onPressed: () => open(
                  '流量历史',
                  LucideIcons.chartColumn,
                  _History(controller: controller),
                ),
              ),
              OrbitButton(
                label: '登录设备',
                icon: LucideIcons.monitor,
                compact: true,
                onPressed: () => open(
                  '登录设备',
                  LucideIcons.monitor,
                  _Devices(controller: controller),
                ),
              ),
              OrbitButton(
                label: '个人统计',
                compact: true,
                onPressed: () =>
                    open('个人统计', LucideIcons.chartColumn, _Stats(controller)),
              ),
              OrbitButton(
                label: '订阅链接',
                compact: true,
                onPressed: busy
                    ? null
                    : () => open(
                        '订阅链接',
                        LucideIcons.link,
                        _Subscription(controller),
                      ),
              ),
              OrbitButton(
                label: '修改昵称',
                compact: true,
                onPressed: busy
                    ? null
                    : () => open(
                        '修改昵称',
                        LucideIcons.userRound,
                        _AccountForm(controller, widget.display, false),
                      ),
              ),
              OrbitButton(
                label: '修改密码',
                compact: true,
                onPressed: busy
                    ? null
                    : () => open(
                        '修改密码',
                        LucideIcons.lock,
                        _AccountForm(controller, '', true),
                      ),
              ),
              OrbitButton(
                label: '退出登录',
                style: OrbitButtonStyle.link,
                compact: true,
                onPressed: busy
                    ? null
                    : () async {
                        final ok = await _confirm(
                          context,
                          '退出 SBM 登录？',
                          '将清除「$profile」的登录令牌并请求中心撤销会话，停止账号同步。已保存的节点配置和当前连接会保留。',
                          '确认退出',
                        );
                        if (ok) await controller.logout();
                      },
              ),
            ],
          ),
      ],
    );
  }
}

String _message(Object? e) => e is ClientError ? e.userMessage : '暂时无法加载，请稍后重试';

class _Devices extends StatefulWidget {
  const _Devices({required this.controller});
  final PortalController controller;
  @override
  State<_Devices> createState() => _DevicesState();
}

class _DevicesState extends State<_Devices> {
  late Future<List<PortalDevice>> _items = widget.controller.devices();
  bool _busy = false;
  String? _error;
  void _reload() => setState(() {
    _items = widget.controller.devices();
    _error = null;
  });
  Future<void> _revoke(PortalDevice device) async {
    final ok = await _confirm(
      context,
      '撤销设备登录？',
      '「${device.name}」的这次登录将失效。设备上已经下载的配置仍然保留。',
      '确认撤销',
    );
    if (!mounted || !ok) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.controller.revoke(device.id);
      if (mounted) _reload();
    } catch (e) {
      if (mounted) setState(() => _error = _message(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '每次登录对应一个会话',
                style: TextStyle(fontSize: 12, color: t.textSecondary),
              ),
            ),
            OrbitButton(
              label: '刷新',
              compact: true,
              onPressed: _busy ? null : _reload,
            ),
          ],
        ),
        if (_error != null)
          OrbitBanner(message: _error!, tone: OrbitBannerTone.error),
        FutureBuilder<List<PortalDevice>>(
          future: _items,
          builder: (ctx, snap) {
            if (snap.connectionState != ConnectionState.done) {
              return const LinearProgressIndicator();
            }
            if (snap.hasError) {
              return OrbitBanner(
                message: _message(snap.error),
                tone: OrbitBannerTone.warning,
              );
            }
            if (snap.data!.isEmpty) {
              return const OrbitBanner(
                message: '暂无登录设备',
                tone: OrbitBannerTone.notice,
              );
            }
            return Column(
              children: [
                for (final d in snap.data!)
                  OrbitRowLine(
                    showTopBorder: true,
                    title: d.name,
                    subtitle:
                        '登录 ${PortalOverview.dateText(d.last)}\n过期 ${PortalOverview.dateText(d.expires)}',
                    trailing: d.current
                        ? const OrbitTag(label: '当前会话')
                        : OrbitButton(
                            label: '撤销',
                            compact: true,
                            onPressed: _busy ? null : () => _revoke(d),
                          ),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }
}

class _History extends StatefulWidget {
  const _History({required this.controller});
  final PortalController controller;
  @override
  State<_History> createState() => _HistoryState();
}

class _HistoryState extends State<_History> {
  int _days = 7;
  late Future<PortalHistory> _history = widget.controller.traffic(_days);
  void _load(int days) => setState(() {
    _days = days;
    _history = widget.controller.traffic(days);
  });
  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final detail = TextStyle(fontSize: 12, color: t.textSecondary);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            for (final days in [7, 30])
              OrbitButton(
                label: '近 $days 天',
                compact: true,
                style: days == _days
                    ? OrbitButtonStyle.primary
                    : OrbitButtonStyle.secondary,
                onPressed: () => _load(days),
              ),
            Text('按北京时间统计，含今天', style: detail),
          ],
        ),
        const SizedBox(height: 16),
        FutureBuilder<PortalHistory>(
          future: _history,
          builder: (ctx, snap) {
            if (snap.connectionState != ConnectionState.done) {
              return const LinearProgressIndicator();
            }
            if (snap.hasError) {
              return OrbitBanner(
                message: _message(snap.error),
                tone: OrbitBannerTone.warning,
                trailing: OrbitButton(
                  label: '重试',
                  compact: true,
                  onPressed: () => _load(_days),
                ),
              );
            }
            final h = snap.data!;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '合计 ${PortalOverview.bytes(h.summary.total)}',
                  style: OrbitFonts.heading(ctx, size: 20),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 16,
                  runSpacing: 6,
                  children: [
                    Text(
                      '↓ 下载 ${PortalOverview.bytes(h.summary.down)}',
                      style: detail.copyWith(color: t.accentPrimary),
                    ),
                    Text(
                      '↑ 上传 ${PortalOverview.bytes(h.summary.up)}',
                      style: detail.copyWith(color: t.accentSecondary),
                    ),
                  ],
                ),
                if (h.partial)
                  Text(
                    '部分日期超出中心保留范围',
                    style: detail.copyWith(color: t.warning),
                  ),
                const SizedBox(height: 14),
                _DayChart(key: ValueKey(h), history: h),
                if (h.servers.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  Text('按服务器统计', style: OrbitFonts.heading(ctx, size: 14)),
                  const SizedBox(height: 8),
                  for (final s in h.servers)
                    OrbitRowLine(
                      showTopBorder: true,
                      title: s.name,
                      subtitle:
                          '↓ ${PortalOverview.bytes(s.usage.down)}    ↑ ${PortalOverview.bytes(s.usage.up)}',
                      trailing: Text(
                        PortalOverview.bytes(s.usage.total),
                        style: detail,
                      ),
                    ),
                ],
              ],
            );
          },
        ),
      ],
    );
  }
}

class _DayChart extends StatefulWidget {
  const _DayChart({super.key, required this.history});
  final PortalHistory history;
  @override
  State<_DayChart> createState() => _DayChartState();
}

class _DayChartState extends State<_DayChart> {
  late int _selected = widget.history.records.length - 1;
  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final records = widget.history.records;
    final peak = records.fold<BigInt>(BigInt.one, (v, r) {
      final total = r.usage?.total ?? BigInt.zero;
      return total > v ? total : v;
    });
    final detail = TextStyle(fontSize: 12, color: t.textSecondary);
    String description(int i) {
      final r = records[i];
      final u = r.usage;
      return u == null
          ? '${r.date}  无记录'
          : '${r.date}  ↓ ${PortalOverview.bytes(u.down)}   ↑ ${PortalOverview.bytes(u.up)}';
    }

    Widget bar(int i) {
      final usage = records[i].usage;
      void choose() {
        if (_selected != i) setState(() => _selected = i);
      }

      return Expanded(
        child: Semantics(
          label: description(i),
          button: true,
          selected: i == _selected,
          child: MouseRegion(
            onEnter: (_) => choose(),
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              onTap: choose,
              behavior: HitTestBehavior.opaque,
              child: Container(
                alignment: Alignment.bottomCenter,
                color: i == _selected ? t.accentPrimarySoft : null,
                padding: EdgeInsets.symmetric(
                  horizontal: records.length > 7 ? 1 : 5,
                  vertical: 4,
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.end,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (usage == null || usage.total == BigInt.zero)
                      Container(
                        height: 2,
                        color: usage == null
                            ? t.borderControl
                            : t.accentSecondary,
                      )
                    else ...[
                      Container(
                        height: 100 * (usage.up / peak),
                        color: t.accentSecondary,
                      ),
                      Container(
                        height: 100 * (usage.down / peak),
                        color: t.accentPrimary,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: 112,
          child: Row(
            children: [for (int i = 0; i < records.length; i++) bar(i)],
          ),
        ),
        const SizedBox(height: 4),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(records.first.date, style: detail),
            Text(records[records.length ~/ 2].date, style: detail),
            Text(records.last.date, style: detail),
          ],
        ),
        const SizedBox(height: 10),
        Text(
          description(_selected),
          style: detail.copyWith(color: t.textPrimary),
        ),
      ],
    );
  }
}
