import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../theme/orbit_theme.dart';

/// A small, self-contained 3D scene. Idle poses cost no animation frames.
class CapCat extends StatefulWidget {
  const CapCat({super.key, required this.size, this.connected = false});

  final double size;
  final bool connected;

  @override
  State<CapCat> createState() => _CapCatState();
}

class _CapCatState extends State<CapCat> with SingleTickerProviderStateMixin {
  static final _program = ui.FragmentProgram.fromAsset('shaders/cap_cat.frag');
  ui.FragmentShader? _shader;
  late final _motion = AnimationController(vsync: this);
  Timer? _idle;
  Offset _look = Offset.zero;
  bool _reduced = false;
  bool _jumping = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final program = await _program;
      if (mounted) setState(() => _shader = program.fragmentShader());
    } catch (error) {
      debugPrint('Unable to load cap cat shader: $error');
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced = OrbitMotion.reduced(context);
    _idle?.cancel();
    if (_reduced || !TickerMode.of(context)) {
      _motion.reset();
      _look = Offset.zero;
      return;
    }
    _idle = Timer.periodic(const Duration(milliseconds: 4700), (_) {
      if (!_motion.isAnimating) _animate(jump: false);
    });
  }

  @override
  void didUpdateWidget(CapCat oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.connected && widget.connected) _pet();
  }

  void _animate({required bool jump}) {
    _jumping = jump;
    _motion.duration = Duration(milliseconds: jump ? 620 : 290);
    _motion.forward(from: 0);
  }

  void _pet() {
    if (!_reduced) _animate(jump: true);
  }

  void _follow(Offset position) {
    if (_reduced) return;
    setState(() => _look = position / widget.size - const Offset(.5, .5));
  }

  @override
  void dispose() {
    _idle?.cancel();
    _motion.dispose();
    _shader?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final shader = _shader;
    return SizedBox.square(
      dimension: widget.size,
      child: RepaintBoundary(
        child: Semantics(
          label: '戴瓶盖帽的小猫',
          button: !_reduced,
          child: MouseRegion(
            cursor: _reduced ? MouseCursor.defer : SystemMouseCursors.click,
            onHover: (event) => _follow(event.localPosition),
            onExit: (_) => setState(() => _look = Offset.zero),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _reduced ? null : _pet,
              child: shader == null
                  ? const SizedBox.shrink()
                  : TweenAnimationBuilder<Offset>(
                      tween: Tween(end: _look),
                      duration: OrbitMotion.durationOf(
                        context,
                        OrbitMotion.fast,
                      ),
                      curve: Curves.easeOut,
                      builder: (context, look, _) => AnimatedBuilder(
                        animation: _motion,
                        builder: (context, _) {
                          final t = _motion.value;
                          final hop = _jumping ? 4 * t * (1 - t) : 0.0;
                          final blink = _jumping
                              ? 0.0
                              : math.pow(math.sin(math.pi * t), 2).toDouble();
                          return CustomPaint(
                            painter: _CatPainter(
                              shader,
                              look,
                              blink,
                              hop,
                              hop * math.cos(math.pi * t),
                            ),
                          );
                        },
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CatPainter extends CustomPainter {
  const _CatPainter(this.shader, this.look, this.blink, this.hop, this.tilt);
  final ui.FragmentShader shader;
  final Offset look;
  final double blink, hop, tilt;

  @override
  void paint(Canvas canvas, Size size) {
    shader
      ..setFloat(0, size.width)
      ..setFloat(1, size.height)
      ..setFloat(2, .06 + look.dx * 1.12)
      ..setFloat(3, .13 + look.dy * .36)
      ..setFloat(4, blink)
      ..setFloat(5, hop)
      ..setFloat(6, .035 + tilt * .32);
    canvas.drawRect(Offset.zero & size, Paint()..shader = shader);
  }

  @override
  bool shouldRepaint(_CatPainter old) =>
      old.look != look ||
      old.blink != blink ||
      old.hop != hop ||
      old.tilt != tilt;
}
