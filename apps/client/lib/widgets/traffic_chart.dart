import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

const _kib = 1024;
const _mib = _kib * _kib;

(int, String) _scale(int bps) => switch (bps) {
  >= _mib => (_mib, 'MiB/s'),
  >= _kib => (_kib, 'KiB/s'),
  _ => (1, 'B/s'),
};

(String, String) formatTrafficRate(int? bps) {
  if (bps == null) return ('—', '');
  final (scale, unit) = _scale(bps);
  return ((bps / scale).toStringAsFixed(scale == 1 ? 0 : 2), unit);
}

/// Position relative to the latest observed frame, with gaps kept in real time.
double trafficX(int timestampMs, int latestMs) =>
    (1 - (latestMs - timestampMs) / 60000).clamp(0.0, 1.0);

/// 60-second real-time traffic panel.
/// Shows '—' when disconnected or when control API telemetry is unavailable (W02).
class TrafficPanel extends StatefulWidget {
  const TrafficPanel({
    super.key,
    required this.connectedAndHealthy,
    required this.downloadBps,
    required this.uploadBps,
    required this.history,
    required this.narrow,
    this.downlinkTotal,
    this.uplinkTotal,
    this.proxyDownlinkTotal,
    this.proxyUplinkTotal,
    this.connectionsIn,
    this.connectionsOut,
    this.memoryBytes,
    this.goroutines,
    this.onOpenConnections,
    this.onOpenStats,
  });

  final bool connectedAndHealthy;
  final int? downloadBps;
  final int? uploadBps;
  final List<TrafficPoint> history;
  final bool narrow;
  final int? downlinkTotal;
  final int? uplinkTotal;
  final int? proxyDownlinkTotal;
  final int? proxyUplinkTotal;
  final int? connectionsIn;
  final int? connectionsOut;
  final int? memoryBytes;
  final int? goroutines;
  final VoidCallback? onOpenConnections;
  final VoidCallback? onOpenStats;

  @override
  State<TrafficPanel> createState() => _TrafficPanelState();
}

class _TrafficPanelState extends State<TrafficPanel> {
  Timer? _expiry;
  bool _fresh = false;

  @override
  void initState() {
    super.initState();
    _observe();
  }

  @override
  void didUpdateWidget(TrafficPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.history.lastOrNull?.timestampMs !=
            widget.history.lastOrNull?.timestampMs ||
        oldWidget.connectedAndHealthy != widget.connectedAndHealthy) {
      _observe();
    }
  }

  // Also expire locally if the bridge itself stops delivering events.
  void _observe() {
    _expiry?.cancel();
    final stamp = widget.history.lastOrNull?.timestampMs;
    _fresh = false;
    if (stamp == null || !widget.connectedAndHealthy) return;
    final age = DateTime.now().millisecondsSinceEpoch - stamp;
    if (age >= 3000) return;
    _fresh = true;
    _expiry = Timer(Duration(milliseconds: 3000 - math.max(0, age)), () {
      setState(() => _fresh = false);
    });
  }

  @override
  void dispose() {
    _expiry?.cancel();
    super.dispose();
  }

  bool get _hasTelemetry =>
      widget.downlinkTotal != null ||
      widget.uplinkTotal != null ||
      widget.proxyDownlinkTotal != null ||
      widget.proxyUplinkTotal != null ||
      widget.connectionsIn != null ||
      (widget.memoryBytes != null && widget.memoryBytes! > 0) ||
      widget.onOpenConnections != null ||
      widget.onOpenStats != null;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final narrow = widget.narrow;
    final connectedAndHealthy = widget.connectedAndHealthy;
    final available =
        _fresh && widget.downloadBps != null && widget.uploadBps != null;
    final dlText = formatTrafficRate(available ? widget.downloadBps : null);
    final ulText = formatTrafficRate(available ? widget.uploadBps : null);
    final points = available ? widget.history : const <TrafficPoint>[];
    var peak = 0;
    for (final p in points) {
      peak = math.max(peak, math.max(p.downloadBps, p.uploadBps));
    }
    final (scale, unit) = _scale(peak);
    final step = math.max(1, (peak / (3 * scale)).ceil());
    final maximum = 3 * step;
    final scaled = MediaQuery.textScalerOf(context).scale(11);
    final axisWidth = math.max(24.0, scaled * maximum.toString().length + 4);
    final timeLabels = narrow && scaled > 15
        ? const ['−60s', '−30s', '现在']
        : const ['−60s', '−45s', '−30s', '−15s', '现在'];
    final ticks = [maximum, step * 2, step, 0];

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
                  '$unit · 最近 60 秒',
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
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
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
                if (_hasTelemetry) ...[
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (widget.downlinkTotal != null ||
                          widget.uplinkTotal != null)
                        OrbitTag(
                          icon: LucideIcons.hardDrive,
                          label:
                              '累计 ↓${formatByteSize(widget.downlinkTotal ?? 0)} ↑${formatByteSize(widget.uplinkTotal ?? 0)}',
                          muted: true,
                        ),
                      if (widget.proxyDownlinkTotal != null ||
                          widget.proxyUplinkTotal != null)
                        OrbitTag(
                          icon: LucideIcons.earth,
                          label:
                              '代理 ${formatByteSize((widget.proxyDownlinkTotal ?? 0) + (widget.proxyUplinkTotal ?? 0))}',
                          muted: true,
                        ),
                      if (widget.connectionsIn != null)
                        OrbitInkWell(
                          onTap: widget.onOpenConnections,
                          borderRadius: BorderRadius.circular(4),
                          child: OrbitTag(
                            icon: LucideIcons.activity,
                            label: widget.connectionsOut != null
                                ? '连接 ${widget.connectionsIn}/${widget.connectionsOut}'
                                : '连接 ${widget.connectionsIn}',
                            muted: !connectedAndHealthy,
                          ),
                        ),
                      if (widget.memoryBytes != null && widget.memoryBytes! > 0)
                        OrbitTag(
                          icon: LucideIcons.cpu,
                          label: widget.goroutines != null &&
                                  widget.goroutines! > 0
                              ? '内核 ${formatByteSize(widget.memoryBytes)} · ${widget.goroutines}G'
                              : '内核 ${formatByteSize(widget.memoryBytes)}',
                          muted: true,
                        ),
                      if (widget.onOpenConnections != null)
                        OrbitButton(
                          label: '实时连接',
                          icon: LucideIcons.activity,
                          compact: true,
                          style: OrbitButtonStyle.link,
                          onPressed: widget.onOpenConnections,
                        ),
                      if (widget.onOpenStats != null)
                        OrbitButton(
                          label: '流量统计',
                          icon: LucideIcons.hardDrive,
                          compact: true,
                          style: OrbitButtonStyle.link,
                          onPressed: widget.onOpenStats,
                        ),
                    ],
                  ),
                ],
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
                            label: '最近一分钟上下行速率曲线，单位 $unit',
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                CustomPaint(
                                  painter: _TrafficPainter(
                                    history: points,
                                    maxBps: maximum * scale,
                                    gridColor: t.border,
                                    downloadColor: t.accentSecondary,
                                    uploadColor: t.accentPrimary,
                                  ),
                                  size: Size.infinite,
                                ),
                                if (!available)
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
                                        connectedAndHealthy
                                            ? '正在等待实时速率…'
                                            : '未建立隧道 · 连接后显示实时速率',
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
  final (String, String) value;
  final bool narrow;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.centerLeft,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 4),
          Text(label, style: TextStyle(fontSize: 12, color: color)),
          const SizedBox(width: 6),
          Text(
            value.$1,
            style: OrbitFonts.mono(
              context,
              size: narrow ? 19 : 22,
              weight: FontWeight.w600,
              color: t.textPrimary,
            ),
          ),
          if (value.$2.isNotEmpty) ...[
            const SizedBox(width: 4),
            Text(
              value.$2,
              style: TextStyle(fontSize: 11, color: t.textSecondary),
            ),
          ],
        ],
      ),
    );
  }
}

class _TrafficPainter extends CustomPainter {
  _TrafficPainter({
    required this.history,
    required this.maxBps,
    required this.gridColor,
    required this.downloadColor,
    required this.uploadColor,
  });

  final List<TrafficPoint> history;
  final int maxBps;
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

    if (history.isEmpty) return;
    final latest = history.last.timestampMs;
    void drawSeries(
      int Function(TrafficPoint) rate,
      Color color,
      double opacity,
    ) {
      final line = Path();
      final fill = Path();
      Offset? previous;
      int? previousTime;
      for (final point in history) {
        final time = point.timestampMs;
        if (latest - time >= 60000 || time > latest) continue;
        final x = trafficX(time, latest) * size.width;
        final y =
            size.height -
            1 -
            (rate(point) / maxBps).clamp(0.0, 1.0) * (size.height - 4);
        // Never interpolate a stalled stream across an interval without data.
        if (previous == null ||
            previousTime == null ||
            time - previousTime > 2000) {
          if (previous != null) {
            fill.lineTo(previous.dx, size.height);
            fill.close();
          }
          line.moveTo(x, y);
          fill.moveTo(x, size.height);
        } else {
          line.lineTo(x, y);
        }
        fill.lineTo(x, y);
        previous = Offset(x, y);
        previousTime = time;
      }
      if (previous == null) return;
      fill.lineTo(previous.dx, size.height);
      fill.close();
      final shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          color.withValues(alpha: opacity),
          color.withValues(alpha: 0.0),
        ],
      ).createShader(Offset.zero & size);
      canvas.drawPath(fill, Paint()..shader = shader);
      canvas.drawPath(
        line,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.7
          ..strokeJoin = StrokeJoin.round,
      );
      canvas.drawCircle(previous, 2.6, Paint()..color = color);
    }

    drawSeries((p) => p.downloadBps, downloadColor, 0.22);
    drawSeries((p) => p.uploadBps, uploadColor, 0.10);
  }

  @override
  bool shouldRepaint(covariant _TrafficPainter oldDelegate) =>
      oldDelegate.history != history ||
      oldDelegate.maxBps != maxBps ||
      oldDelegate.gridColor != gridColor ||
      oldDelegate.downloadColor != downloadColor ||
      oldDelegate.uploadColor != uploadColor;
}
