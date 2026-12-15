part of '../workbench_shell.dart';

class _DesktopStatusBar extends StatelessWidget {
  const _DesktopStatusBar({
    required this.snap,
    required this.statusColor,
    required this.onOpenProfiles,
    required this.onOpenLogs,
  });

  final AppSnapshot snap;
  final Color statusColor;
  final VoidCallback onOpenProfiles;
  final VoidCallback onOpenLogs;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final prof = snap.activeProfile;
    final rulesText = prof != null
        ? '规则快照 ${prof.stagedRuleCount} / ${prof.ruleSetCount}'
        : '规则快照 0 / 0';

    return Container(
      height: 26,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: t.surfaceChrome,
        border: Border(top: BorderSide(color: t.border)),
      ),
      child: DefaultTextStyle(
        style: TextStyle(fontSize: 11, color: t.textSecondary),
        child: Row(
          children: [
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    OrbitStatusDot(color: statusColor, size: 6),
                    const SizedBox(width: 6),
                    Text('${snap.phase.label} · ${snap.displayNodeName}'),
                    const SizedBox(width: 14),
                    Text(
                      'sing-box v${snap.core.targetVersion} · ${snap.core.targetArch}',
                      style: TextStyle(color: t.textMuted),
                    ),
                    const SizedBox(width: 14),
                    InkWell(
                      onTap: onOpenProfiles,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            LucideIcons.shieldCheck,
                            size: 12,
                            color: t.textSecondary,
                          ),
                          const SizedBox(width: 4),
                          Text(rulesText),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 12),
            Text(snap.reachability.label, style: TextStyle(color: t.textMuted)),
            const SizedBox(width: 14),
            InkWell(
              onTap: onOpenLogs,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(LucideIcons.terminal, size: 12, color: t.textSecondary),
                  const SizedBox(width: 4),
                  const Text('运行日志'),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
