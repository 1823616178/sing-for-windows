part of '../workbench_shell.dart';

class _DesktopStatusBar extends StatelessWidget {
  const _DesktopStatusBar({
    required this.snap,
    required this.statusColor,
    required this.onOpenProfiles,
    required this.onOpenLogs,
    required this.onOpenUpdate,
  });

  final AppSnapshot snap;
  final Color statusColor;
  final OrbitCallback onOpenProfiles;
  final OrbitCallback onOpenLogs;
  final OrbitCallback onOpenUpdate;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final prof = snap.activeProfile;
    final rulesText = prof != null
        ? '分流规则 ${prof.stagedRuleCount} / ${prof.ruleSetCount}'
        : '分流规则 0 / 0';

    return Container(
      height: 26,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: t.surfaceChrome,
        border: Border(top: BorderSide(color: t.border)),
      ),
      child: DefaultTextStyle.merge(
        style: TextStyle(fontSize: 11, color: t.textSecondary, height: 1.2),
        child: Row(
          children: [
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    OrbitStatusDot(
                      color: statusColor,
                      size: 6,
                      glow: snap.phase == ConnectionPhase.connected,
                    ),
                    const SizedBox(width: 6),
                    Text('${snap.phase.label} · ${snap.displayNodeName}'),
                    const SizedBox(width: 12),
                    Text(
                      snap.modeBadgeText,
                      style: TextStyle(
                        color: snap.phase == ConnectionPhase.connected
                            ? t.accentPrimary
                            : t.textMuted,
                      ),
                    ),
                    if (snap.effectiveProxyMode == ProxyMode.localProxy &&
                        snap.phase == ConnectionPhase.connected) ...[
                      const SizedBox(width: 8),
                      Text(
                        snap.systemProxyActive ? '系统代理开' : '系统代理关',
                        style: TextStyle(
                          color: snap.systemProxyActive
                              ? t.accentSecondary
                              : t.textMuted,
                        ),
                      ),
                    ],
                    const SizedBox(width: 14),
                    Text(
                      'sing-box v${snap.core.targetVersion} · ${snap.core.targetArch}',
                      style: TextStyle(color: t.textMuted),
                    ),
                    const SizedBox(width: 10),
                    _StatusAction(
                      icon: LucideIcons.shieldCheck,
                      label: rulesText,
                      onTap: onOpenProfiles,
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 10),
            if (snap.appUpdate.hasUpdate) ...[
              _StatusAction(
                icon: LucideIcons.arrowUpCircle,
                label: '新版本 v${snap.appUpdate.latestVersion ?? ''}',
                onTap: onOpenUpdate,
              ),
              const SizedBox(width: 10),
            ],
            Tooltip(
              message: '为了保护隐私，不会在后台偷偷检测外网，仅在你点击测速时发起测试',
              child: Text(
                snap.reachability.label,
                style: TextStyle(color: t.textMuted),
              ),
            ),
            const SizedBox(width: 10),
            _StatusAction(
              icon: LucideIcons.terminal,
              label: '运行日志',
              onTap: onOpenLogs,
            ),
          ],
        ),
      ),
    );
  }
}

class _StatusAction extends StatefulWidget {
  const _StatusAction({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final OrbitCallback onTap;

  @override
  State<_StatusAction> createState() => _StatusActionState();
}

class _StatusActionState extends State<_StatusAction> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) =>
      OrbitAction(builder: (run, busy) => _content(context, run, busy));

  Widget _content(BuildContext context, OrbitRun run, bool busy) {
    final t = context.orbit;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => run(widget.onTap),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
          decoration: BoxDecoration(
            color: _hovered ? t.surface2 : Colors.transparent,
            borderRadius: BorderRadius.circular(4),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                widget.icon,
                size: 12,
                color: _hovered ? t.accentPrimary : t.textSecondary,
              ),
              const SizedBox(width: 4),
              Text(
                widget.label,
                style: TextStyle(
                  color: _hovered ? t.textPrimary : t.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
