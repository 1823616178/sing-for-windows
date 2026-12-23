import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../theme/orbit_theme.dart';

/// Distance is integrated in logical pixels, independent of window size or FPS.
class BorderRacer extends StatefulWidget {
  const BorderRacer({
    super.key,
    required this.starting,
    required this.connected,
    this.animate = true,
    this.fromPowerButton = false,
  });

  final bool starting, connected, animate;
  final bool fromPowerButton;

  @override
  State<BorderRacer> createState() => _BorderRacerState();
}

class _BorderRacerState extends State<BorderRacer>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final _travel = ValueNotifier<double>(0);
  final _cursor = ValueNotifier<Offset?>(null);
  late final Ticker _ticker = createTicker(_tick);
  Duration _last = Duration.zero;
  double _speed = 106;
  ui.FragmentShader? _head;
  ui.PathMetric? _track;
  Size? _bounds;
  bool _visible = true, _enabled = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _visible = _isVisible(WidgetsBinding.instance.lifecycleState);
    _loadDriver();
  }

  Future<void> _loadDriver() async {
    try {
      final program = await ui.FragmentProgram.fromAsset(
        'shaders/cap_cat.frag',
      );
      if (mounted) setState(() => _head = program.fragmentShader());
    } catch (error) {
      debugPrint('Unable to load racer: $error');
    }
  }

  bool _isVisible(AppLifecycleState? state) =>
      state == null ||
      state == AppLifecycleState.resumed ||
      state == AppLifecycleState.inactive;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _visible = _isVisible(state);
    _syncTicker();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _enabled = TickerMode.of(context) && !OrbitMotion.reduced(context);
    _syncTicker();
  }

  @override
  void didUpdateWidget(BorderRacer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.fromPowerButton != oldWidget.fromPowerButton) {
      _bounds = null;
      _travel.value = 0;
    }
    _syncTicker();
  }

  void _syncTicker() {
    final play = widget.animate && _visible && _enabled;
    if (play == _ticker.isActive) return;
    if (play) {
      _last = Duration.zero;
      _ticker.start();
    } else {
      _ticker.stop();
    }
  }

  void _tick(Duration elapsed) {
    if (widget.fromPowerButton && _head == null) return;
    final launching = widget.fromPowerButton && _travel.value < 260;
    final delta = (elapsed - _last).inMicroseconds;
    if (delta < (widget.starting || launching ? 15000 : 30000)) return;
    _last = elapsed;
    final dt = math.min(delta / 1e6, .08);
    final target = widget.starting || launching
        ? 460.0
        : widget.connected
        ? 235.0
        : 106.0;
    _speed += (target - _speed) * (1 - math.exp(-dt * 6));
    _travel.value += _speed * dt;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ticker.dispose();
    _travel.dispose();
    _cursor.dispose();
    _head?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      opaque: false,
      hitTestBehavior: HitTestBehavior.translucent,
      onHover: (event) {
        final interior = (Offset.zero & (_bounds ?? Size.zero)).deflate(105);
        _cursor.value = interior.contains(event.localPosition)
            ? null
            : event.localPosition;
      },
      onExit: (_) => _cursor.value = null,
      child: IgnorePointer(
        child: ExcludeSemantics(
          child: LayoutBuilder(
            builder: (_, box) {
              final size = box.biggest;
              if (size.shortestSide < 160 || _head == null) {
                return const SizedBox.shrink();
              }
              final scale = widget.fromPowerButton
                  ? (size.shortestSide / 390).clamp(.82, 1.0)
                  : (size.shortestSide / 790).clamp(.74, 1.12);
              if (_bounds != size) {
                _bounds = size;
                final rim = (Offset.zero & size).deflate(20.5 * scale);
                // Counter-clockwise, so the wheels always touch the outer rail.
                final r = 50.0 * scale;
                final start = widget.fromPowerButton
                    ? rim.center.dx
                    : rim.width * .25;
                final track = Path()..moveTo(start, rim.bottom);
                void bend(double x, double y, double a, double b) {
                  track.lineTo(x, y);
                  track.arcToPoint(
                    Offset(a, b),
                    radius: Radius.circular(r),
                    clockwise: false,
                  );
                }

                bend(rim.right - r, rim.bottom, rim.right, rim.bottom - r);
                bend(rim.right, rim.top + r, rim.right - r, rim.top);
                bend(rim.left + r, rim.top, rim.left, rim.top + r);
                bend(rim.left, rim.bottom - r, rim.left + r, rim.bottom);
                _track = (track..close()).computeMetrics().first;
              }
              return Flow(
                delegate: _Ride(
                  _track!,
                  _travel,
                  _cursor,
                  scale,
                  widget.fromPowerButton,
                ),
                children: [
                  SizedBox(
                    width: 100,
                    height: 48,
                    child: CustomPaint(
                      painter: _Roadster(
                        _travel,
                        _head!,
                        widget.starting,
                        launch: widget.fromPowerButton,
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class _Ride extends FlowDelegate {
  _Ride(this.track, this.travel, this.cursor, this.scale, this.launch)
    : super(repaint: Listenable.merge([travel, cursor]));
  final ui.PathMetric track;
  final ValueNotifier<double> travel;
  final ValueNotifier<Offset?> cursor;
  final double scale;
  final bool launch;

  @override
  BoxConstraints getConstraintsForChild(int i, BoxConstraints constraints) =>
      const BoxConstraints.tightFor(width: 100, height: 48);

  @override
  void paintChildren(FlowPaintingContext context) {
    final location = track.getTangentForOffset(travel.value % track.length)!;
    final pointer = cursor.value;
    final distance = pointer == null
        ? 120.0
        : (location.position - pointer).distance;
    final zoom = launch
        ? Curves.easeOutBack.transform((travel.value / 68).clamp(0.0, 1.0))
        : 1.0;
    context.paintChild(
      0,
      opacity: ((distance - 40) / 52).clamp(.08, 1.0),
      transform: Matrix4.identity()
        ..translateByDouble(location.position.dx, location.position.dy, 0, 1)
        ..rotateZ(-location.angle)
        ..scaleByDouble(scale * zoom, scale * zoom, 1, 1)
        ..translateByDouble(-57, -26, 0, 1),
    );
  }

  @override
  bool shouldRepaint(_Ride old) => track != old.track || scale != old.scale;
}

class _Roadster extends CustomPainter {
  _Roadster(this.travel, this.driver, this.boost, {this.launch = false})
    : super(repaint: travel);
  final ValueNotifier<double> travel;
  final ui.FragmentShader driver;
  final bool boost;
  final bool launch;

  @override
  void paint(Canvas c, Size size) {
    final d = travel.value;
    final boosting = boost || (launch && d < 260);
    final wave = math.sin(d * .16);
    const ink = Color(0xff352338);
    Paint solid(Color color) => Paint()..color = color;
    Paint stroke(Color color, double width) => solid(color)
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = width;
    // The tyres stay on the track while the suspended body bobs.
    c.save();
    c.translate(0, wave * .65);
    final tip = (boosting ? 3.0 : 13.0) + wave * 2;
    final flame = Path()
      ..moveTo(32, 30)
      ..quadraticBezierTo(24, 26, tip, 31)
      ..lineTo(14, 33)
      ..lineTo(tip + 2, 36)
      ..quadraticBezierTo(20, 39, 32, 35)
      ..close();
    c.drawPath(
      flame,
      Paint()
        ..shader = ui.Gradient.linear(
          Offset(tip, 33),
          const Offset(32, 33),
          const [
            Color(0x44ff3b08),
            Color(0xffff6313),
            Color(0xffffd239),
            Color(0xffffffdf),
          ],
          const [0, .37, .75, 1],
        ),
    );
    c.drawRRect(
      RRect.fromLTRBR(26, 28, 40, 38, const Radius.circular(3)),
      Paint()
        ..shader = ui.Gradient.linear(
          const Offset(0, 28),
          const Offset(0, 38),
          const [Color(0xff60587a), Color(0xffffd5a5), Color(0xff562d27)],
          const [0, .35, 1],
        ),
    );
    c.drawOval(
      const Rect.fromLTWH(45, 17, 18, 16),
      solid(const Color(0xffa54919)),
    );
    c.drawLine(const Offset(66, 31), const Offset(64, 21), stroke(ink, 2));
    c.drawLine(const Offset(60, 23), const Offset(67, 19), stroke(ink, 2));
    c.drawLine(
      const Offset(53, 24),
      const Offset(62, 23),
      stroke(const Color(0xffcf7532), 4),
    );
    c.save();
    c.translate(26, -6 + wave * .4);
    driver
      ..setFloat(0, 45)
      ..setFloat(1, 45)
      ..setFloat(2, .80 + .035 * wave)
      ..setFloat(3, .04)
      ..setFloat(4, 0)
      ..setFloat(5, 0)
      ..setFloat(6, boosting ? -.13 : .045)
      ..setFloat(7, 3)
      ..setFloat(8, 0);
    c.drawRect(const Rect.fromLTWH(0, 0, 45, 45), Paint()..shader = driver);
    c.restore();
    final hull = Path()
      ..moveTo(32, 39)
      ..quadraticBezierTo(29, 27, 35, 23)
      ..cubicTo(45, 27, 53, 27, 65, 24)
      ..quadraticBezierTo(83, 24, 91, 37)
      ..quadraticBezierTo(92, 40, 84, 40)
      ..close();
    c.drawPath(
      hull,
      Paint()
        ..shader = ui.Gradient.linear(
          const Offset(0, 23),
          const Offset(0, 40),
          const [
            Color(0xffffef9c),
            Color(0xffffb53d),
            Color(0xffff821d),
            Color(0xffc04308),
          ],
          const [0, .29, .73, 1],
        ),
    );
    c.drawPath(hull, stroke(const Color(0xff803a13), 1.25));
    c.drawLine(
      const Offset(37, 28),
      const Offset(62, 28),
      stroke(const Color(0xffffda72), 1.5),
    );
    c.drawLine(const Offset(90, 38), const Offset(97, 38), stroke(ink, 2.6));
    c.drawOval(
      const Rect.fromLTWH(84, 32, 5, 3),
      solid(const Color(0xfffff9bf)),
    );
    for (final x in [45.0, 74.0]) {
      for (int i = 0; i < 3; i++) {
        c.drawCircle(
          Offset(x + i * .7, 29 + i * 2.8),
          .76,
          solid(const Color(0xff903b0d)),
        );
      }
    }
    c.restore();
    for (final x in [42.0, 77.0]) {
      c.save();
      c.translate(x, 40);
      c.drawCircle(Offset.zero, 5.35, solid(ink));
      c.drawCircle(Offset.zero, 3.4, solid(const Color(0xffbab5ce)));
      c.rotate(d / 5.35);
      c.drawLine(const Offset(-2, 0), const Offset(2, 0), stroke(ink, 1.4));
      c.drawCircle(Offset.zero, 1.2, solid(const Color(0xffffbd42)));
      c.restore();
    }
  }

  @override
  bool shouldRepaint(_Roadster old) =>
      driver != old.driver || boost != old.boost || launch != old.launch;
}
