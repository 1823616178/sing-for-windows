part of '../workbench_shell.dart';

class _TitleBar extends StatelessWidget {
  const _TitleBar({
    required this.compact,
    required this.snap,
    required this.page,
    required this.statusColor,
    required this.enableWindowChrome,
    required this.onOpenDrawer,
    required this.onTapTab,
    required this.onImport,
    this.onCloseWindow,
  });

  final bool compact;
  final AppSnapshot snap;
  final NavPage page;
  final Color statusColor;
  final bool enableWindowChrome;
  final VoidCallback onOpenDrawer;
  final VoidCallback onTapTab;
  final VoidCallback onImport;
  final VoidCallback? onCloseWindow;

  String _pageLabel(NavPage p) => switch (p) {
    NavPage.overview => '澄流',
    NavPage.nodes => '节点',
    NavPage.profiles => '配置',
    NavPage.logs => '日志',
    NavPage.settings => '设置',
  };

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final activeProfile = snap.activeProfile;
    final height = compact ? 44.0 : 36.0;

    final row = Row(
      children: [
        if (compact)
          IconButton(
            tooltip: '打开节点列表',
            onPressed: onOpenDrawer,
            icon: Icon(LucideIcons.menu, size: 18, color: t.textSecondary),
            constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
          ),
        Padding(
          padding: EdgeInsets.symmetric(horizontal: compact ? 6 : 12),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Image.asset(
                'assets/chengliu.png',
                width: compact ? 22 : 24,
                height: compact ? 22 : 24,
                filterQuality: FilterQuality.medium,
                excludeFromSemantics: true,
              ),
              const SizedBox(width: 8),
              Text(
                compact ? _pageLabel(page) : '澄流',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.3,
                  color: t.textPrimary,
                ),
              ),
            ],
          ),
        ),
        if (!compact && snap.profiles.isNotEmpty) ...[
          InkWell(
            onTap: onTapTab,
            mouseCursor: SystemMouseCursors.click,
            child: Container(
              height: height,
              padding: const EdgeInsets.symmetric(horizontal: 15),
              decoration: BoxDecoration(
                color: t.surface1,
                border: Border(
                  top: BorderSide(color: t.accentPrimary, width: 2),
                  left: BorderSide(color: t.border),
                  right: BorderSide(color: t.border),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(LucideIcons.route, size: 14, color: t.accentPrimary),
                  const SizedBox(width: 8),
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: MediaQuery.sizeOf(context).width * .42,
                    ),
                    child: Text(
                      activeProfile?.name ?? '未选择配置',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, color: t.textPrimary),
                    ),
                  ),
                  const SizedBox(width: 8),
                  OrbitStatusDot(color: statusColor, size: 7),
                ],
              ),
            ),
          ),
          IconButton(
            tooltip: '添加配置',
            onPressed: onImport,
            icon: Icon(LucideIcons.plus, size: 16, color: t.textSecondary),
            constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
          ),
        ] else if (!compact) ...[
          Container(
            margin: const EdgeInsets.only(left: 4),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: t.surface1,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: t.borderSubtle),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                OrbitStatusDot(color: statusColor, size: 6),
                const SizedBox(width: 6),
                Text(
                  snap.core.verified ? '内核已就绪 · 请登录或导入配置' : '首次使用引导',
                  style: TextStyle(fontSize: 11.5, color: t.textMuted),
                ),
              ],
            ),
          ),
        ],
        Expanded(
          child: enableWindowChrome
              ? DragToMoveArea(child: SizedBox(height: height))
              : const SizedBox.shrink(),
        ),
        if (enableWindowChrome) ...[
          _WinCaptionBtn(
            tooltip: '最小化',
            icon: LucideIcons.minus,
            height: height,
            onTap: () => windowManager.minimize(),
          ),
          _WinMaximizeCaptionBtn(height: height),
          _WinCaptionBtn(
            tooltip: '关闭',
            icon: LucideIcons.x,
            height: height,
            isClose: true,
            onTap: () {
              if (onCloseWindow != null) {
                onCloseWindow!();
              } else {
                windowManager.close();
              }
            },
          ),
        ],
      ],
    );

    return Container(
      height: height,
      decoration: BoxDecoration(
        color: t.surfaceChrome,
        border: Border(bottom: BorderSide(color: t.border)),
      ),
      child: Material(type: MaterialType.transparency, child: row),
    );
  }
}

class _WinMaximizeCaptionBtn extends StatefulWidget {
  const _WinMaximizeCaptionBtn({required this.height});

  final double height;

  @override
  State<_WinMaximizeCaptionBtn> createState() => _WinMaximizeCaptionBtnState();
}

class _WinMaximizeCaptionBtnState extends State<_WinMaximizeCaptionBtn> {
  bool _maximized = false;

  Future<void> _toggle() async {
    final isMax = await windowManager.isMaximized();
    if (isMax) {
      await windowManager.unmaximize();
    } else {
      await windowManager.maximize();
    }
    if (mounted) setState(() => _maximized = !isMax);
  }

  @override
  Widget build(BuildContext context) {
    return _WinCaptionBtn(
      tooltip: _maximized ? '还原窗口' : '最大化 / 还原',
      icon: _maximized ? LucideIcons.copy : LucideIcons.square,
      height: widget.height,
      onTap: _toggle,
    );
  }
}

class _WinCaptionBtn extends StatefulWidget {
  const _WinCaptionBtn({
    required this.tooltip,
    required this.icon,
    required this.onTap,
    required this.height,
    this.isClose = false,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;
  final double height;
  final bool isClose;

  @override
  State<_WinCaptionBtn> createState() => _WinCaptionBtnState();
}

class _WinCaptionBtnState extends State<_WinCaptionBtn> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: Container(
            width: 40,
            height: widget.height,
            color: _hovered
                ? (widget.isClose ? t.closeHover : t.surface2)
                : Colors.transparent,
            alignment: Alignment.center,
            child: Icon(
              widget.icon,
              size: 14,
              color: _hovered ? t.textPrimary : t.textSecondary,
            ),
          ),
        ),
      ),
    );
  }
}
