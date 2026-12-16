import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

/// 60-second unified MB/s real-time traffic panel matching docs/04-ui.md.
/// Shows '—' when disconnected or when control API telemetry is unavailable (W02).
class TrafficPanel extends StatelessWidget {
  const TrafficPanel({
    super.key,
    required this.connectedAndHealthy,
    required this.downloadBps,
    required this.uploadBps,
    required this.history,
    required this.narrow,
  });

  final bool connectedAndHealthy;
  final int? downloadBps;
  final int? uploadBps;
  final List<TrafficPoint> history;
  final bool narrow;

  static String _formatMbps(int? bps) {
    if (bps == null) return '—';
    final mbs = bps / (1024 * 1024);
    return mbs.toStringAsFixed(2);
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final dlText = connectedAndHealthy ? _formatMbps(downloadBps) : '—';
    final ulText = connectedAndHealthy ? _formatMbps(uploadBps) : '—';

    double maxMbs = 12.0;
    if (connectedAndHealthy && history.isNotEmpty) {
      double peak = 0;
      for (final p in history) {
        peak = math.max(
          peak,
          math.max(p.downloadBps, p.uploadBps) / (1024 * 1024),
        );
      }
      if (peak > 12.0) {
        maxMbs = (peak / 4.0).ceil() * 4.0;
      }
    }
    final scaled = MediaQuery.textScalerOf(context).scale(11);
    final axisWidth = math.max(
      24.0,
      scaled * maxMbs.round().toString().length + 4,
    );
    final timeLabels = narrow && scaled > 15
        ? const ['−60s', '−30s', '现在']
        : const ['−60s', '−45s', '−30s', '−15s', '现在'];
    final ticks = [
      maxMbs.round(),
      (maxMbs * 2 / 3).round(),
      (maxMbs / 3).round(),
      0,
    ];

    return OrbitBox(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: t.borderSubtle)),
            ),
            child: Wrap(
              spacing: 12,
              runSpacing: 4,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      LucideIcons.activity,
                      size: 17,
                      color: t.accentPrimary,
                    ),
                    const SizedBox(width: 8),
                    Text('实时流量', style: OrbitFonts.heading(context, size: 15)),
                  ],
                ),
                Text(
                  'MB/s · 最近 60 秒',
                  style: TextStyle(fontSize: 12, color: t.textMuted),
                ),
              ],
            ),
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(
              narrow ? 12 : 16,
              12,
              narrow ? 12 : 16,
              8,
            ),
            child: Wrap(
              spacing: narrow ? 20 : 36,
              runSpacing: 8,
              children: [
                _RateMetric(
                  label: '下载',
                  icon: LucideIcons.arrowDown,
                  color: t.accentSecondary,
                  value: dlText,
                  narrow: narrow,
                ),
                _RateMetric(
                  label: '上传',
                  icon: LucideIcons.arrowUp,
                  color: t.accentPrimary,
                  value: ulText,
                  narrow: narrow,
                ),
              ],
            ),
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(
              narrow ? 12 : 16,
              4,
              narrow ? 12 : 16,
              12,
            ),
            child: SizedBox(
              height: math.max(narrow ? 118.0 : 138.0, scaled * 9),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    width: axisWidth,
                    child: Padding(
                      padding: EdgeInsets.only(bottom: scaled * 1.5 + 6),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: ticks
                            .map(
                              (v) => Text(
                                '$v',
                                style: OrbitFonts.mono(
                                  context,
                                  size: 11,
                                  color: t.textMuted,
                                ),
                              ),
                            )
                            .toList(),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      children: [
                        Expanded(
                          child: Semantics(
                            label: '最近一分钟上下行速率曲线，单位 MB/s',
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                CustomPaint(
                                  painter: _TrafficPainter(
                                    history: connectedAndHealthy
                                        ? history
                                        : const [],
                                    maxMbs: maxMbs,
                                    gridColor: t.border,
                                    downloadColor: t.accentSecondary,
                                    uploadColor: t.accentPrimary,
                                  ),
                                  size: Size.infinite,
                                ),
                                if (!connectedAndHealthy)
                                  Center(
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 4,
                                      ),
                                      decoration: BoxDecoration(
                                        color: t.surface1.withValues(
                                          alpha: 0.9,
                                        ),
                                        borderRadius: BorderRadius.circular(4),
                                        border: Border.all(
                                          color: t.borderSubtle,
                                        ),
                                      ),
                                      child: Text(
                                        '未建立隧道 · 连接后显示实时速率',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: t.textMuted,
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: timeLabels
                              .map((label) => _AxisLabel(label: label))
                              .toList(),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AxisLabel extends StatelessWidget {
  const _AxisLabel({required this.label});
  final String label;

  @override
  Widget build(BuildContext context) {
    return Text(
      label,
      style: OrbitFonts.mono(context, size: 11, color: context.orbit.textMuted),
    );
  }
}

class _RateMetric extends StatelessWidget {
  const _RateMetric({
    required this.label,
    required this.icon,
    required this.color,
    required this.value,
    required this.narrow,
  });

  final String label;
  final IconData icon;
  final Color color;
  final String value;
  final bool narrow;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        Icon(icon, size: 14, color: color),
        const SizedBox(width: 4),
        Text(label, style: TextStyle(fontSize: 12, color: color)),
        const SizedBox(width: 6),
        Text(
          value,
          style: OrbitFonts.mono(
            context,
            size: narrow ? 19 : 22,
            weight: FontWeight.w600,
            color: t.textPrimary,
          ),
        ),
        const SizedBox(width: 4),
        Text('MB/s', style: TextStyle(fontSize: 11, color: t.textSecondary)),
      ],
    );
  }
}

class _TrafficPainter extends CustomPainter {
  _TrafficPainter({
    required this.history,
    required this.maxMbs,
    required this.gridColor,
    required this.downloadColor,
    required this.uploadColor,
  });

  final List<TrafficPoint> history;
  final double maxMbs;
  final Color gridColor;
  final Color downloadColor;
  final Color uploadColor;

  @override
  void paint(Canvas canvas, Size size) {
    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 1;

    // 4 dashed horizontal gridlines
    for (int i = 0; i < 4; i++) {
      final y = (size.height - 2) * (i / 3.0) + 1;
      const dash = 3.0;
      const gap = 3.0;
      double x = 0;
      while (x < size.width) {
        canvas.drawLine(
          Offset(x, y),
          Offset(math.min(x + dash, size.width), y),
          gridPaint,
        );
        x += dash + gap;
      }
    }

    if (history.length < 2) return;

    const totalSlots = 60;
    final startSlot = totalSlots - history.length;

    Path buildSeries(double Function(TrafficPoint) getMbs) {
      final path = Path();
      for (int i = 0; i < history.length; i++) {
        final slot = startSlot + i;
        final x = (slot / (totalSlots - 1)) * size.width;
        final v = getMbs(history[i]).clamp(0.0, maxMbs);
        final y = size.height - 1 - (v / maxMbs) * (size.height - 4);
        if (i == 0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }
      return path;
    }

    final dlPath = buildSeries((p) => p.downloadBps / (1024 * 1024));
    final ulPath = buildSeries((p) => p.uploadBps / (1024 * 1024));

    // Area gradient under download line
    final firstX = (startSlot / (totalSlots - 1)) * size.width;
    final dlFillPath = Path.from(dlPath)
      ..lineTo(size.width, size.height - 1)
      ..lineTo(firstX, size.height - 1)
      ..close();

    final dlFillPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          downloadColor.withValues(alpha: 0.22),
          downloadColor.withValues(alpha: 0.01),
        ],
      ).createShader(Rect.fromLTWH(0, 0, size.width, size.height));
    canvas.drawPath(dlFillPath, dlFillPaint);

    // Subtle area gradient under upload line
    final ulFillPath = Path.from(ulPath)
      ..lineTo(size.width, size.height - 1)
      ..lineTo(firstX, size.height - 1)
      ..close();
    final ulFillPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          uploadColor.withValues(alpha: 0.10),
          uploadColor.withValues(alpha: 0.0),
        ],
      ).createShader(Rect.fromLTWH(0, 0, size.width, size.height));
    canvas.drawPath(ulFillPath, ulFillPaint);

    final dlStroke = Paint()
      ..color = downloadColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.7
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(dlPath, dlStroke);

    final ulStroke = Paint()
      ..color = uploadColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(ulPath, ulStroke);

    // Live endpoint markers at the latest sample
    final latest = history.last;
    final lastDlY =
        size.height -
        1 -
        ((latest.downloadBps / (1024 * 1024)).clamp(0.0, maxMbs) / maxMbs) *
            (size.height - 4);
    final lastUlY =
        size.height -
        1 -
        ((latest.uploadBps / (1024 * 1024)).clamp(0.0, maxMbs) / maxMbs) *
            (size.height - 4);
    canvas.drawCircle(
      Offset(size.width - 1.5, lastDlY),
      3.0,
      Paint()..color = downloadColor,
    );
    canvas.drawCircle(
      Offset(size.width - 1.5, lastUlY),
      2.6,
      Paint()..color = uploadColor,
    );
  }

  @override
  bool shouldRepaint(covariant _TrafficPainter oldDelegate) =>
      oldDelegate.history != history ||
      oldDelegate.maxMbs != maxMbs ||
      oldDelegate.gridColor != gridColor;
}
