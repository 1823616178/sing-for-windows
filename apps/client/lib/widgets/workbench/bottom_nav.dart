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

  static double heightOf(BuildContext context) =>
      60 +
      (MediaQuery.textScalerOf(context).scale(10.5) - 10.5).clamp(0, 60) * 1.6;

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
            height: heightOf(context),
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
                Expanded(
                  flex: 13,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 3,
                    ),
                    child: ConnectionCatButton(
                      phase: phase,
                      powerLabel: powerLabel,
                      shortLabel: _shortPowerLabel(),
                      disabled: powerDisabled,
                      starting: starting,
                      onPower: onPower,
                    ),
                  ),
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
