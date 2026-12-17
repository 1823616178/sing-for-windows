part of '../workbench_shell.dart';

class _DesktopNavRail extends StatelessWidget {
  const _DesktopNavRail({
    required this.currentPage,
    required this.collapsed,
    this.hasAppUpdate = false,
    required this.onSelectPage,
    required this.onToggleCollapse,
  });

  final NavPage currentPage;
  final bool collapsed;
  final bool hasAppUpdate;
  final ValueChanged<NavPage> onSelectPage;
  final OrbitCallback onToggleCollapse;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return Container(
      width: 52,
      decoration: BoxDecoration(
        color: t.surfaceRail,
        border: Border(right: BorderSide(color: t.border)),
      ),
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        children: [
          _RailItem(
            tooltip: '概览',
            icon: LucideIcons.layoutGrid,
            selected: currentPage == NavPage.overview,
            onTap: () => onSelectPage(NavPage.overview),
          ),
          const SizedBox(height: 4),
          _RailItem(
            tooltip: '节点',
            icon: LucideIcons.network,
            selected: currentPage == NavPage.nodes,
            onTap: () => onSelectPage(NavPage.nodes),
          ),
          const SizedBox(height: 4),
          _RailItem(
            tooltip: '配置',
            icon: LucideIcons.fileText,
            selected: currentPage == NavPage.profiles,
            onTap: () => onSelectPage(NavPage.profiles),
          ),
          const SizedBox(height: 4),
          _RailItem(
            tooltip: '日志',
            icon: LucideIcons.terminal,
            selected: currentPage == NavPage.logs,
            onTap: () => onSelectPage(NavPage.logs),
          ),
          const Spacer(),
          _RailItem(
            tooltip: collapsed ? '展开节点侧栏' : '收起节点侧栏',
            icon: collapsed
                ? LucideIcons.panelLeftOpen
                : LucideIcons.panelLeftClose,
            selected: false,
            onTap: onToggleCollapse,
          ),
          const SizedBox(height: 4),
          _RailItem(
            tooltip: '设置',
            icon: LucideIcons.slidersHorizontal,
            selected: currentPage == NavPage.settings,
            showBadge: hasAppUpdate,
            onTap: () => onSelectPage(NavPage.settings),
          ),
        ],
      ),
    );
  }
}

class _RailItem extends StatefulWidget {
  const _RailItem({
    required this.tooltip,
    required this.icon,
    required this.selected,
    this.showBadge = false,
    required this.onTap,
  });

  final String tooltip;
  final IconData icon;
  final bool selected;
  final bool showBadge;
  final OrbitCallback onTap;

  @override
  State<_RailItem> createState() => _RailItemState();
}

class _RailItemState extends State<_RailItem> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) =>
      OrbitAction(builder: (run, busy) => _content(context, run, busy));

  Widget _content(BuildContext context, OrbitRun run, bool busy) {
    final t = context.orbit;
    return Semantics(
      button: true,
      selected: widget.selected,
      label: widget.tooltip,
      child: Tooltip(
        message: widget.tooltip,
        child: SizedBox(
          width: 52,
          height: 36,
          child: Stack(
            alignment: Alignment.center,
            children: [
              if (widget.selected)
                Positioned(
                  left: 0,
                  child: Container(
                    width: 2.5,
                    height: 20,
                    decoration: BoxDecoration(
                      color: t.accentPrimary,
                      borderRadius: const BorderRadius.horizontal(
                        right: Radius.circular(2),
                      ),
                      boxShadow: [
                        BoxShadow(color: t.accentPrimaryRing, blurRadius: 6),
                      ],
                    ),
                  ),
                ),
              FocusableActionDetector(
                onShowHoverHighlight: (v) => setState(() => _hovered = v),
                onShowFocusHighlight: (v) => setState(() => _focused = v),
                actions: <Type, Action<Intent>>{
                  ActivateIntent: CallbackAction<ActivateIntent>(
                    onInvoke: (_) {
                      run(widget.onTap);
                      return null;
                    },
                  ),
                },
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    onTap: () => run(widget.onTap),
                    child: AnimatedContainer(
                      duration: OrbitMotion.durationOf(
                        context,
                        OrbitMotion.fast,
                      ),
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        color: widget.selected
                            ? t.accentPrimarySoft
                            : (_hovered ? t.surface2 : Colors.transparent),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: _focused
                              ? t.accentPrimary
                              : widget.selected
                              ? t.accentPrimaryRing
                              : (_hovered
                                    ? t.borderControl
                                    : Colors.transparent),
                        ),
                      ),
                      alignment: Alignment.center,
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Icon(
                            widget.icon,
                            size: 19,
                            color: widget.selected
                                ? t.accentPrimaryHover
                                : (_hovered ? t.textPrimary : t.textSecondary),
                          ),
                          if (widget.showBadge)
                            Positioned(
                              right: -2,
                              top: -2,
                              child: Container(
                                width: 7,
                                height: 7,
                                decoration: BoxDecoration(
                                  color: t.accentPrimary,
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: t.surfaceRail,
                                    width: 1,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
