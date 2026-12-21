part of '../workbench_shell.dart';

class _CompactBottomNav extends StatelessWidget {
  const _CompactBottomNav({
    required this.currentPage,
    required this.onSelectPage,
    this.hasAppUpdate = false,
  });

  final NavPage currentPage;
  final ValueChanged<NavPage> onSelectPage;
  final bool hasAppUpdate;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final items = const [
      (NavPage.overview, '概览', LucideIcons.layoutGrid),
      (NavPage.nodes, '节点', LucideIcons.network),
      (NavPage.profiles, '配置', LucideIcons.fileText),
      (NavPage.logs, '日志', LucideIcons.terminal),
      (NavPage.settings, '设置', LucideIcons.slidersHorizontal),
    ];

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
              54 +
              (MediaQuery.textScalerOf(context).scale(10.5) - 10.5).clamp(
                    0,
                    60,
                  ) *
                  1.6,
          child: Row(
            children: items.map((item) {
              final (page, label, icon) = item;
              final active = page == currentPage;
              return Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 4,
                  ),
                  child: OrbitInkWell(
                    onTap: () => onSelectPage(page),
                    mouseCursor: SystemMouseCursors.click,
                    borderRadius: BorderRadius.circular(5),
                    child: Container(
                      decoration: BoxDecoration(
                        color: active
                            ? t.accentPrimarySoft
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(5),
                        border: Border.all(
                          color: active
                              ? t.accentPrimaryRing
                              : Colors.transparent,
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
                                color: active
                                    ? t.accentPrimaryHover
                                    : t.textSecondary,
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
                            style: TextStyle(
                              fontSize: 10.5,
                              color: active
                                  ? t.accentPrimaryHover
                                  : t.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            }).toList(),
          ),
        ),
      ),
      ),
    );
  }
}
