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

  Widget _buildNavItem(
    BuildContext context, {
    required NavPage page,
    required String label,
    required IconData icon,
  }) {
    final t = context.orbit;
    final active = page == currentPage;
    return Expanded(
      flex: 10,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 5),
        child: OrbitInkWell(
          onTap: () => onSelectPage(page),
          mouseCursor: SystemMouseCursors.click,
          borderRadius: BorderRadius.circular(6),
          child: Container(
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
                Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Icon(
                      icon,
                      size: 17.5,
                      color: active ? t.accentPrimaryHover : t.textSecondary,
                    ),
                    if (page == NavPage.settings && hasAppUpdate)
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
                const SizedBox(height: 2),
                Text(
                  label,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    color: active ? t.accentPrimaryHover : t.textSecondary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCenterPowerButton(BuildContext context) {
    final t = context.orbit;
    final connected = phase == ConnectionPhase.connected;
    final busy = starting || phase == ConnectionPhase.disconnecting;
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
          enabled: !powerDisabled,
          label: powerLabel,
          child: Tooltip(
            message: powerLabel,
            child: OrbitInkWell(
              key: const Key('compact-bottom-power-btn'),
              onTap: powerDisabled ? null : onPower,
              mouseCursor: powerDisabled
                  ? SystemMouseCursors.basic
                  : SystemMouseCursors.click,
              borderRadius: BorderRadius.circular(14),
              child: AnimatedContainer(
                duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
                curve: OrbitMotion.out,
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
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
                        if (busy)
                          SizedBox(
                            width: 17,
                            height: 17,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: fgColor,
                            ),
                          )
                        else
                          Icon(
                            LucideIcons.power,
                            size: 18,
                            color: fgColor,
                          ),
                        const SizedBox(height: 1.5),
                        Text(
                          _shortPowerLabel(),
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
                      ],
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
                _buildNavItem(
                  context,
                  page: NavPage.overview,
                  label: '概览',
                  icon: LucideIcons.layoutGrid,
                ),
                _buildNavItem(
                  context,
                  page: NavPage.nodes,
                  label: '节点',
                  icon: LucideIcons.network,
                ),
                _buildCenterPowerButton(context),
                _buildNavItem(
                  context,
                  page: NavPage.profiles,
                  label: '配置',
                  icon: LucideIcons.fileText,
                ),
                _buildNavItem(
                  context,
                  page: NavPage.settings,
                  label: '设置',
                  icon: LucideIcons.slidersHorizontal,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
