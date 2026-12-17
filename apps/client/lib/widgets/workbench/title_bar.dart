part of '../workbench_shell.dart';

class _TitleBar extends StatelessWidget {
  const _TitleBar({
    required this.compact,
    required this.snap,
    required this.page,
    required this.statusColor,
    required this.enableWindowChrome,
    required this.showPortalAccount,
    this.portalUser,
    this.portalDisplayName,
    required this.portalBusy,
    this.onPortalLogout,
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
  final bool showPortalAccount;
  final String? portalUser;
  final String? portalDisplayName;
  final bool portalBusy;
  final OrbitCallback? onPortalLogout;
  final OrbitCallback onOpenDrawer;
  final OrbitCallback onTapTab;
  final OrbitCallback onImport;
  final OrbitCallback? onCloseWindow;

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
        Expanded(
          child: Row(
            children: [
              if (compact)
                OrbitIconButton(
                  tooltip: '打开节点列表',
                  onPressed: onOpenDrawer,
                  icon: Icon(
                    LucideIcons.menu,
                    size: 18,
                    color: t.textSecondary,
                  ),
                  constraints: const BoxConstraints(
                    minWidth: 40,
                    minHeight: 40,
                  ),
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
                Flexible(
                  child: OrbitInkWell(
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
                          Icon(
                            LucideIcons.route,
                            size: 14,
                            color: t.accentPrimary,
                          ),
                          const SizedBox(width: 8),
                          Flexible(
                            child: ConstrainedBox(
                              constraints: BoxConstraints(
                                maxWidth:
                                    MediaQuery.sizeOf(context).width * .32,
                              ),
                              child: Text(
                                activeProfile?.name ?? '未选择配置',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: t.textPrimary,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          OrbitStatusDot(color: statusColor, size: 7),
                        ],
                      ),
                    ),
                  ),
                ),
                OrbitIconButton(
                  tooltip: '添加配置',
                  onPressed: onImport,
                  icon: Icon(
                    LucideIcons.plus,
                    size: 16,
                    color: t.textSecondary,
                  ),
                  constraints: const BoxConstraints(
                    minWidth: 34,
                    minHeight: 34,
                  ),
                ),
              ] else if (!compact) ...[
                Flexible(
                  child: Container(
                    margin: const EdgeInsets.only(left: 4),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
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
                        Flexible(
                          child: Text(
                            snap.core.verified
                                ? '内核已就绪 · 请登录或导入配置'
                                : '首次使用引导',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: t.textMuted,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        if (showPortalAccount) ...[
          const SizedBox(width: 6),
          _TitleBarAccount(
            compact: compact,
            userName: portalUser,
            displayName: portalDisplayName,
            busy: portalBusy,
            onLogout: onPortalLogout,
          ),
          if (enableWindowChrome)
            Container(
              width: 1,
              height: 16,
              margin: const EdgeInsets.only(left: 6, right: 2),
              color: t.borderSubtle,
            )
          else
            const SizedBox(width: 8),
        ],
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
            onTap: onCloseWindow ?? windowManager.close,
          ),
        ],
      ],
    );

    final content = enableWindowChrome
        ? Stack(
            children: [
              const Positioned.fill(
                child: DragToMoveArea(child: SizedBox.expand()),
              ),
              row,
            ],
          )
        : row;

    return Container(
      height: height,
      decoration: BoxDecoration(
        color: t.surfaceChrome,
        border: Border(bottom: BorderSide(color: t.border)),
      ),
      child: Material(type: MaterialType.transparency, child: content),
    );
  }
}

class _TitleBarAccount extends StatelessWidget {
  const _TitleBarAccount({
    required this.compact,
    required this.userName,
    required this.displayName,
    required this.busy,
    required this.onLogout,
  });

  final bool compact;
  final String? userName;
  final String? displayName;
  final bool busy;
  final OrbitCallback? onLogout;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final hasUser = userName != null && userName!.isNotEmpty;
    final tooltip = hasUser
        ? (displayName != null &&
                  displayName!.isNotEmpty &&
                  displayName != userName
              ? '当前登录：$displayName（$userName）'
              : '当前登录：$userName')
        : '';

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (hasUser) ...[
          Tooltip(
            message: tooltip,
            child: Container(
              constraints: const BoxConstraints(minHeight: 24),
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: t.surface1,
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: t.borderSubtle),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    LucideIcons.userRound,
                    size: 12.5,
                    color: t.accentPrimary,
                  ),
                  const SizedBox(width: 5),
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: compact ? 68 : 136),
                    child: Text(
                      userName!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        height: 1.15,
                        fontWeight: FontWeight.w500,
                        color: t.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 5),
        ],
        _TitleBarLogoutBtn(
          enabled: !busy && onLogout != null,
          onTap: onLogout,
        ),
      ],
    );
  }
}

class _TitleBarLogoutBtn extends StatefulWidget {
  const _TitleBarLogoutBtn({required this.enabled, required this.onTap});

  final bool enabled;
  final OrbitCallback? onTap;

  @override
  State<_TitleBarLogoutBtn> createState() => _TitleBarLogoutBtnState();
}

class _TitleBarLogoutBtnState extends State<_TitleBarLogoutBtn> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) => OrbitAction(
    builder: (run, busy) => _content(context, run, busy),
  );

  Widget _content(BuildContext context, OrbitRun run, bool busy) {
    final t = context.orbit;
    final enabled = widget.enabled;
    final fg = !enabled
        ? t.textDisabled
        : (_hovered ? t.error : t.textSecondary);
    final bg = !enabled
        ? Colors.transparent
        : (_hovered ? t.error.withValues(alpha: 0.12) : Colors.transparent);
    final border = !enabled
        ? t.borderSubtle
        : (_focused
              ? t.error
              : (_hovered
                    ? t.error.withValues(alpha: 0.45)
                    : t.borderSubtle));

    return Tooltip(
      message: '退出登录',
      child: Semantics(
        button: true,
        enabled: enabled,
        label: '退出登录',
        child: FocusableActionDetector(
          enabled: enabled,
          onShowHoverHighlight: (v) => setState(() => _hovered = v),
          onShowFocusHighlight: (v) => setState(() => _focused = v),
          actions: enabled
              ? <Type, Action<Intent>>{
                  ActivateIntent: CallbackAction<ActivateIntent>(
                    onInvoke: (_) {
                      if (widget.onTap != null) run(widget.onTap!);
                      return null;
                    },
                  ),
                  ButtonActivateIntent: CallbackAction<ButtonActivateIntent>(
                    onInvoke: (_) {
                      if (widget.onTap != null) run(widget.onTap!);
                      return null;
                    },
                  ),
                }
              : const <Type, Action<Intent>>{},
          child: MouseRegion(
            cursor: enabled
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: enabled && !busy ? () => run(widget.onTap!) : null,
              child: AnimatedContainer(
                duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                curve: OrbitMotion.out,
                constraints: const BoxConstraints(minHeight: 24),
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: bg,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: border),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(LucideIcons.logOut, size: 12.5, color: fg),
                    const SizedBox(width: 4),
                    Text(
                      '退出登录',
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 11.5,
                        height: 1.15,
                        fontWeight: FontWeight.w500,
                        color: fg,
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
  final OrbitCallback onTap;
  final double height;
  final bool isClose;

  @override
  State<_WinCaptionBtn> createState() => _WinCaptionBtnState();
}

class _WinCaptionBtnState extends State<_WinCaptionBtn> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) => OrbitAction(
    round: true,
    builder: (run, busy) => _content(context, run, busy),
  );

  Widget _content(BuildContext context, OrbitRun run, bool busy) {
    final t = context.orbit;
    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => run(widget.onTap),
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
