part of '../workbench_shell.dart';

class _TitleBar extends StatelessWidget {
  const _TitleBar({
    required this.compact,
    required this.page,
    required this.enableWindowChrome,
    required this.showPortalAccount,
    this.portalUser,
    this.portalDisplayName,
    required this.portalBusy,
    this.announcementCount = 0,
    this.unreadAnnouncementCount = 0,
    this.onOpenAnnouncements,
    this.onPortalLogout,
    required this.onOpenDrawer,
    this.onOpenLogs,
    this.onCloseWindow,
  });

  final bool compact;
  final NavPage page;
  final bool enableWindowChrome;
  final bool showPortalAccount;
  final String? portalUser;
  final String? portalDisplayName;
  final bool portalBusy;
  final int announcementCount;
  final int unreadAnnouncementCount;
  final OrbitCallback? onOpenAnnouncements;
  final OrbitCallback? onPortalLogout;
  final OrbitCallback? onOpenDrawer;
  final OrbitCallback? onOpenLogs;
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
    final height = compact ? 44.0 : 36.0;

    final row = Row(
      children: [
        Expanded(
          child: Row(
            children: [
              if (compact && onOpenDrawer != null)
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
              Flexible(
                child: Padding(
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
                      Flexible(
                        child: Text(
                          compact ? _pageLabel(page) : '澄流',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.3,
                            color: t.textPrimary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        if (compact && onOpenLogs != null) ...[
          OrbitIconButton(
            tooltip: '运行日志',
            onPressed: onOpenLogs,
            padding: EdgeInsets.zero,
            icon: Icon(
              LucideIcons.terminal,
              size: 16.5,
              color: page == NavPage.logs
                  ? t.accentPrimaryHover
                  : t.textSecondary,
            ),
            constraints: const BoxConstraints(
              minWidth: 32,
              minHeight: 32,
            ),
          ),
          if (!showPortalAccount && !enableWindowChrome)
            const SizedBox(width: 6),
        ],
        if (showPortalAccount) ...[
          if (announcementCount > 0 &&
              (!compact || unreadAnnouncementCount > 0) &&
              onOpenAnnouncements != null) ...[
            const SizedBox(width: 4),
            _TitleBarAnnouncementBtn(
              unreadCount: unreadAnnouncementCount,
              onTap: onOpenAnnouncements!,
            ),
          ],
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

class _TitleBarAnnouncementBtn extends StatelessWidget {
  const _TitleBarAnnouncementBtn({
    required this.unreadCount,
    required this.onTap,
  });

  final int unreadCount;
  final OrbitCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final hasUnread = unreadCount > 0;
    return Tooltip(
      message: hasUnread ? '系统公告（$unreadCount 条未读）' : '系统公告',
      child: OrbitInkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(4),
        child: Container(
          constraints: const BoxConstraints(minHeight: 24, minWidth: 26),
          padding: EdgeInsets.symmetric(
            horizontal: hasUnread ? 7 : 6,
            vertical: 2,
          ),
          decoration: BoxDecoration(
            color: hasUnread
                ? t.error.withValues(alpha: 0.14)
                : t.surface1,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(
              color: hasUnread
                  ? t.error.withValues(alpha: 0.45)
                  : t.borderSubtle,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                LucideIcons.megaphone,
                size: 12.5,
                color: hasUnread ? t.error : t.textSecondary,
              ),
              if (hasUnread) ...[
                const SizedBox(width: 4),
                Text(
                  unreadCount > 99 ? '99+' : '$unreadCount',
                  style: TextStyle(
                    fontSize: 10.5,
                    height: 1.1,
                    fontWeight: FontWeight.w700,
                    color: t.error,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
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
