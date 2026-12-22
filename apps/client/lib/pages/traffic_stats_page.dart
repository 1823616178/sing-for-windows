import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../theme/orbit_theme.dart';
import '../widgets/orbit_ui.dart';

enum _StatsTab { app, rule, domain }

/// Local mobile traffic statistics dashboard: proxy vs direct split,
/// hourly bar chart, and per-App / per-Rule / per-Domain top rankings.
class TrafficStatsPage extends ConsumerStatefulWidget {
  const TrafficStatsPage({super.key, required this.controller});

  final ClientController controller;

  @override
  ConsumerState<TrafficStatsPage> createState() => _TrafficStatsPageState();
}

class _TrafficStatsPageState extends ConsumerState<TrafficStatsPage> {
  TrafficStatsSnapshot _stats = const TrafficStatsSnapshot();
  bool _loading = true;
  _StatsTab _tab = _StatsTab.app;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final snap = await widget.controller.getTrafficStats();
      if (mounted) {
        setState(() {
          _stats = snap;
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final mobile = ref.watch(
      clientControllerProvider.select((s) => s.snapshot.preferences.mobile),
    );
    final sys = mobile.system;

    final entries = switch (_tab) {
      _StatsTab.app => _stats.byApp,
      _StatsTab.rule => _stats.byRule,
      _StatsTab.domain => _stats.byDomain,
    };
    final proxyRatio = _stats.totalBytes > 0
        ? (_stats.proxyTotalBytes / _stats.totalBytes).clamp(0.0, 1.0)
        : 0.0;

    return Scaffold(
      backgroundColor: t.appBg,
      appBar: AppBar(
        backgroundColor: t.surfaceChrome,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        leading: OrbitIconButton(
          tooltip: '返回',
          icon: Icon(LucideIcons.arrowLeft, size: 18, color: t.textPrimary),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: Text('本地流量统计', style: OrbitFonts.heading(context, size: 16)),
        actions: [
          OrbitIconButton(
            tooltip: '刷新统计',
            icon: Icon(LucideIcons.refreshCw, size: 16, color: t.textSecondary),
            onPressed: _load,
          ),
          OrbitIconButton(
            tooltip: '清空统计',
            icon: Icon(LucideIcons.trash2, size: 16, color: t.error),
            onPressed: () async {
              await widget.controller.clearTrafficStats();
              await _load();
            },
          ),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Divider(height: 1, thickness: 1, color: t.borderSubtle),
        ),
      ),
      body: SafeArea(
        child: _loading
            ? Center(
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: t.accentPrimary,
                ),
              )
            : SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    OrbitBox(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: _StatMetricCell(
                                  label: '总计流量',
                                  value: formatByteSize(_stats.totalBytes),
                                  sub:
                                      '↓ ${formatByteSize(_stats.totalDownloadBytes)}  ↑ ${formatByteSize(_stats.totalUploadBytes)}',
                                  color: t.textPrimary,
                                ),
                              ),
                              Expanded(
                                child: _StatMetricCell(
                                  label: '代理流量',
                                  value: formatByteSize(_stats.proxyTotalBytes),
                                  sub: '${(proxyRatio * 100).toStringAsFixed(0)}%',
                                  color: t.accentPrimary,
                                ),
                              ),
                              Expanded(
                                child: _StatMetricCell(
                                  label: '直连流量',
                                  value: formatByteSize(_stats.directTotalBytes),
                                  sub:
                                      '${((1 - proxyRatio) * 100).toStringAsFixed(0)}%',
                                  color: t.accentSecondary,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(4),
                            child: SizedBox(
                              height: 7,
                              child: Row(
                                children: [
                                  if (_stats.totalBytes == 0)
                                    Expanded(
                                      child: ColoredBox(color: t.surface2),
                                    )
                                  else ...[
                                    if (proxyRatio > 0)
                                      Expanded(
                                        flex: math.max(
                                          1,
                                          (proxyRatio * 1000).round(),
                                        ),
                                        child: ColoredBox(
                                          color: t.accentPrimary,
                                        ),
                                      ),
                                    if (proxyRatio < 1)
                                      Expanded(
                                        flex: math.max(
                                          1,
                                          ((1 - proxyRatio) * 1000).round(),
                                        ),
                                        child: ColoredBox(
                                          color: t.accentSecondary,
                                        ),
                                      ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                    OrbitBox(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Icon(
                                LucideIcons.activity,
                                size: 15,
                                color: t.accentPrimary,
                              ),
                              const SizedBox(width: 8),
                              Text(
                                '分时段流量分布（最近 ${_stats.hourlyBuckets.length} 小时）',
                                style: OrbitFonts.heading(context, size: 13.5),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          SizedBox(
                            height: 112,
                            child: _stats.hourlyBuckets.isEmpty
                                ? Center(
                                    child: Text(
                                      '暂无历史采样数据',
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: t.textMuted,
                                      ),
                                    ),
                                  )
                                : CustomPaint(
                                    painter: _HourlyBarPainter(
                                      buckets: _stats.hourlyBuckets.length > 24
                                          ? _stats.hourlyBuckets.sublist(
                                              _stats.hourlyBuckets.length - 24,
                                            )
                                          : _stats.hourlyBuckets,
                                      proxyColor: t.accentPrimary,
                                      directColor: t.accentSecondary,
                                      gridColor: t.borderSubtle,
                                    ),
                                    size: Size.infinite,
                                  ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                    OrbitBox(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          OrbitSegmentedControl<_StatsTab>(
                            value: _tab,
                            expand: true,
                            onChanged: (next) => setState(() => _tab = next),
                            options: const [
                              OrbitSegmentOption(
                                value: _StatsTab.app,
                                label: '按应用',
                                icon: LucideIcons.smartphone,
                              ),
                              OrbitSegmentOption(
                                value: _StatsTab.rule,
                                label: '按规则',
                                icon: LucideIcons.gitFork,
                              ),
                              OrbitSegmentOption(
                                value: _StatsTab.domain,
                                label: '按域名',
                                icon: LucideIcons.globe,
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          if (entries.isEmpty)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 18),
                              child: Center(
                                child: Text(
                                  '暂无明细记录（查看实时连接或保持统计开启后将自动汇总）',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: t.textMuted,
                                  ),
                                ),
                              ),
                            )
                          else ...[
                            for (int i = 0; i < entries.take(30).length; i++) ...[
                              if (i > 0)
                                Divider(height: 14, color: t.borderSubtle),
                              _EntityStatRow(
                                entry: entries[i],
                                maxBytes: math.max(1, entries.first.totalBytes),
                              ),
                            ],
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                    OrbitBox(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 4,
                      ),
                      child: Column(
                        children: [
                          OrbitRowLine(
                            title: '启用本地流量统计',
                            subtitle: '全部数据仅保存在本机，用于分析应用、规则和域名的流量消耗',
                            trailing: OrbitSwitch(
                              value: sys.enableTrafficStats,
                              semanticLabel: '启用本地流量统计',
                              onChanged: (v) async {
                                await widget.controller.updateMobileSettings(
                                  mobile.copyWith(
                                    system: sys.copyWith(enableTrafficStats: v),
                                  ),
                                  toastLabel: '流量统计开关',
                                );
                                await _load();
                              },
                            ),
                          ),
                          OrbitRowLine(
                            title: '域名隐私脱敏',
                            subtitle: '统计域名时仅保留二级主域名（例如 sub.example.com → example.com）',
                            showTopBorder: true,
                            trailing: OrbitSwitch(
                              value: sys.desensitizeStats,
                              semanticLabel: '域名隐私脱敏',
                              onChanged: (v) =>
                                  widget.controller.updateMobileSettings(
                                    mobile.copyWith(
                                      system: sys.copyWith(desensitizeStats: v),
                                    ),
                                    toastLabel: '隐私脱敏设置',
                                  ),
                            ),
                          ),
                          OrbitRowLine(
                            title: '统计保留天数',
                            subtitle: '超出保留期的历史数据会自动清理',
                            showTopBorder: true,
                            trailing: OrbitSegmentedControl<int>(
                              value: sys.statsRetentionDays,
                              onChanged: (days) async {
                                await widget.controller.updateMobileSettings(
                                  mobile.copyWith(
                                    system: sys.copyWith(
                                      statsRetentionDays: days,
                                    ),
                                  ),
                                  toastLabel: '统计保留期',
                                );
                                await _load();
                              },
                              options: const [
                                OrbitSegmentOption(value: 1, label: '1天'),
                                OrbitSegmentOption(value: 3, label: '3天'),
                                OrbitSegmentOption(value: 7, label: '7天'),
                                OrbitSegmentOption(value: 14, label: '14天'),
                                OrbitSegmentOption(value: 30, label: '30天'),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
      ),
    );
  }
}

class _StatMetricCell extends StatelessWidget {
  const _StatMetricCell({
    required this.label,
    required this.value,
    required this.sub,
    required this.color,
  });

  final String label;
  final String value;
  final String sub;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: TextStyle(fontSize: 11.5, color: t.textMuted)),
        const SizedBox(height: 4),
        Text(
          value,
          style: OrbitFonts.mono(
            context,
            size: 14.5,
            weight: FontWeight.w600,
            color: color,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          sub,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: OrbitFonts.mono(context, size: 10.5, color: t.textSecondary),
        ),
      ],
    );
  }
}

class _EntityStatRow extends StatelessWidget {
  const _EntityStatRow({required this.entry, required this.maxBytes});

  final TrafficEntityStat entry;
  final int maxBytes;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final ratio = (entry.totalBytes / maxBytes).clamp(0.0, 1.0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                entry.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: t.textPrimary,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${entry.hits} 次 · ${formatByteSize(entry.totalBytes)}',
              style: OrbitFonts.mono(
                context,
                size: 11,
                color: t.textSecondary,
              ),
            ),
          ],
        ),
        const SizedBox(height: 5),
        ClipRRect(
          borderRadius: BorderRadius.circular(3),
          child: LinearProgressIndicator(
            value: ratio,
            minHeight: 4,
            backgroundColor: t.surface2,
            valueColor: AlwaysStoppedAnimation(
              entry.proxyBytes >= entry.directBytes
                  ? t.accentPrimary
                  : t.accentSecondary,
            ),
          ),
        ),
      ],
    );
  }
}

class _HourlyBarPainter extends CustomPainter {
  const _HourlyBarPainter({
    required this.buckets,
    required this.proxyColor,
    required this.directColor,
    required this.gridColor,
  });

  final List<TrafficBucket> buckets;
  final Color proxyColor;
  final Color directColor;
  final Color gridColor;

  @override
  void paint(Canvas canvas, Size size) {
    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 1;
    for (int i = 0; i < 3; i++) {
      final y = size.height * (i / 2.0);
      canvas.drawLine(Offset(0, y), Offset(size.width, y), gridPaint);
    }
    if (buckets.isEmpty) return;
    var maxBytes = 1;
    for (final b in buckets) {
      maxBytes = math.max(maxBytes, b.totalBytes);
    }
    final slotWidth = size.width / buckets.length;
    final barWidth = math.max(4.0, slotWidth * 0.62);
    final proxyPaint = Paint()..color = proxyColor;
    final directPaint = Paint()..color = directColor;

    for (int i = 0; i < buckets.length; i++) {
      final b = buckets[i];
      final x = i * slotWidth + (slotWidth - barWidth) / 2;
      final totalH = (b.totalBytes / maxBytes) * (size.height - 4);
      if (totalH <= 0) continue;
      final proxyH = b.totalBytes > 0
          ? totalH * (b.proxyTotalBytes / b.totalBytes)
          : 0.0;
      final directH = math.max(0.0, totalH - proxyH);
      if (directH > 0) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(x, size.height - directH, barWidth, directH),
            const Radius.circular(2),
          ),
          directPaint,
        );
      }
      if (proxyH > 0) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(x, size.height - directH - proxyH, barWidth, proxyH),
            const Radius.circular(2),
          ),
          proxyPaint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _HourlyBarPainter oldDelegate) =>
      oldDelegate.buckets != buckets ||
      oldDelegate.proxyColor != proxyColor ||
      oldDelegate.directColor != directColor;
}
