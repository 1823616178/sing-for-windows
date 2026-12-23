import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../theme/orbit_theme.dart';
import 'orbit_action.dart';

/// The cat reacts to the actual tunnel state. A tap alone never shows success.
class ConnectionCatButton extends StatefulWidget {
  const ConnectionCatButton({
    super.key,
    required this.phase,
    required this.powerLabel,
    required this.shortLabel,
    required this.disabled,
    required this.starting,
    required this.onPower,
  });

  final ConnectionPhase phase;
  final String powerLabel;
  final String shortLabel;
  final bool disabled;
  final bool starting;
  final OrbitCallback onPower;

  @override
  State<ConnectionCatButton> createState() => _ConnectionCatButtonState();
}

class _ConnectionCatButtonState extends State<ConnectionCatButton>
    with SingleTickerProviderStateMixin {
  late final _motion = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 690),
    value: 1,
  );
  bool _pressed = false;
  bool _reduced = false;

  bool get _busy =>
      widget.starting || widget.phase == ConnectionPhase.disconnecting;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced = OrbitMotion.reduced(context);
    if (_reduced) {
      _motion.value = 1;
    } else if (_busy && !_motion.isAnimating) {
      _motion.repeat(period: const Duration(milliseconds: 1100));
    }
  }

  @override
  void didUpdateWidget(ConnectionCatButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.disabled) _pressed = false;
    if (_reduced) return;
    final wasBusy =
        oldWidget.starting || oldWidget.phase == ConnectionPhase.disconnecting;
    if (_busy && !wasBusy) {
      _motion.repeat(period: const Duration(milliseconds: 1100));
    } else if (!_busy && (wasBusy || oldWidget.phase != widget.phase)) {
      _motion.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _motion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final color = switch (widget.phase) {
      ConnectionPhase.connected => const Color(0xffff8a28),
      ConnectionPhase.failed => t.error,
      ConnectionPhase.controlApiLost ||
      ConnectionPhase.recoveryPending => t.warning,
      ConnectionPhase.disconnecting => t.textSecondary,
      _ => t.accentPrimary,
    };
    return Semantics(
      button: true,
      enabled: !widget.disabled,
      label: widget.powerLabel,
      child: Tooltip(
        message: widget.powerLabel,
        excludeFromSemantics: true,
        child: OrbitAction(
          inline: true,
          builder: (run, locked) => InkWell(
            key: const Key('compact-bottom-power-btn'),
            borderRadius: BorderRadius.circular(18),
            onHighlightChanged: (down) => setState(() => _pressed = down),
            onTap: widget.disabled || locked
                ? null
                : () => run(() {
                    if (Platform.isAndroid || Platform.isIOS) {
                      HapticFeedback.mediumImpact();
                    }
                    return widget.onPower();
                  }),
            child: ExcludeSemantics(
              child: RepaintBoundary(
                child: AnimatedScale(
                  scale: _pressed && !_reduced ? .92 : 1,
                  duration: OrbitMotion.durationOf(
                    context,
                    Duration(milliseconds: _pressed ? 75 : 260),
                  ),
                  curve: _pressed ? Curves.easeOut : Curves.easeOutBack,
                  child: SizedBox.expand(
                    child: FittedBox(child: _buildCat(context, color)),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCat(BuildContext context, Color color) {
    return TweenAnimationBuilder<Color?>(
      tween: ColorTween(end: color),
      duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
      builder: (context, tint, child) => CustomPaint(
        painter: _CatPainter(
          tint: tint!,
          phase: widget.phase,
          busy: _busy,
          pressed: _pressed,
          motion: _motion,
        ),
        child: child,
      ),
      child: _buildLabel(context.orbit),
    );
  }

  Widget _buildLabel(OrbitColorTokens t) {
    final icon = switch (widget.phase) {
      ConnectionPhase.failed => LucideIcons.refreshCw,
      ConnectionPhase.missingCore => LucideIcons.download,
      ConnectionPhase.missingProfile => LucideIcons.logIn,
      ConnectionPhase.recoveryPending ||
      ConnectionPhase.profileNeedsReview => LucideIcons.circleAlert,
      _ => LucideIcons.power,
    };

    return SizedBox(
      width: 80,
      height: 54,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 32, 16, 4),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_busy)
                SizedBox.square(
                  dimension: 11,
                  child: CircularProgressIndicator(
                    color: t.textOnAccent,
                    strokeWidth: 1.7,
                    value: _reduced ? .75 : null,
                  ),
                )
              else
                Icon(icon, size: 12, color: t.textOnAccent),
              const SizedBox(width: 3),
              Text(
                widget.shortLabel,
                maxLines: 1,
                softWrap: false,
                style: TextStyle(
                  fontSize: 11.5,
                  height: 1.15,
                  fontWeight: FontWeight.w800,
                  letterSpacing: .3,
                  color: t.textOnAccent,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CatPainter extends CustomPainter {
  _CatPainter({
    required this.tint,
    required this.phase,
    required this.busy,
    required this.pressed,
    required this.motion,
  }) : super(repaint: motion);

  final Color tint;
  final ConnectionPhase phase;
  final bool busy;
  final bool pressed;
  final Animation<double> motion;

  static const ink = Color(0xff241b18);
  static const cream = Color(0xfffff3d7);
  static const pink = Color(0xfff18b81);

  @override
  void paint(Canvas canvas, Size size) {
    final online = phase == ConnectionPhase.connected;
    final sad =
        phase == ConnectionPhase.failed ||
        phase == ConnectionPhase.controlApiLost ||
        phase == ConnectionPhase.recoveryPending;
    final beat = math.sin(motion.value * math.pi * 2);
    final pop = !busy && motion.value < 1
        ? math.sin(motion.value * math.pi)
        : 0.0;
    final lift = pressed
        ? -3.5
        : busy
        ? beat.abs() * 1.4
        : pop * (online ? 4.0 : 1.6);
    final look = busy ? beat * 2.2 : 0.0;
    final fur = Color.lerp(tint, cream, .43)!;
    final shadow = Color.lerp(tint, ink, .38)!;
    Paint fill(Color color) => Paint()..color = color;
    Paint stroke(Color color, double width) => fill(color)
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = width;
    void oval(double x, double y, double w, double h, Color color) {
      canvas.drawOval(
        Rect.fromCenter(center: Offset(x, y), width: w, height: h),
        fill(color),
      );
    }

    void sides(void Function(double sign) draw) {
      for (final sign in [-1.0, 1.0]) {
        canvas.save();
        canvas.scale(sign, 1);
        draw(sign);
        canvas.restore();
      }
    }

    canvas.save();
    canvas.translate(40, 0);
    canvas.drawOval(
      const Rect.fromLTWH(-32, 12, 64, 39),
      fill(tint.withValues(alpha: .24))
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 7),
    );

    // The head bobs behind the switch. Its paws stay on the top edge.
    canvas.save();
    canvas.translate(look * .45, -lift);
    canvas.translate(0, 24);
    canvas.rotate(sad ? .10 : look * .028);
    canvas.translate(0, -24);
    sides((sign) {
      canvas.save();
      canvas.translate(15, 15);
      canvas.rotate(pressed || sad ? .46 : -.13 * beat * sign);
      final ear = Path()
        ..moveTo(-9, -4)
        ..quadraticBezierTo(-2, -13, 4, -14)
        ..quadraticBezierTo(8, -14, 7, 6)
        ..close();
      canvas.drawPath(ear, fill(fur));
      canvas.drawPath(
        Path()
          ..moveTo(-4, -4)
          ..quadraticBezierTo(0, -9, 3, -10)
          ..quadraticBezierTo(5, -10, 4, 1)
          ..close(),
        fill(pink),
      );
      canvas.restore();
    });
    const head = Rect.fromLTWH(-24, 6, 48, 33);
    canvas.drawRRect(
      RRect.fromRectAndRadius(head, const Radius.circular(17)),
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [fur, tint],
        ).createShader(head),
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(-14, 21, 28, 15),
        const Radius.circular(8),
      ),
      fill(cream),
    );
    canvas.drawLine(
      const Offset(0, 7),
      const Offset(0, 11),
      stroke(shadow, 2.4),
    );
    sides((sign) {
      canvas.drawLine(
        const Offset(5, 7.8),
        const Offset(4.4, 10),
        stroke(shadow, 2),
      );
      oval(15.7, 23, 6.3, 3.2, pink);
      canvas.drawLine(
        const Offset(20, 21),
        const Offset(27, 19.8),
        stroke(fur, 1.2),
      );
      canvas.drawLine(
        const Offset(20, 23.5),
        const Offset(27, 25),
        stroke(fur, 1.2),
      );
      final eye = stroke(ink, 2.1);
      if (pressed) {
        canvas.drawLine(const Offset(7, 19), const Offset(12, 19), eye);
      } else if (online && !busy) {
        canvas.drawPath(
          Path()
            ..moveTo(6.5, 19.5)
            ..quadraticBezierTo(9.5, 13, 12.5, 19.5),
          eye,
        );
      } else {
        final x = 9.5 + look * sign;
        oval(x, 18.5, 5.2, 6.6, ink);
        oval(x - .8 * sign, 17.2, 1.8, 1.9, Colors.white);
        if (sad) {
          canvas.drawLine(
            const Offset(7.4, 12.3),
            const Offset(11, 13.5),
            stroke(ink, 1.4),
          );
        }
      }
    });
    oval(0, 21.8, 3.5, 2.4, ink);
    if (busy || sad) {
      oval(0, 25, 3, 3.4, ink);
    } else {
      sides(
        (_) => canvas.drawPath(
          Path()
            ..moveTo(0, 22)
            ..cubicTo(0, 25.5, 4, 26, 4.5, 23.4),
          stroke(ink, 1.3),
        ),
      );
    }
    canvas.restore();

    const face = Rect.fromLTWH(-39, 30, 78, 21);
    final cap = RRect.fromRectAndRadius(face, const Radius.circular(11));
    canvas.drawRRect(cap.shift(const Offset(0, 2)), fill(shadow));
    canvas.drawRRect(
      cap,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [fur, tint],
        ).createShader(face),
    );
    canvas.drawRRect(cap, stroke(fur, 1));
    sides((sign) {
      canvas.save();
      canvas.translate(24, 30 - (busy && beat * sign > 0 ? beat.abs() * 3 : 0));
      oval(0, 1, 12, 10, shadow);
      oval(0, 0, 12, 10, cream);
      for (final x in [-1.6, 1.6]) {
        canvas.drawLine(Offset(x, 2.3), Offset(x, 4.3), stroke(tint, 1.1));
      }
      canvas.restore();
      if (online) {
        canvas.translate(30 + 3 * pop, (sign < 0 ? 10 : 14) - 4 * pop);
        final radius = 2.7 + pop * (2.2 + sign * beat * 1.6);
        canvas.scale(radius);
        final star = Path()
          ..moveTo(0, -1.3)
          ..quadraticBezierTo(.1, -.1, 1, 0)
          ..quadraticBezierTo(.1, .1, 0, 1.3)
          ..quadraticBezierTo(-.1, .1, -1, 0)
          ..quadraticBezierTo(-.1, -.1, 0, -1.3);
        canvas.drawPath(star, fill(fur));
      }
    });
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CatPainter old) =>
      old.tint != tint ||
      old.phase != phase ||
      old.busy != busy ||
      old.pressed != pressed ||
      old.motion != motion;
}
