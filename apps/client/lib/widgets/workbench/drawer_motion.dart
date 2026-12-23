part of '../workbench_shell.dart';

/// Slide-in/out overlay node drawer for compact & mobile screens with
/// synchronized scrim fade, interactive drag-to-close, and left-edge swipe-to-open.
class _AnimatedCompactDrawer extends StatefulWidget {
  const _AnimatedCompactDrawer({
    required this.open,
    required this.drawerWidth,
    required this.onOpenChanged,
    required this.child,
  });

  final bool open;
  final double drawerWidth;
  final ValueChanged<bool> onOpenChanged;
  final Widget child;

  @override
  State<_AnimatedCompactDrawer> createState() => _AnimatedCompactDrawerState();
}

class _AnimatedCompactDrawerState extends State<_AnimatedCompactDrawer>
    with SingleTickerProviderStateMixin {
  static const Duration _openDuration = Duration(milliseconds: 260);
  static const Duration _closeDuration = Duration(milliseconds: 210);

  late final AnimationController _ctrl;
  bool _dragging = false;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      value: widget.open ? 1.0 : 0.0,
      duration: _openDuration,
      reverseDuration: _closeDuration,
    );
  }

  @override
  void didUpdateWidget(covariant _AnimatedCompactDrawer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.open != oldWidget.open && !_dragging) {
      _animateTo(widget.open);
    }
  }

  void _animateTo(bool open) {
    if (OrbitMotion.reduced(context)) {
      _ctrl.value = open ? 1.0 : 0.0;
      return;
    }
    if (open) {
      _ctrl.animateTo(1.0, duration: _openDuration, curve: Curves.easeOutCubic);
    } else {
      _ctrl.animateBack(0.0, duration: _closeDuration, curve: Curves.easeInCubic);
    }
  }

  void _onDragStart(DragStartDetails _) {
    _dragging = true;
    _ctrl.stop();
  }

  void _onDragUpdate(DragUpdateDetails details) {
    if (!_dragging) _dragging = true;
    final delta = details.delta.dx / widget.drawerWidth;
    _ctrl.value = (_ctrl.value + delta).clamp(0.0, 1.0);
  }

  void _onDragEnd(DragEndDetails details) {
    _dragging = false;
    final vx = details.primaryVelocity ?? 0.0;
    // Directional hysteresis: pulling an open drawer >= 35% closed closes it;
    // pulling a closed drawer >= 30% open opens it.
    final shouldOpen = vx > 280.0 ||
        (vx >= -280.0 &&
            (widget.open ? _ctrl.value > 0.65 : _ctrl.value >= 0.30));
    _animateTo(shouldOpen);
    if (shouldOpen != widget.open) {
      widget.onOpenChanged(shouldOpen);
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (context, child) {
        final v = _ctrl.value;
        final showPanel = v > 0.0 || widget.open || _dragging;
        const radius = BorderRadius.horizontal(right: Radius.circular(14));
        return Stack(
          children: [
            if (showPanel) ...[
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => widget.onOpenChanged(false),
                  onHorizontalDragStart: _onDragStart,
                  onHorizontalDragUpdate: _onDragUpdate,
                  onHorizontalDragEnd: _onDragEnd,
                  child: ColoredBox(
                    color: Colors.black.withValues(alpha: 0.62 * v),
                  ),
                ),
              ),
              Positioned(
                top: 0,
                bottom: 0,
                left: 0,
                width: widget.drawerWidth,
                child: FractionalTranslation(
                  key: const Key('compact-node-drawer-panel'),
                  translation: Offset(-1.0 + v, 0.0),
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onHorizontalDragStart: _onDragStart,
                    onHorizontalDragUpdate: _onDragUpdate,
                    onHorizontalDragEnd: _onDragEnd,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: radius,
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.48 * v),
                            blurRadius: 24.0 * v,
                            offset: Offset(4.0 * v, 0),
                          ),
                        ],
                      ),
                      child: ClipRRect(
                        borderRadius: radius,
                        child: Material(color: t.surface1, child: child),
                      ),
                    ),
                  ),
                ),
              ),
            ],
            // Keep the left-edge swipe hotspot permanently mounted so an
            // in-progress edge drag continues seamlessly as v transitions 0 -> 1.
            Positioned(
              key: const ValueKey('compact-drawer-edge-handle'),
              top: 48,
              bottom: 68,
              left: 0,
              width: 16,
              child: IgnorePointer(
                ignoring: showPanel && !_dragging,
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onHorizontalDragStart: _onDragStart,
                  onHorizontalDragUpdate: _onDragUpdate,
                  onHorizontalDragEnd: _onDragEnd,
                ),
              ),
            ),
          ],
        );
      },
      child: widget.child,
    );
  }
}

/// Smoothly expands and collapses the desktop node sidebar like a sliding drawer
/// while keeping interactive resize dragging 1:1 with zero animation lag.
class _AnimatedDesktopSidebar extends StatefulWidget {
  const _AnimatedDesktopSidebar({
    required this.visible,
    required this.width,
    required this.child,
  });

  final bool visible;
  final double width;
  final Widget child;

  @override
  State<_AnimatedDesktopSidebar> createState() =>
      _AnimatedDesktopSidebarState();
}

class _AnimatedDesktopSidebarState extends State<_AnimatedDesktopSidebar>
    with SingleTickerProviderStateMixin {
  static const Duration _openDuration = Duration(milliseconds: 220);
  static const Duration _closeDuration = Duration(milliseconds: 180);

  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      value: widget.visible ? 1.0 : 0.0,
      duration: _openDuration,
      reverseDuration: _closeDuration,
    );
  }

  @override
  void didUpdateWidget(covariant _AnimatedDesktopSidebar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible != oldWidget.visible) {
      if (OrbitMotion.reduced(context)) {
        _ctrl.value = widget.visible ? 1.0 : 0.0;
      } else if (widget.visible) {
        _ctrl.animateTo(1.0, duration: _openDuration, curve: Curves.easeOutCubic);
      } else {
        _ctrl.animateBack(
          0.0,
          duration: _closeDuration,
          curve: Curves.easeInCubic,
        );
      }
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (context, child) {
        final v = _ctrl.value;
        if (v <= 0.0 && !widget.visible) {
          return const SizedBox.shrink();
        }
        return ClipRect(
          child: Align(
            alignment: AlignmentDirectional.centerEnd,
            widthFactor: v,
            child: Opacity(
              opacity: (v * 1.15).clamp(0.0, 1.0),
              child: SizedBox(width: widget.width, child: child),
            ),
          ),
        );
      },
      child: widget.child,
    );
  }
}
