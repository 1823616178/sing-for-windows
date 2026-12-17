import 'dart:async';

import 'package:flutter/material.dart';

import '../theme/orbit_theme.dart';

typedef OrbitCallback = FutureOr<void> Function();
typedef OrbitValueCallback<T> = FutureOr<void> Function(T value);
typedef OrbitRun = void Function(OrbitCallback action);

/// All activation paths (including keyboard shortcuts) share this latch.
/// Keep it across parent rebuilds, even if the callback temporarily becomes null.
class OrbitAction extends StatefulWidget {
  const OrbitAction({
    super.key,
    required this.builder,
    this.color,
    this.round = false,
    this.loading = false,
    this.inline = false,
  });

  final Widget Function(OrbitRun run, bool busy) builder;
  final Color? color;
  final bool round;
  final bool loading;
  final bool inline;

  @override
  State<OrbitAction> createState() => _OrbitActionState();
}

class _OrbitActionState extends State<OrbitAction> {
  bool _running = false;
  Timer? _minimum;

  void _run(OrbitCallback action) async {
    if (!mounted || _running || _minimum != null || widget.loading) return;
    setState(() => _running = true);
    // Start immediately. Only the release is delayed for fast actions.
    _minimum = Timer(const Duration(milliseconds: 260), () {
      _minimum = null;
      if (!_running && mounted) setState(() {});
    });
    try {
      await Future<void>.sync(action);
    } catch (error, stack) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'Chengliu',
          context: ErrorDescription('while handling a button press'),
        ),
      );
    } finally {
      _running = false;
      if (mounted && _minimum == null) setState(() {});
    }
  }

  @override
  void dispose() {
    _minimum?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final busy = _running || _minimum != null || widget.loading;
    // A modal may await input for a long time. Don't animate underneath it.
    final visible = busy && ModalRoute.isCurrentOf(context) != false;
    final color = widget.color ?? context.orbit.accentPrimary;
    return Semantics(
      liveRegion: visible,
      value: visible ? '正在处理' : null,
      child: MouseRegion(
        cursor: busy ? SystemMouseCursors.progress : MouseCursor.defer,
        child: Stack(
          fit: StackFit.passthrough,
          children: [
            widget.builder(_run, busy),
            if (visible)
              Positioned.fill(
                // Consume a second tap even inside a tappable profile row.
                child: MouseRegion(
                  cursor: SystemMouseCursors.progress,
                  child: GestureDetector(
                    excludeFromSemantics: true,
                    behavior: HitTestBehavior.opaque,
                    onTap: () {},
                    child: widget.inline
                        ? null
                        : OrbitLoadingIndicator(
                            color: color,
                            round: widget.round,
                          ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Paint over the control so neither label width nor surrounding layout changes.
class OrbitLoadingIndicator extends StatelessWidget {
  const OrbitLoadingIndicator({
    super.key,
    required this.color,
    this.round = false,
  });
  final Color color;
  final bool round;

  @override
  Widget build(BuildContext context) {
    final reduced = OrbitMotion.reduced(context);
    if (round) {
      return Center(
        child: SizedBox.square(
          dimension: 21,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: color,
            value: reduced ? .75 : null,
          ),
        ),
      );
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(5),
      child: ColoredBox(
        color: color.withValues(alpha: .07),
        child: Align(
          alignment: Alignment.bottomCenter,
          child: LinearProgressIndicator(
            minHeight: 2.5,
            color: color,
            backgroundColor: color.withValues(alpha: .16),
            value: reduced ? .65 : null,
          ),
        ),
      ),
    );
  }
}

class OrbitIconButton extends StatelessWidget {
  const OrbitIconButton({
    super.key,
    required this.icon,
    required this.onPressed,
    this.tooltip,
    this.constraints,
    this.padding,
  });
  final Widget icon;
  final OrbitCallback? onPressed;
  final String? tooltip;
  final BoxConstraints? constraints;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) => OrbitAction(
    round: true,
    builder: (run, busy) => IconButton(
      tooltip: tooltip,
      constraints: constraints,
      padding: padding,
      icon: AnimatedOpacity(
        opacity: busy ? .35 : 1,
        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
        child: icon,
      ),
      onPressed: busy || onPressed == null ? null : () => run(onPressed!),
    ),
  );
}

class OrbitInkWell extends StatelessWidget {
  const OrbitInkWell({
    super.key,
    required this.onTap,
    required this.child,
    this.borderRadius,
    this.mouseCursor,
    this.hoverColor,
  });
  final OrbitCallback? onTap;
  final Widget child;
  final BorderRadius? borderRadius;
  final MouseCursor? mouseCursor;
  final Color? hoverColor;

  @override
  Widget build(BuildContext context) => OrbitAction(
    builder: (run, busy) => InkWell(
      onTap: busy || onTap == null ? null : () => run(onTap!),
      mouseCursor: busy ? SystemMouseCursors.progress : mouseCursor,
      hoverColor: hoverColor,
      borderRadius: borderRadius,
      child: child,
    ),
  );
}
