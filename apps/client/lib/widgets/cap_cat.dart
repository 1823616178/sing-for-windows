import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../theme/orbit_theme.dart';
import 'sword_cat.dart';

/// Scale the two scenes together so each pet keeps its own gesture area.
class PetLineup extends StatelessWidget {
  const PetLineup({
    super.key,
    required this.size,
    this.connected = false,
    this.starting = false,
  });

  final double size;
  final bool connected;
  final bool starting;

  @override
  Widget build(BuildContext context) {
    const swordWidth = 1.4;
    return LayoutBuilder(
      builder: (context, constraints) {
        final unit = math.min(
          size,
          constraints.maxWidth / (_sceneWidth + swordWidth),
        );
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            CapCat(size: unit, connected: connected, starting: starting),
            SizedBox(
              width: unit * swordWidth,
              height: unit,
              child: SwordCat(connected: connected, starting: starting),
            ),
          ],
        );
      },
    );
  }
}

/// The cap cat and friends share a clock, but only tick during a gesture.
class CapCat extends StatefulWidget {
  const CapCat({
    super.key,
    required this.size,
    this.connected = false,
    this.starting = false,
  });

  final double size;
  final bool connected;
  final bool starting;

  @override
  State<CapCat> createState() => _CapCatState();
}

enum _Pet {
  mouse('杰瑞鼠', .42, .86),
  cat('戴瓶盖帽的小猫', 1.16, 1),
  dog('戴红色钉圈的斗牛犬', 1.96, 1);

  const _Pet(this.label, this.x, this.scale);
  final String label;
  final double x, scale;

  // Pass to a neighbour first, then across the group and back.
  List<_Pet> get rally => switch (this) {
    mouse => const [mouse, cat, dog, mouse],
    cat => const [cat, mouse, dog, cat],
    dog => const [dog, cat, mouse, dog],
  };

  double get pawSide => this == mouse ? 1 : -1;
  double get contactX => x + pawSide * scale * .24;
}

const _sceneWidth = 2.4;

class _CapCatState extends State<CapCat>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  List<ui.FragmentShader>? _shaders;
  late final _motion = AnimationController(vsync: this);
  Timer? _idle;
  Offset _look = Offset.zero;
  bool _enabled = false;
  bool _visible = true;
  _Pet? _leader;
  int _round = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _visible = _isVisible(WidgetsBinding.instance.lifecycleState);
    _load();
  }

  bool _isVisible(AppLifecycleState? state) =>
      state == null ||
      state == AppLifecycleState.resumed ||
      state == AppLifecycleState.inactive;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _visible = _isVisible(state);
    if (!_visible) {
      _idle?.cancel();
      _motion.stop();
    } else if (_enabled) {
      if (widget.starting) {
        _play(_Pet.mouse);
      } else {
        _scheduleIdle();
      }
    }
  }

  Future<void> _load() async {
    try {
      final program = await ui.FragmentProgram.fromAsset(
        'shaders/cap_cat.frag',
      );
      if (mounted) {
        setState(() {
          _shaders = [for (final _ in _Pet.values) program.fragmentShader()];
        });
      }
    } catch (error) {
      debugPrint('Unable to load cap cat shader: $error');
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = !OrbitMotion.reduced(context) && TickerMode.of(context);
    if (enabled == _enabled) return;
    _enabled = enabled;
    if (enabled) {
      if (widget.starting) {
        _play(_Pet.mouse);
      } else {
        _scheduleIdle();
      }
    } else {
      _idle?.cancel();
      _motion.reset();
      _look = Offset.zero;
    }
  }

  @override
  void didUpdateWidget(CapCat oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.starting && widget.starting) {
      _play(_Pet.mouse);
    } else if (!oldWidget.connected &&
        widget.connected &&
        !_motion.isAnimating) {
      _play(_Pet.cat);
    }
  }

  void _scheduleIdle() {
    _idle?.cancel();
    if (!_enabled || !_visible) return;
    if (widget.starting) {
      _idle = Timer(const Duration(milliseconds: 2700), () {
        if (widget.starting && ModalRoute.isCurrentOf(context) != false) {
          _play(_Pet.mouse);
        } else {
          _scheduleIdle();
        }
      });
      return;
    }
    _idle = Timer(const Duration(milliseconds: 4700), () {
      _animate(null);
      _idle = Timer(const Duration(milliseconds: 4700), () {
        _play(_Pet.values[_round++ % _Pet.values.length]);
      });
    });
  }

  void _play(_Pet pet) {
    if (!_enabled || !_visible) return;
    _animate(pet);
    _scheduleIdle();
  }

  void _animate(_Pet? leader) {
    _leader = leader;
    _motion.duration = Duration(milliseconds: leader == null ? 380 : 2160);
    _motion.forward(from: 0);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _idle?.cancel();
    _motion.dispose();
    for (final shader in _shaders ?? const <ui.FragmentShader>[]) {
      shader.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final unit = math.min(widget.size, constraints.maxWidth / _sceneWidth);
        return SizedBox(
          width: unit * _sceneWidth,
          height: unit,
          child: RepaintBoundary(
            child: MouseRegion(
              cursor: _enabled ? SystemMouseCursors.click : MouseCursor.defer,
              onHover: _enabled
                  ? (event) => setState(() {
                      _look =
                          event.localPosition / unit -
                          const Offset(_sceneWidth / 2, .5);
                    })
                  : null,
              onExit: (_) => setState(() => _look = Offset.zero),
              child: TweenAnimationBuilder<Offset>(
                tween: Tween(end: _look),
                duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                curve: Curves.easeOut,
                builder: (context, look, child) => AnimatedBuilder(
                  animation: _motion,
                  child: child,
                  builder: (context, child) => CustomPaint(
                    painter: _shaders == null
                        ? null
                        : _PetsPainter(_shaders!, look, _leader, _motion.value),
                    child: child,
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final pet in _Pet.values)
                      Expanded(
                        child: Semantics(
                          label: pet.label,
                          button: _enabled,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: _enabled ? () => _play(pet) : null,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _PetsPainter extends CustomPainter {
  const _PetsPainter(this.shaders, this.look, this.leader, this.progress);
  final List<ui.FragmentShader> shaders;
  final Offset look;
  final _Pet? leader;
  final double progress;

  @override
  void paint(Canvas canvas, Size size) {
    final unit = size.height;
    final rally = leader?.rally;
    // Three flights of 600 ms, with 180 ms to wind up and settle.
    final time = 3.6 * progress - .3;
    final flight = time.floor().clamp(0, 2);
    final t = (time - flight).clamp(0.0, 1.0);
    final weight = (math.min(progress, 1 - progress) * 12).clamp(0.0, 1.0);
    Offset? ball;
    if (rally != null && weight > 0) {
      final start = rally[flight].contactX;
      final dx = rally[flight + 1].contactX - start;
      final height = .28 + .24 * dx.abs();
      ball = Offset(start + dx * t, .64 - height * 4 * t * (1 - t));
    }

    for (final pet in _Pet.values) {
      final side = pet.scale * unit;
      var yaw = (.5 - pet.x / _sceneWidth) * 1.05 + look.dx * .40;
      var pitch = .09 + look.dy * .36;
      var hop = 0.0;
      var tilt = pet == _Pet.mouse ? .12 : .035;
      var blink = 0.0;
      if (ball != null) {
        yaw += ((ball.dx - pet.x).clamp(-1.0, 1.0) * .61 - yaw) * weight;
        pitch += ((ball.dy - .42) * .66 - pitch) * weight;
        // Each pet springs up just before its catch and lands afterwards.
        final beat = pet == leader && time > 1.5 ? 3 : rally!.indexOf(pet);
        final phase = ((time - beat) / .43).clamp(-1.0, 1.0);
        hop = (1 - phase * phase) * weight;
        tilt += pet.pawSide * hop * .21;
      } else if (leader == null && progress > 0 && progress < 1) {
        final phase = (progress * 1.5 - pet.index * .25).clamp(0.0, 1.0);
        blink = math.pow(math.sin(math.pi * phase), 2).toDouble();
      }
      final shader = shaders[pet.index]
        ..setFloat(0, side)
        ..setFloat(1, side)
        ..setFloat(2, yaw)
        ..setFloat(3, pitch)
        ..setFloat(4, blink)
        ..setFloat(5, hop)
        ..setFloat(6, tilt)
        ..setFloat(7, pet.index.toDouble())
        ..setFloat(8, hop * pet.pawSide);
      canvas.save();
      canvas.translate(unit * pet.x - side / 2, (unit - side) * .94);
      canvas.drawRect(
        Rect.fromLTWH(0, 0, side, side),
        Paint()..shader = shader,
      );
      canvas.restore();
    }
    if (ball != null) {
      final center = ball * unit;
      final radius = .079 * unit * weight;
      const surface = RadialGradient(
        center: Alignment(-.38, -.46),
        radius: .79,
        colors: [Color(0xfffffbd1), Color(0xffffcb38), Color(0xffd85509)],
        stops: [0, .4, 1],
      );
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..shader = surface.createShader(
            Rect.fromCircle(center: center, radius: radius),
          ),
      );
    }
  }

  @override
  bool shouldRepaint(_PetsPainter old) =>
      old.look != look || old.leader != leader || old.progress != progress;
}
