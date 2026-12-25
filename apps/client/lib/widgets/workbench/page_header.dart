part of '../workbench_shell.dart';

class _PageHeader extends StatelessWidget {
  const _PageHeader({
    required this.page,
    required this.snap,
    required this.compact,
    required this.narrow,
    required this.petInset,
    required this.statusColor,
    required this.powerLabel,
    required this.powerDisabled,
    required this.starting,
    required this.playGesture,
    required this.onPower,
    required this.showLogin,
    required this.onLogin,
  });

  final NavPage page;
  final AppSnapshot snap;
  final bool compact;
  final bool narrow;
  final double petInset;
  final Color statusColor;
  final String powerLabel;
  final bool powerDisabled;
  final bool starting;
  final bool playGesture;
  final OrbitCallback onPower;
  final bool showLogin;
  final OrbitCallback onLogin;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final prof = snap.activeProfile;

    final title = switch (page) {
      NavPage.overview => '连接概览',
      NavPage.nodes => '节点选择',
      NavPage.profiles => '配置管理',
      NavPage.logs => '运行日志',
      NavPage.settings => '设置',
    };
    final desc = switch (page) {
      NavPage.overview =>
        prof == null
            ? '尚未选择配置 · ${snap.modeBadgeText}'
            : (compact
                  ? '${prof.name} · ${snap.effectiveProxyMode == ProxyMode.tun ? "全局网卡" : "本地代理 ${snap.effectiveRoutingMode.shortLabel}"} · ${snap.reachability.label}'
                  : (snap.effectiveProxyMode == ProxyMode.localProxy
                        ? '${prof.name} · 本地代理（${snap.effectiveRoutingMode.label}） · 127.0.0.1:${snap.effectiveLocalProxyPort}'
                        : '${prof.name} · 全局网卡（TUN） · 智能分流')),
      NavPage.nodes =>
        prof == null ? '暂未加载可用节点' : '${prof.name} · ${prof.nodeCount} 个可选节点',
      NavPage.profiles => '查看与管理账号自动同步的订阅配置',
      NavPage.logs => '查看运行记录与启动故障排查信息',
      NavPage.settings => '代理方式、界面风格、代理核心、更新与数据管理',
    };

    final pets = CapCat(
      size: narrow
          ? 72
          : compact || MediaQuery.sizeOf(context).height < 800
          ? 58
          : 84,
      connected: snap.phase == ConnectionPhase.connected,
      starting: starting || playGesture,
    );
    final header = Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        if (page == NavPage.overview && !narrow)
          SizedBox(width: petInset, height: SwordCat.height),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 12,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(title, style: OrbitFonts.heading(context, size: 20)),
                  if (page == NavPage.overview)
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        OrbitStatusDot(
                          color: statusColor,
                          size: 6,
                          glow: snap.phase == ConnectionPhase.connected,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          snap.phase.label,
                          style: TextStyle(fontSize: 12.5, color: statusColor),
                        ),
                      ],
                    ),
                ],
              ),
              const SizedBox(height: 3),
              Text(desc, style: TextStyle(fontSize: 12.5, color: t.textMuted)),
            ],
          ),
        ),
        if (page == NavPage.overview && !narrow) pets,
        if (page == NavPage.overview && !compact) ...[
          const SizedBox(width: 12),
          OrbitButton(
            key: ValueKey(snap.phase.isBusyStarting),
            label: powerLabel,
            loading: powerDisabled,
            showProgress: starting,
            icon: LucideIcons.power,
            style: OrbitButtonStyle.primary,
            onPressed: powerDisabled ? null : onPower,
          ),
        ] else if (page == NavPage.profiles &&
            snap.profiles.isNotEmpty &&
            showLogin) ...[
          const SizedBox(width: 12),
          OrbitButton(
            label: '登录账号',
            icon: LucideIcons.userRound,
            style: OrbitButtonStyle.primary,
            onPressed: onLogin,
          ),
        ],
      ],
    );
    if (page != NavPage.overview || !narrow) return header;
    return Column(
      children: [
        Padding(
          padding: EdgeInsets.only(left: petInset),
          child: SizedBox(
            height: SwordCat.height,
            child: Center(child: pets),
          ),
        ),
        header,
      ],
    );
  }
}
