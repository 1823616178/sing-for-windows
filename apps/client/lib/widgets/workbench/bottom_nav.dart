part of '../workbench_shell.dart';

class _CompactBottomNav extends StatelessWidget {
  const _CompactBottomNav({
    required this.currentPage,
    required this.onSelectPage,
    required this.phase,
    required this.powerLabel,
    required this.powerDisabled,
    required this.starting,
    required this.onPower,
    this.hasAppUpdate = false,
  });

  final NavPage currentPage;
  final ValueChanged<NavPage> onSelectPage;
  final ConnectionPhase phase;
  final String powerLabel;
  final bool powerDisabled;
  final bool starting;
  final OrbitCallback onPower;
  final bool hasAppUpdate;

  String _shortPowerLabel() => switch (phase) {
    ConnectionPhase.connected || ConnectionPhase.controlApiLost => '断开',
    ConnectionPhase.preparing ||
    ConnectionPhase.awaitingElevation ||
    ConnectionPhase.starting => '取消',
    ConnectionPhase.disconnecting => '断开中',
    ConnectionPhase.missingCore => '安装',
    ConnectionPhase.missingProfile => '登录',
    ConnectionPhase.profileNeedsReview => '详情',
    ConnectionPhase.failed => '重试',
    ConnectionPhase.recoveryPending => '恢复',
    ConnectionPhase.disconnected => '连接',
  };

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;

    return Container(
      decoration: BoxDecoration(
        color: t.surfaceChrome,
        border: Border(top: BorderSide(color: t.border)),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: SafeArea(
          top: false,
          child: SizedBox(
            height:
                60 +
                (MediaQuery.textScalerOf(context).scale(10.5) - 10.5).clamp(
                      0,
                      60,
                    ) *
                    1.6,
            child: Row(
              children: [
                _BottomNavTab(
                  label: '概览',
                  icon: LucideIcons.layoutGrid,
                  active: currentPage == NavPage.overview,
                  onTap: () => onSelectPage(NavPage.overview),
                ),
                _BottomNavTab(
                  label: '节点',
                  icon: LucideIcons.network,
                  active: currentPage == NavPage.nodes,
                  onTap: () => onSelectPage(NavPage.nodes),
                ),
                _CenterPowerButton(
                  phase: phase,
                  powerLabel: powerLabel,
                  shortLabel: _shortPowerLabel(),
                  disabled: powerDisabled,
                  starting: starting,
                  onPower: onPower,
                ),
                _BottomNavTab(
                  label: '配置',
                  icon: LucideIcons.fileText,
                  active: currentPage == NavPage.profiles,
                  onTap: () => onSelectPage(NavPage.profiles),
                ),
                _BottomNavTab(
                  label: '设置',
                  icon: LucideIcons.slidersHorizontal,
                  active: currentPage == NavPage.settings,
                  showBadge: hasAppUpdate,
                  onTap: () => onSelectPage(NavPage.settings),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _BottomNavTab extends StatefulWidget {
  const _BottomNavTab({
    required this.label,
    required this.icon,
    required this.active,
    required this.onTap,
    this.showBadge = false,
  });

  final String label;
  final IconData icon;
  final bool active;
  final VoidCallback onTap;
  final bool showBadge;

  @override
  State<_BottomNavTab> createState() => _BottomNavTabState();
}

class _BottomNavTabState extends State<_BottomNavTab> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final reduced = OrbitMotion.reduced(context);
    final active = widget.active;
    final dur = OrbitMotion.durationOf(context, OrbitMotion.fast);

    return Expanded(
      flex: 10,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 5),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => setState(() => _pressed = true),
          onTapUp: (_) => setState(() => _pressed = false),
          onTapCancel: () => setState(() => _pressed = false),
          child: AnimatedScale(
            scale: reduced ? 1.0 : (_pressed ? 0.93 : 1.0),
            duration: dur,
            curve: OrbitMotion.out,
            child: OrbitInkWell(
              onTap: () {
                if (Platform.isAndroid || Platform.isIOS) {
                  HapticFeedback.selectionClick();
                }
                widget.onTap();
              },
              mouseCursor: SystemMouseCursors.click,
              borderRadius: BorderRadius.circular(6),
              child: AnimatedContainer(
                duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
                curve: OrbitMotion.out,
                decoration: BoxDecoration(
                  color: active ? t.accentPrimarySoft : Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(
                    color: active ? t.accentPrimaryRing : Colors.transparent,
                  ),
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    AnimatedContainer(
                      duration: OrbitMotion.durationOf(
                        context,
                        OrbitMotion.normal,
                      ),
                      curve: OrbitMotion.out,
                      width: active ? 16 : 0,
                      height: 2,
                      margin: const EdgeInsets.only(bottom: 3),
                      decoration: BoxDecoration(
                        color: active ? t.accentPrimary : Colors.transparent,
                        borderRadius: BorderRadius.circular(1),
                      ),
                    ),
                    AnimatedScale(
                      scale: reduced ? 1.0 : (active ? 1.08 : 1.0),
                      duration: OrbitMotion.durationOf(
                        context,
                        OrbitMotion.normal,
                      ),
                      curve: OrbitMotion.out,
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Icon(
                            widget.icon,
                            size: 17.5,
                            color: active
                                ? t.accentPrimaryHover
                                : t.textSecondary,
                          ),
                          if (widget.showBadge)
                            Positioned(
                              right: -4,
                              top: -2,
                              child: Container(
                                width: 6,
                                height: 6,
                                decoration: BoxDecoration(
                                  color: t.accentPrimary,
                                  shape: BoxShape.circle,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      widget.label,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                        color: active ? t.accentPrimaryHover : t.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CenterPowerButton extends StatefulWidget {
  const _CenterPowerButton({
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
  State<_CenterPowerButton> createState() => _CenterPowerButtonState();
}

class _CenterPowerButtonState extends State<_CenterPowerButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final reduced = OrbitMotion.reduced(context);
    final phase = widget.phase;
    final connected = phase == ConnectionPhase.connected;
    final busy = widget.starting || phase == ConnectionPhase.disconnecting;
    final isWarning =
        phase == ConnectionPhase.controlApiLost ||
        phase == ConnectionPhase.recoveryPending;
    final isError = phase == ConnectionPhase.failed;

    final Color bgColor;
    final Color fgColor;
    final Color borderColor;
    final List<BoxShadow>? shadow;

    if (connected) {
      bgColor = t.accentSecondary;
      fgColor = t.textOnAccent;
      borderColor = t.accentSecondary;
      shadow = [
        BoxShadow(
          color: t.accentSecondary.withValues(alpha: 0.34),
          blurRadius: 12,
          offset: const Offset(0, 2),
        ),
      ];
    } else if (busy) {
      bgColor = phase == ConnectionPhase.disconnecting
          ? t.surface2
          : t.warning.withValues(alpha: 0.16);
      fgColor = phase == ConnectionPhase.disconnecting
          ? t.textMuted
          : t.warning;
      borderColor = phase == ConnectionPhase.disconnecting
          ? t.borderControl
          : t.warning.withValues(alpha: 0.7);
      shadow = null;
    } else if (isError) {
      bgColor = t.error.withValues(alpha: 0.16);
      fgColor = t.error;
      borderColor = t.error.withValues(alpha: 0.7);
      shadow = null;
    } else if (isWarning) {
      bgColor = t.warning.withValues(alpha: 0.16);
      fgColor = t.warning;
      borderColor = t.warning.withValues(alpha: 0.7);
      shadow = null;
    } else {
      bgColor = t.accentPrimary;
      fgColor = t.textOnAccent;
      borderColor = t.accentPrimaryHover.withValues(alpha: 0.5);
      shadow = [
        BoxShadow(
          color: t.accentPrimaryRing,
          blurRadius: 10,
          offset: const Offset(0, 2),
        ),
      ];
    }

    return Expanded(
      flex: 13,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 5),
        child: Semantics(
          button: true,
          enabled: !widget.disabled,
          label: widget.powerLabel,
          child: Tooltip(
            message: widget.powerLabel,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: widget.disabled
                  ? null
                  : (_) => setState(() => _pressed = true),
              onTapUp: widget.disabled
                  ? null
                  : (_) => setState(() => _pressed = false),
              onTapCancel: () => setState(() => _pressed = false),
              child: AnimatedScale(
                scale: reduced ? 1.0 : (_pressed ? 0.91 : 1.0),
                duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                curve: OrbitMotion.out,
                child: OrbitInkWell(
                  key: const Key('compact-bottom-power-btn'),
                  onTap: widget.disabled
                      ? null
                      : () {
                          if (Platform.isAndroid || Platform.isIOS) {
                            HapticFeedback.mediumImpact();
                          }
                          widget.onPower();
                        },
                  mouseCursor: widget.disabled
                      ? SystemMouseCursors.basic
                      : SystemMouseCursors.click,
                  borderRadius: BorderRadius.circular(14),
                  child: AnimatedContainer(
                    duration: OrbitMotion.durationOf(
                      context,
                      OrbitMotion.normal,
                    ),
                    curve: OrbitMotion.out,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: bgColor,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: borderColor),
                      boxShadow: shadow,
                    ),
                    child: Center(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            AnimatedSwitcher(
                              duration: OrbitMotion.durationOf(
                                context,
                                OrbitMotion.fast,
                              ),
                              switchInCurve: OrbitMotion.out,
                              transitionBuilder: (child, anim) =>
                                  ScaleTransition(
                                    scale: Tween<double>(
                                      begin: 0.78,
                                      end: 1.0,
                                    ).animate(anim),
                                    child: FadeTransition(
                                      opacity: anim,
                                      child: child,
                                    ),
                                  ),
                              child: busy
                                  ? SizedBox(
                                      key: const ValueKey('busy'),
                                      width: 17,
                                      height: 17,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: fgColor,
                                      ),
                                    )
                                  : Icon(
                                      LucideIcons.power,
                                      key: ValueKey(phase),
                                      size: 18,
                                      color: fgColor,
                                    ),
                            ),
                            const SizedBox(height: 1.5),
                            AnimatedSwitcher(
                              duration: OrbitMotion.durationOf(
                                context,
                                OrbitMotion.fast,
                              ),
                              child: Text(
                                widget.shortLabel,
                                key: ValueKey(widget.shortLabel),
                                maxLines: 1,
                                softWrap: false,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: 0.2,
                                  color: fgColor,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
