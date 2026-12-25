import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:window_manager/window_manager.dart';

import '../models/client_models.dart';
import '../pages/logs_page.dart';
import '../pages/nodes_page.dart';
import '../pages/overview_page.dart';
import '../pages/profiles_page.dart';
import '../pages/settings_page.dart';
import '../state/client_controller.dart';
import '../state/node_probe_controller.dart';
import '../state/portal_controller.dart';
import '../theme/orbit_theme.dart';
import 'cap_cat.dart';
import 'sword_cat.dart';
import 'connection_cat_button.dart';
import 'border_racer.dart';
import 'announcement_widgets.dart';
import 'import_dialogs.dart';
import 'node_delay.dart';
import 'node_title.dart';
import 'orbit_ui.dart';
import 'portal_account.dart';
import 'update_dialog.dart';
import 'welcome_view.dart';

part 'workbench/title_bar.dart';
part 'workbench/navigation.dart';
part 'workbench/node_sidebar.dart';
part 'workbench/drawer_motion.dart';
part 'workbench/page_header.dart';
part 'workbench/status_bar.dart';
part 'workbench/bottom_nav.dart';

class WorkbenchShell extends ConsumerStatefulWidget {
  const WorkbenchShell({
    super.key,
    this.enableWindowChrome = true,
    this.onWindowCloseRequested,
    this.onExitForUpdate,
  });

  final bool enableWindowChrome;
  final OrbitCallback? onWindowCloseRequested;
  final Future<void> Function()? onExitForUpdate;

  @override
  ConsumerState<WorkbenchShell> createState() => _WorkbenchShellState();
}

class _WorkbenchShellState extends ConsumerState<WorkbenchShell> {
  final TextEditingController _searchCtrl = TextEditingController();
  double? _dragWidth;
  bool _resizeHovered = false;
  bool _connecting = false;
  Timer? _proxyBoost;
  final Set<String> _promptedAnnouncements = {};
  bool _announcementPopupOpen = false;

  void _checkAnnouncementPopup(PortalState portalState) {
    if (_announcementPopupOpen || portalState.expired) return;
    for (final item in portalState.announcements) {
      if (!item.popup || item.read || item.isLegacy) continue;
      final token = item.ackToken;
      if (_promptedAnnouncements.contains(token)) continue;
      _promptedAnnouncements.add(token);
      _announcementPopupOpen = true;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        try {
          await showAnnouncementPopupModal(
            context,
            item: item,
            isPublic: false,
            onAcknowledge: () => ref
                .read(portalProvider.notifier)
                .markAnnouncementsRead(ids: [item.id]),
          );
        } finally {
          _announcementPopupOpen = false;
          if (mounted) _checkAnnouncementPopup(ref.read(portalProvider));
        }
      });
      return;
    }
  }

  void _playProxyGesture() {
    _proxyBoost?.cancel();
    setState(() {
      _proxyBoost = Timer(const Duration(milliseconds: 2200), () {
        if (mounted) setState(() => _proxyBoost = null);
      });
    });
  }

  @override
  void dispose() {
    _proxyBoost?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  Color _statusColor(OrbitColorTokens t, ConnectionPhase phase) {
    return switch (phase) {
      ConnectionPhase.connected => t.accentSecondary,
      ConnectionPhase.failed || ConnectionPhase.recoveryPending => t.error,
      ConnectionPhase.controlApiLost ||
      ConnectionPhase.preparing ||
      ConnectionPhase.awaitingElevation ||
      ConnectionPhase.starting ||
      ConnectionPhase.disconnecting => t.warning,
      _ => t.textMuted,
    };
  }

  Future<void> _handlePrimaryPowerAction(
    ClientUiState uiState,
    ClientController ctrl,
  ) async {
    final snap = uiState.snapshot;
    final profile = snap.activeProfile;
    switch (snap.phase) {
      case ConnectionPhase.connected:
      case ConnectionPhase.controlApiLost:
        await ctrl.disconnectActive();
      case ConnectionPhase.preparing:
      case ConnectionPhase.awaitingElevation:
      case ConnectionPhase.starting:
        await ctrl.cancelCurrentOperation();
      case ConnectionPhase.missingCore:
        ctrl.setPage(NavPage.settings);
      case ConnectionPhase.missingProfile:
        await showPortalImportFlow(context, ctrl);
      case ConnectionPhase.profileNeedsReview:
        ctrl.setPage(NavPage.profiles);
      case ConnectionPhase.recoveryPending:
        await showRecoveryDialog(context, ctrl, snap.recoveryItems);
      case ConnectionPhase.disconnecting:
        break;
      case ConnectionPhase.disconnected:
      case ConnectionPhase.failed:
        if (profile == null) {
          await showPortalImportFlow(context, ctrl);
          return;
        }
        if (_connecting) return;
        setState(() => _connecting = true);
        try {
          await ctrl.connectActive();
        } finally {
          if (mounted) setState(() => _connecting = false);
        }
    }
  }

  String _primaryPowerLabel(ConnectionPhase phase) => switch (phase) {
    ConnectionPhase.connected || ConnectionPhase.controlApiLost => '断开连接',
    ConnectionPhase.preparing ||
    ConnectionPhase.awaitingElevation ||
    ConnectionPhase.starting => '连接中 · 取消',
    ConnectionPhase.disconnecting => '正在断开…',
    ConnectionPhase.missingCore => '安装核心',
    ConnectionPhase.missingProfile => '登录账号',
    ConnectionPhase.profileNeedsReview => '查看详情',
    ConnectionPhase.failed => '重试连接',
    ConnectionPhase.recoveryPending => '检查网络',
    ConnectionPhase.disconnected => '连接',
  };

  Future<void> _handleSidebarNodeTap(
    NodeSummary node,
    ClientUiState uiState,
    ClientController ctrl,
  ) async {
    final snap = uiState.snapshot;
    final connected = snap.phase == ConnectionPhase.connected;
    final isCurrent = connected
        ? (snap.activeNode == node.tag)
        : (snap.preferredNode == node.tag || node.isSelected);

    ctrl.setMobileDrawer(false);
    if (isCurrent) {
      ctrl.showToast('已选中该节点');
      return;
    }
    if (snap.phase.isBusyStarting ||
        snap.phase == ConnectionPhase.disconnecting) {
      ctrl.showToast(
        snap.phase == ConnectionPhase.disconnecting ? '正在断开连接，请稍候' : '请等待启动完成',
      );
      return;
    }
    if (snap.phase == ConnectionPhase.controlApiLost) {
      ctrl.showToast('连接状态异常，请先点击「重新同步」或「断开连接」');
      return;
    }
    await selectWithConsent(context, ctrl, node);
  }

  Future<void> _handlePortalLogout(
    ProfileSummary portalProfile,
    ClientController ctrl,
  ) async {
    final portalCtrl = ref.read(portalProvider.notifier);
    final message = await confirmPortalLogout(
      context,
      portalCtrl,
      portalProfile.name,
    );
    if (mounted && message != null) ctrl.showToast(message);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      clientControllerProvider.select((s) => s.snapshot.portalProfileId),
      (previous, next) {
        if (previous != null && next == null) {
          _searchCtrl.clear();
          _promptedAnnouncements.clear();
        }
      },
    );
    ref.listen<PortalState>(portalProvider, (_, next) {
      _checkAnnouncementPopup(next);
    });
    ref.listen(clientControllerProvider.select((s) => s.searchQuery), (
      _,
      next,
    ) {
      if (next.isEmpty && _searchCtrl.text.isNotEmpty) _searchCtrl.clear();
    });
    // Keep the current account in sync even while other pages are open.
    final portalState = ref.watch(
      portalProvider.select(
        (state) => (
          user: state.data?.user,
          displayName: state.data?.displayName,
          busy: state.busy,
          expired: state.expired,
          announcementCount: state.effectiveAnnouncements.length,
          unreadAnnouncements: state.unreadAnnouncements,
        ),
      ),
    );
    // Incremental traffic and log events preserve the profile list.
    ref.watch(
      clientControllerProvider.select(
        (s) => (
          s.snapshot.profiles,
          s.snapshot.portalProfileId,
          s.snapshot.preferences,
          s.snapshot.phase,
          s.snapshot.sessionId,
          s.snapshot.activeNode,
          s.snapshot.preferredNode,
          s.snapshot.activeProxyMode,
          s.snapshot.activeRoutingMode,
          s.snapshot.activeLocalProxyPort,
          s.snapshot.systemProxyActive,
          s.snapshot.appVersion,
          s.snapshot.appUpdate,
          s.initialized,
          s.page,
          s.searchQuery,
          s.protocolFilter,
          s.logLevelFilter,
          s.pauseLogScroll,
          s.mobileDrawerOpen,
          s.toastMessage,
          s.coreProgress,
          s.ruleStageProgress,
          s.updateProgress,
          s.checkingUpdate,
          s.downloadingUpdate,
          s.updateBannerDismissed,
          s.busyAction,
          s.signingOut,
          s.reconnectSeconds,
          s.modeRestore,
        ),
      ),
    );
    final uiState = ref.read(clientControllerProvider);
    final ctrl = ref.read(clientControllerProvider.notifier);
    final t = context.orbit;
    final snap = uiState.snapshot;
    final prefs = snap.preferences;
    final starting =
        snap.phase.isBusyStarting ||
        (_connecting && snap.phase != ConnectionPhase.connected);

    return PopScope(
      canPop:
          !uiState.mobileDrawerOpen &&
          (uiState.page == NavPage.overview ||
              !(Platform.isAndroid || Platform.isIOS)),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (uiState.mobileDrawerOpen) {
          ctrl.setMobileDrawer(false);
        } else if (uiState.page != NavPage.overview) {
          ctrl.setPage(NavPage.overview);
        }
      },
      child: CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () {
          if (uiState.mobileDrawerOpen) {
            ctrl.setMobileDrawer(false);
          }
        },
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          backgroundColor: t.appBg,
          body: LayoutBuilder(
            builder: (ctx, constraints) {
              final totalW = constraints.maxWidth;
              final mobilePlatform = Platform.isAndroid || Platform.isIOS;
              final compact = totalW < 760 || mobilePlatform;
              final welcomeMode =
                  uiState.page == NavPage.overview &&
                  snap.portalProfileId == null &&
                  snap.activeProfile == null;

              final maxSideW = math.max(180.0, math.min(480.0, totalW - 420.0));
              final sideW = (_dragWidth ?? prefs.sidebarWidth).clamp(
                180.0,
                maxSideW,
              );

              final workbench = Stack(
                children: [
                  Column(
                    children: [
                      // Title bar (desktop 36px / compact 44px)
                      _TitleBar(
                        compact: compact,
                        page: uiState.page,
                        enableWindowChrome: widget.enableWindowChrome,
                        showPortalAccount:
                            snap.portalProfileId != null &&
                            !portalState.expired,
                        portalUser: portalState.user,
                        portalDisplayName: portalState.displayName,
                        portalBusy: portalState.busy,
                        announcementCount: portalState.announcementCount,
                        unreadAnnouncementCount:
                            portalState.unreadAnnouncements,
                        onOpenAnnouncements: () =>
                            showPortalAnnouncementsModal(context),
                        onPortalLogout: snap.portalProfile == null
                            ? null
                            : () => _handlePortalLogout(
                                snap.portalProfile!,
                                ctrl,
                              ),
                        onOpenDrawer: welcomeMode
                            ? null
                            : () => ctrl.setMobileDrawer(
                                !uiState.mobileDrawerOpen,
                              ),
                        onOpenLogs: (compact && !welcomeMode)
                            ? () => ctrl.setPage(NavPage.logs)
                            : null,
                        onCloseWindow: widget.onWindowCloseRequested,
                      ),

                      // Middle work area
                      Expanded(
                        child: Row(
                          children: [
                            if (!compact && !welcomeMode)
                              _DesktopNavRail(
                                currentPage: uiState.page,
                                collapsed: prefs.sidebarCollapsed,
                                hasAppUpdate: snap.appUpdate.hasUpdate,
                                onSelectPage: ctrl.setPage,
                                onToggleCollapse: ctrl.toggleSidebarCollapsed,
                              ),
                            if (!compact && !welcomeMode)
                              _AnimatedDesktopSidebar(
                                visible: !prefs.sidebarCollapsed,
                                width: sideW,
                                child: Stack(
                                  children: [
                                    _NodeSidebar(
                                      uiState: uiState,
                                      controller: ctrl,
                                      searchCtrl: _searchCtrl,
                                      compact: false,
                                      onSelectNode: (n) =>
                                          _handleSidebarNodeTap(
                                            n,
                                            uiState,
                                            ctrl,
                                          ),
                                      onLogin: () =>
                                          showPortalImportFlow(context, ctrl),
                                      onManageProfiles: () =>
                                          ctrl.setPage(NavPage.profiles),
                                      onCloseDrawer: () {},
                                    ),
                                    // Resizable right edge handle (drag + double-click reset to 244)
                                    Positioned(
                                      top: 0,
                                      bottom: 0,
                                      right: 0,
                                      width: 5,
                                      child: MouseRegion(
                                        cursor: SystemMouseCursors.resizeColumn,
                                        onEnter: (_) => setState(
                                          () => _resizeHovered = true,
                                        ),
                                        onExit: (_) => setState(
                                          () => _resizeHovered = false,
                                        ),
                                        child: GestureDetector(
                                          behavior: HitTestBehavior.translucent,
                                          onDoubleTap: () {
                                            setState(() => _dragWidth = null);
                                            ctrl.setSidebarWidth(244.0);
                                          },
                                          onHorizontalDragUpdate: (d) {
                                            setState(() {
                                              _dragWidth = (sideW + d.delta.dx)
                                                  .clamp(180.0, maxSideW);
                                            });
                                          },
                                          onHorizontalDragEnd: (_) {
                                            if (_dragWidth != null) {
                                              final committed = _dragWidth!;
                                              _dragWidth = null;
                                              ctrl.setSidebarWidth(committed);
                                            }
                                          },
                                          child: Align(
                                            alignment: Alignment.centerRight,
                                            child: AnimatedContainer(
                                              duration: OrbitMotion.durationOf(
                                                context,
                                                OrbitMotion.fast,
                                              ),
                                              width:
                                                  (_resizeHovered ||
                                                      _dragWidth != null)
                                                  ? 2
                                                  : 0,
                                              color: _dragWidth != null
                                                  ? t.accentPrimary
                                                  : t.accentPrimaryRing,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),

                            // Main scrollable content
                            Expanded(
                              child: welcomeMode
                                  ? UnauthenticatedWelcomeView(
                                      uiState: uiState,
                                      controller: ctrl,
                                      onExitForUpdate: widget.onExitForUpdate,
                                    )
                                  : LayoutBuilder(
                                      builder: (ctx, mainBox) {
                                        final narrow = mainBox.maxWidth < 640;
                                        final pad = narrow ? 14.0 : 24.0;
                                        final overview = uiState.page == NavPage.overview;
                                        final narrowHeader = mainBox.maxWidth < 600;
                                        final petHeight = narrowHeader
                                            ? 72.0
                                            : compact || MediaQuery.sizeOf(ctx).height < 800
                                            ? 58.0
                                            : 84.0;
                                        final margin = overview
                                            ? math.max(0.0, (mainBox.maxWidth - 1408) / 2)
                                            : 0.0;
                                        final content = _buildPage(
                                          uiState,
                                          ctrl,
                                          narrow,
                                        );
                                        final header = Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.stretch,
                                          children: [
                                            _PageHeader(
                                              page: uiState.page,
                                              snap: snap,
                                              compact: compact,
                                              narrow: narrowHeader,
                                              petHeight: petHeight,
                                              petInset: math.max(
                                                0.0,
                                                SwordCat.expandedWidth * petHeight / SwordCat.height + 8 - pad - margin,
                                              ),
                                              statusColor: _statusColor(
                                                t,
                                                snap.phase,
                                              ),
                                              powerLabel: _primaryPowerLabel(
                                                snap.phase,
                                              ),
                                              powerDisabled:
                                                  snap.phase ==
                                                  ConnectionPhase.disconnecting,
                                              starting: starting,
                                              playGesture: _proxyBoost != null,
                                              onPower: () =>
                                                  _handlePrimaryPowerAction(
                                                    uiState,
                                                    ctrl,
                                                  ),
                                              showLogin:
                                                  snap.portalProfileId ==
                                                      null ||
                                                  portalState.expired,
                                              onLogin: () =>
                                                  showPortalImportFlow(
                                                    context,
                                                    ctrl,
                                                  ),
                                            ),
                                            if (uiState.modeRestore
                                                case final previous?) ...[
                                              const SizedBox(height: 12),
                                              _modeRestoreBanner(
                                                ctrl,
                                                previous,
                                                narrow,
                                              ),
                                            ],
                                            if (snap.appUpdate.hasUpdate &&
                                                !uiState
                                                    .updateBannerDismissed) ...[
                                              const SizedBox(height: 12),
                                              _updateAvailableBanner(
                                                context,
                                                ctrl,
                                                snap.appUpdate,
                                                narrow,
                                              ),
                                            ],
                                            const SizedBox(height: 18),
                                          ],
                                        );
                                        return Align(
                                          alignment: Alignment.topCenter,
                                          child: ConstrainedBox(
                                            constraints: BoxConstraints(
                                              maxWidth: overview ? mainBox.maxWidth : 1408,
                                            ),
                                            child: AnimatedSwitcher(
                                              duration: OrbitMotion.durationOf(
                                                context,
                                                OrbitMotion.page,
                                              ),
                                              switchInCurve: OrbitMotion.out,
                                              switchOutCurve: Curves.easeIn,
                                              transitionBuilder: (child, anim) {
                                                if (OrbitMotion.reduced(
                                                  context,
                                                )) {
                                                  return child;
                                                }
                                                final slide = Tween<Offset>(
                                                  begin: const Offset(0, 0.022),
                                                  end: Offset.zero,
                                                ).animate(anim);
                                                return FadeTransition(
                                                  opacity: anim,
                                                  child: SlideTransition(
                                                    position: slide,
                                                    child: child,
                                                  ),
                                                );
                                              },
                                              layoutBuilder:
                                                  (current, previous) => Stack(
                                                    alignment:
                                                        Alignment.topCenter,
                                                    children: [
                                                      ...previous,
                                                      ?current,
                                                    ],
                                                  ),
                                              child:
                                                  uiState.page == NavPage.logs
                                                  ? Padding(
                                                      key: const ValueKey(
                                                        NavPage.logs,
                                                      ),
                                                      padding: EdgeInsets.all(
                                                        pad,
                                                      ),
                                                      child: Column(
                                                        crossAxisAlignment:
                                                            CrossAxisAlignment
                                                                .stretch,
                                                        children: [
                                                          header,
                                                          Expanded(
                                                            child: content,
                                                          ),
                                                        ],
                                                      ),
                                                    )
                                                  : SingleChildScrollView(
                                                      key: PageStorageKey(
                                                        uiState.page,
                                                      ),
                                                      primary: false,
                                                      padding: EdgeInsets.symmetric(vertical: pad),
                                                      child: Stack(
                                                        children: [
                                                          Padding(
                                                            padding: EdgeInsets.symmetric(horizontal: pad + margin),
                                                            child: Column(
                                                              crossAxisAlignment: CrossAxisAlignment.stretch,
                                                              children: [header, content],
                                                            ),
                                                          ),
                                                          if (overview)
                                                            Positioned(
                                                              left: 0,
                                                              top: 0,
                                                              child: SwordCat(
                                                                displayHeight: petHeight,
                                                                connected: snap.phase == ConnectionPhase.connected,
                                                                starting: starting || _proxyBoost != null,
                                                              ),
                                                            ),
                                                        ],
                                                      ),
                                                    ),
                                            ),
                                          ),
                                        );
                                      },
                                    ),
                            ),
                          ],
                        ),
                      ),

                      // Footer: Desktop 26px status bar OR Compact 54px bottom nav bar
                      if (!welcomeMode && !compact)
                        _DesktopStatusBar(
                          snap: snap,
                          statusColor: _statusColor(t, snap.phase),
                          onOpenProfiles: () => ctrl.setPage(NavPage.profiles),
                          onOpenLogs: () => ctrl.setPage(NavPage.logs),
                          onOpenUpdate: () => showAppUpdateDialog(
                            context,
                            onExitForUpdate: widget.onExitForUpdate,
                          ),
                        )
                      else if (!welcomeMode)
                        _CompactBottomNav(
                          currentPage: uiState.page,
                          hasAppUpdate: snap.appUpdate.hasUpdate,
                          phase: snap.phase,
                          powerLabel: _primaryPowerLabel(snap.phase),
                          powerDisabled:
                              snap.phase == ConnectionPhase.disconnecting,
                          starting: starting,
                          onPower: () =>
                              _handlePrimaryPowerAction(uiState, ctrl),
                          onSelectPage: ctrl.setPage,
                        ),
                    ],
                  ),

                  if (mobilePlatform &&
                      !welcomeMode &&
                      !OrbitMotion.reduced(context) &&
                      (starting || snap.phase == ConnectionPhase.connected))
                    Positioned.fill(
                      bottom: _CompactBottomNav.heightOf(context),
                      child: BorderRacer(
                        fromPowerButton: true,
                        starting: starting,
                        connected: snap.phase == ConnectionPhase.connected,
                      ),
                    )
                  else if (!mobilePlatform)
                    Positioned.fill(
                      child: BorderRacer(
                        animate: widget.enableWindowChrome,
                        starting: starting || _proxyBoost != null,
                        connected: snap.phase == ConnectionPhase.connected,
                      ),
                    ),

                  // Compact animated overlay node drawer + scrim + edge-swipe
                  if (!welcomeMode && compact)
                    Positioned.fill(
                      child: _AnimatedCompactDrawer(
                        open: uiState.mobileDrawerOpen,
                        drawerWidth: math.min(308.0, totalW * 0.86),
                        onOpenChanged: ctrl.setMobileDrawer,
                        child: _NodeSidebar(
                          uiState: uiState,
                          controller: ctrl,
                          searchCtrl: _searchCtrl,
                          compact: true,
                          onSelectNode: (n) =>
                              _handleSidebarNodeTap(n, uiState, ctrl),
                          onLogin: () {
                            ctrl.setMobileDrawer(false);
                            return showPortalImportFlow(context, ctrl);
                          },
                          onManageProfiles: () =>
                              ctrl.setPage(NavPage.profiles),
                          onCloseDrawer: () => ctrl.setMobileDrawer(false),
                        ),
                      ),
                    ),

                  if (uiState.signingOut) ...[
                    const ModalBarrier(
                      dismissible: false,
                      color: Color(0x88000000),
                    ),
                    const Center(child: CircularProgressIndicator()),
                  ],
                  // Animated floating toast
                  Positioned(
                    bottom: compact ? 74 : 42,
                    left: 16,
                    right: 16,
                    child: IgnorePointer(
                      child: AnimatedSwitcher(
                        duration: OrbitMotion.durationOf(
                          context,
                          OrbitMotion.normal,
                        ),
                        reverseDuration: OrbitMotion.durationOf(
                          context,
                          OrbitMotion.fast,
                        ),
                        switchInCurve: OrbitMotion.out,
                        switchOutCurve: Curves.easeIn,
                        transitionBuilder: (child, anim) {
                          if (OrbitMotion.reduced(context)) return child;
                          final slide = Tween<Offset>(
                            begin: const Offset(0, 0.35),
                            end: Offset.zero,
                          ).animate(anim);
                          final scale = Tween<double>(
                            begin: 0.95,
                            end: 1.0,
                          ).animate(anim);
                          return FadeTransition(
                            opacity: anim,
                            child: SlideTransition(
                              position: slide,
                              child: ScaleTransition(
                                scale: scale,
                                child: child,
                              ),
                            ),
                          );
                        },
                        child: uiState.toastMessage == null
                            ? const SizedBox.shrink(key: ValueKey('no-toast'))
                            : Center(
                                key: ValueKey(uiState.toastMessage),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 16,
                                    vertical: 9,
                                  ),
                                  decoration: BoxDecoration(
                                    color: t.surface2,
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(
                                      color: t.accentPrimaryRing,
                                    ),
                                    boxShadow: const [
                                      BoxShadow(
                                        color: Color(0x88000000),
                                        blurRadius: 14,
                                        offset: Offset(0, 4),
                                      ),
                                    ],
                                  ),
                                  child: Text(
                                    uiState.toastMessage!,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      color: t.textPrimary,
                                    ),
                                  ),
                                ),
                              ),
                      ),
                    ),
                  ),
                ],
              );
              return SafeArea(
                top: !widget.enableWindowChrome,
                bottom: !widget.enableWindowChrome,
                child: workbench,
              );
            },
          ),
        ),
      ),
    ),
    );
  }

  Widget _modeRestoreBanner(
    ClientController ctrl,
    ModeRestore previous,
    bool narrow,
  ) {
    final actions = Wrap(
      spacing: 8,
      runSpacing: 6,
      children: [
        OrbitButton(
          label: '保持断开',
          compact: true,
          onPressed: ctrl.dismissModeRestore,
        ),
        OrbitButton(
          label: previous.mode == ProxyMode.tun
              ? (ctrl.currentSnapshot.capabilities.tunServiceInstalled
                    ? '恢复全局网卡'
                    : '授权并恢复全局网卡')
              : '恢复原模式',
          icon: previous.mode == ProxyMode.tun ? LucideIcons.shield : null,
          compact: true,
          style: OrbitButtonStyle.primary,
          onPressed: ctrl.restorePreviousMode,
        ),
      ],
    );
    final banner = OrbitBanner(
      message: previous.mode == ProxyMode.tun
          ? (ctrl.currentSnapshot.capabilities.tunServiceInstalled
                ? '模式切换未完成，可点击按钮通过后台服务重新开启全局网卡（TUN）。'
                : '模式切换未完成。点击恢复时将申请管理员授权重新开启全局网卡（TUN）。')
          : '模式切换未完成，可点击按钮以${previous.mode.label}重新连接。',
      trailing: narrow ? null : actions,
    );
    if (!narrow) return banner;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [banner, const SizedBox(height: 8), actions],
    );
  }

  Widget _updateAvailableBanner(
    BuildContext context,
    ClientController ctrl,
    AppUpdateInfo update,
    bool narrow,
  ) {
    final actions = Wrap(
      spacing: 8,
      runSpacing: 6,
      children: [
        OrbitButton(
          label: '稍后',
          compact: true,
          onPressed: ctrl.dismissUpdateBanner,
        ),
        OrbitButton(
          label: update.isDownloaded ? '立即安装更新' : '查看更新',
          compact: true,
          style: OrbitButtonStyle.primary,
          onPressed: () => showAppUpdateDialog(
            context,
            onExitForUpdate: widget.onExitForUpdate,
          ),
        ),
      ],
    );
    final label = update.isDownloaded
        ? '澄流 v${update.latestVersion ?? ''} 安装包已就绪，可立即升级。'
        : '发现澄流新版本 v${update.latestVersion ?? ''}（当前 v${update.currentVersion}）。';
    final banner = OrbitBanner(
      tone: OrbitBannerTone.notice,
      message: label,
      trailing: narrow ? null : actions,
    );
    if (!narrow) return banner;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [banner, const SizedBox(height: 8), actions],
    );
  }

  Widget _buildPage(ClientUiState uiState, ClientController ctrl, bool narrow) {
    return switch (uiState.page) {
      NavPage.overview => OverviewPage(
        onProxyTap: _playProxyGesture,
        uiState: uiState,
        controller: ctrl,
        narrow: narrow,
      ),
      NavPage.nodes => NodesPage(uiState: uiState, controller: ctrl),
      NavPage.profiles => ProfilesPage(uiState: uiState, controller: ctrl),
      NavPage.logs => LogsPage(
        uiState: uiState,
        controller: ctrl,
        narrow: narrow,
      ),
      NavPage.settings => SettingsPage(
        uiState: uiState,
        controller: ctrl,
        onExitForUpdate: widget.onExitForUpdate,
      ),
    };
  }
}
