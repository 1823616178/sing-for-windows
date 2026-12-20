import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../widgets/orbit_ui.dart';
import '../widgets/import_dialogs.dart';

/// Manages Windows desktop window lifecycle (1080x740 default, 720x560 min, hidden title bar)
/// and system tray synchronization (04-ui.md & 01-product.md).
class DesktopHost with WindowListener, TrayListener {
  DesktopHost({required this.controller, required this.navigatorKey});

  final ClientController controller;
  final GlobalKey<NavigatorState> navigatorKey;
  bool _quitting = false;
  bool _trayReady = false;
  bool _confirming = false;
  Future<void> _withWindow(Future<void> Function(BuildContext) action) async {
    if (_confirming || _quitting) return;
    _confirming = true;
    try {
      await windowManager.show();
      await windowManager.focus();
      final context = navigatorKey.currentState?.overlay?.context;
      if (context != null && context.mounted) await action(context);
    } finally {
      _confirming = false;
    }
  }

  Future<void> _promptTunReconnect(ProfileSummary profile) async {
    if (_quitting || _confirming) return;
    try {
      final foreground =
          await windowManager.isVisible() &&
          !await windowManager.isMinimized() &&
          await windowManager.isFocused();
      if (_quitting || _confirming || !controller.mounted) return;
      final snap = controller.currentSnapshot;
      if (snap.phase != ConnectionPhase.failed ||
          snap.lastError?.code != 'kernel_exited' ||
          snap.effectiveProxyMode != ProxyMode.tun ||
          !snap.preferences.autoReconnect ||
          snap.activeProfile?.id != profile.id ||
          snap.activeProfile?.revision != profile.revision) {
        return;
      }
      if (!foreground) {
        if (_trayReady) {
          await const MethodChannel(
            'chengliu/notifications',
          ).invokeMethod<void>('notifyTunReconnect');
        }
        return;
      }
      final context = navigatorKey.currentState?.overlay?.context;
      if (context == null ||
          !context.mounted ||
          navigatorKey.currentState!.canPop()) {
        return;
      }
      _confirming = true;
      try {
        await confirmConnection(context, controller, profile);
      } finally {
        _confirming = false;
      }
    } on PlatformException {
      // The normal reconnect button remains available after a notification fails.
    } on MissingPluginException {
      // Older hosts may not provide tray notifications.
    }
  }

  Future<void> initWindowAndTray() async {
    if (!Platform.isWindows) return;
    await windowManager.ensureInitialized();
    const options = WindowOptions(
      size: Size(1080, 740),
      minimumSize: Size(720, 560),
      center: true,
      backgroundColor: Color(0xFF080B0A),
      title: '澄流',
      titleBarStyle: TitleBarStyle.hidden,
    );
    await windowManager.waitUntilReadyToShow(options, () async {
      await windowManager.setPreventClose(true);
      await windowManager.show();
      await windowManager.focus();
    });
    windowManager.addListener(this);
    controller.onTunReconnect = _promptTunReconnect;

    try {
      final iconPath = _resolveTrayIconPath();
      if (iconPath != null) {
        await trayManager.setIcon(iconPath);
        await trayManager.setToolTip('澄流');
        trayManager.addListener(this);
        _trayReady = true;
        await syncTrayMenu(controller.currentSnapshot);
      }
    } catch (_) {
      _trayReady = false;
    }
  }

  String? _resolveTrayIconPath() {
    final exeDir = p.dirname(Platform.resolvedExecutable);
    final candidates = [
      p.join(exeDir, 'data', 'flutter_assets', 'chengliu.ico'),
      p.join(
        Directory.current.path,
        'windows',
        'runner',
        'resources',
        'chengliu.ico',
      ),
      p.join(exeDir, 'chengliu.ico'),
    ];
    for (final c in candidates) {
      if (File(c).existsSync()) return c;
    }
    return null;
  }

  Future<void> syncTrayMenu(AppSnapshot snap) async {
    if (!_trayReady || _quitting) return;
    final connected = snap.phase.isConnectedOrDegraded;
    final busy =
        snap.phase.isBusyStarting ||
        snap.phase == ConnectionPhase.disconnecting;
    final activeProf = snap.activeProfile;

    final nodeSubItems = <MenuItem>[
      if (activeProf != null)
        for (final node in activeProf.nodes)
          MenuItem.checkbox(
            key: 'node:${node.key}',
            label: node.displayName,
            checked: connected
                ? snap.activeNode == node.tag
                : snap.preferredNode == node.tag,
            disabled: busy || snap.phase == ConnectionPhase.controlApiLost,
          ),
    ];

    final mode = snap.effectiveProxyMode;
    final routing = snap.effectiveRoutingMode;
    final sysProxyOn = connected
        ? snap.systemProxyActive
        : snap.preferences.autoSetSystemProxy;

    final modeSubItems = <MenuItem>[
      MenuItem.checkbox(
        key: 'mode:local_rule',
        label: '本地代理 · 规则模式',
        checked:
            mode == ProxyMode.localProxy &&
            routing == LocalProxyRoutingMode.rule,
        disabled: busy || snap.phase == ConnectionPhase.controlApiLost,
      ),
      MenuItem.checkbox(
        key: 'mode:local_global',
        label: '本地代理 · 全局模式',
        checked:
            mode == ProxyMode.localProxy &&
            routing == LocalProxyRoutingMode.global,
        disabled: busy || snap.phase == ConnectionPhase.controlApiLost,
      ),
      MenuItem.checkbox(
        key: 'mode:local_direct',
        label: '本地代理 · 直连模式',
        checked:
            mode == ProxyMode.localProxy &&
            routing == LocalProxyRoutingMode.direct,
        disabled: busy || snap.phase == ConnectionPhase.controlApiLost,
      ),
      MenuItem.checkbox(
        key: 'mode:tun',
        label: '全局网卡模式（TUN）',
        checked: mode == ProxyMode.tun,
        disabled: busy,
      ),
    ];

    final menu = Menu(
      items: [
        MenuItem(
          key: 'status',
          label:
              '${snap.phase.label} · ${snap.modeBadgeText} · ${snap.displayNodeName}',
          disabled: true,
        ),
        MenuItem.separator(),
        MenuItem(
          key: 'toggle_power',
          label: connected ? '断开连接' : '连接',
          disabled:
              busy ||
              (!connected &&
                  (!snap.core.verified ||
                      activeProf == null ||
                      !activeProf.checkPassed)),
        ),
        if (snap.capabilities.supportsLocalProxy)
          MenuItem.submenu(
            key: 'mode_menu',
            label: '代理模式',
            submenu: Menu(items: modeSubItems),
          ),
        if (snap.capabilities.supportsLocalProxy &&
            mode == ProxyMode.localProxy)
          MenuItem.checkbox(
            key: 'toggle_sys_proxy',
            label: 'Windows 系统代理',
            checked: sysProxyOn,
            disabled: busy || snap.phase == ConnectionPhase.controlApiLost,
          ),
        if (nodeSubItems.isNotEmpty)
          MenuItem.submenu(
            key: 'nodes_menu',
            label: '选择节点',
            submenu: Menu(items: nodeSubItems),
          ),
        MenuItem.separator(),
        MenuItem(key: 'show_window', label: '显示窗口'),
        MenuItem(key: 'quit', label: '退出'),
      ],
    );
    try {
      await trayManager.setContextMenu(menu);
      await trayManager.setToolTip(
        '澄流 · ${snap.phase.label} · ${snap.modeBadgeText} (${snap.displayNodeName})',
      );
    } catch (_) {}
  }

  Future<void> exitForUpdate() => _quit(verifiedUpdate: true);

  Future<void> handleCloseButton() async {
    if (_quitting || controller.stoppingForExit) return;
    final prefs = controller.currentSnapshot.preferences;
    if (prefs.closeToTray && _trayReady) {
      if (!prefs.closeNoticeShown) {
        await controller.markCloseNoticeShown();
        controller.showToast('窗口已最小化到系统托盘，当前连接不受影响');
      }
      if (!_quitting) await windowManager.hide();
      return;
    }
    await safeQuit();
  }

  Future<String?> _prepareExit() async {
    final overlay = navigatorKey.currentState?.overlay;
    String message = '正在准备退出…';
    final entry = OverlayEntry(
      builder: (context) => Stack(
        children: [
          const ModalBarrier(dismissible: false, color: Colors.black54),
          Center(
            child: Material(
              color: Theme.of(context).colorScheme.surface,
              borderRadius: BorderRadius.circular(10),
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 12),
                    Flexible(
                      child: Text(
                        message,
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
    overlay?.insert(entry);
    try {
      return await controller.prepareForExit(
        progress: (text) {
          message = text;
          if (entry.mounted) entry.markNeedsBuild();
        },
      );
    } finally {
      if (overlay != null && overlay.mounted) entry.remove();
      entry.dispose();
    }
  }

  Future<bool> _confirmUnverifiedExit(String reason) async {
    const limit = Duration(seconds: 3);
    await windowManager.show().timeout(limit);
    await windowManager.focus().timeout(limit);
    final ctx = navigatorKey.currentState?.overlay?.context;
    if (ctx == null || !ctx.mounted) return false;
    return await showOrbitModal<bool>(
          context: ctx,
          title: '尚未确认网络已恢复',
          body: Text(reason),
          actions: [
            OrbitButton(
              label: '留下来查看',
              onPressed: () => Navigator.of(ctx).pop(false),
            ),
            OrbitButton(
              label: '仍然退出',
              style: OrbitButtonStyle.danger,
              onPressed: () => Navigator.of(ctx).pop(true),
            ),
          ],
        ) ==
        true;
  }

  Future<void> safeQuit() => _quit();

  Future<void> _quit({bool verifiedUpdate = false}) async {
    if (_quitting || (controller.stoppingForExit && !verifiedUpdate)) return;
    _quitting = true;
    var closed = false;
    const limit = Duration(seconds: 3);
    try {
      final verified =
          verifiedUpdate &&
          controller.stoppingForExit &&
          controller.currentSnapshot.readyToExit;
      final reason = verified ? null : await _prepareExit();
      if (reason != null && !await _confirmUnverifiedExit(reason)) return;
      if (_trayReady) {
        try {
          await trayManager.destroy().timeout(limit);
          _trayReady = false;
        } catch (_) {
          // Tray cleanup is best effort. Still release the application files.
        }
      }
      // destroy() posts WM_QUIT directly. Keep WM_CLOSE interception active
      // until then, even if the platform channel becomes unresponsive.
      await windowManager.destroy().timeout(limit);
      closed = true;
    } catch (_) {
      controller.showToast('未能完成退出，请稍后重试');
    } finally {
      if (!closed) {
        controller.resumeAfterExitCancelled();
        _quitting = false;
      }
    }
  }

  @override
  void onWindowClose() {
    handleCloseButton();
  }

  @override
  void onTrayIconMouseDown() async {
    if (_quitting || controller.stoppingForExit) {
      await windowManager.show();
      await windowManager.focus();
      return;
    }
    final visible = await windowManager.isVisible();
    if (visible) {
      await windowManager.hide();
    } else {
      await windowManager.show();
      await windowManager.focus();
    }
  }

  @override
  void onTrayIconRightMouseDown() {
    trayManager.popUpContextMenu();
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) async {
    if (_quitting || controller.stoppingForExit) return;
    final key = menuItem.key ?? '';
    if (key == 'show_window') {
      await windowManager.show();
      await windowManager.focus();
    } else if (key == 'toggle_power') {
      final snap = controller.currentSnapshot;
      if (snap.phase.isConnectedOrDegraded) {
        await controller.disconnectActive();
      } else if (!_confirming &&
          snap.core.verified &&
          snap.activeProfile?.checkPassed == true) {
        await controller.connectActive();
      }
    } else if (key == 'mode:local_rule' ||
        key == 'mode:local_global' ||
        key == 'mode:local_direct') {
      final targetRouting = switch (key) {
        'mode:local_global' => LocalProxyRoutingMode.global,
        'mode:local_direct' => LocalProxyRoutingMode.direct,
        _ => LocalProxyRoutingMode.rule,
      };
      final snap = controller.currentSnapshot;
      if (snap.phase.isConnectedOrDegraded &&
          snap.effectiveProxyMode == ProxyMode.tun) {
        await _withWindow(
          (ctx) => confirmSwitchProxyMode(
            ctx,
            controller,
            ProxyMode.localProxy,
            routing: targetRouting,
          ),
        );
      } else if (snap.effectiveProxyMode != ProxyMode.localProxy) {
        await controller.setProxyMode(
          ProxyMode.localProxy,
          routing: targetRouting,
        );
      } else {
        await controller.setRoutingMode(targetRouting);
      }
    } else if (key == 'mode:tun') {
      final snap = controller.currentSnapshot;
      if (snap.phase.isConnectedOrDegraded &&
          snap.effectiveProxyMode != ProxyMode.tun) {
        await _withWindow(
          (ctx) => confirmSwitchProxyMode(ctx, controller, ProxyMode.tun),
        );
      } else {
        await controller.setProxyMode(ProxyMode.tun);
      }
    } else if (key == 'toggle_sys_proxy') {
      final snap = controller.currentSnapshot;
      final currentOn = snap.phase.isConnectedOrDegraded
          ? snap.systemProxyActive
          : snap.preferences.autoSetSystemProxy;
      await controller.setSystemProxy(!currentOn);
    } else if (key.startsWith('node:')) {
      final nodeKey = key.substring(5);
      final snap = controller.currentSnapshot;
      final node = snap.activeProfile?.nodes
          .where((n) => n.key == nodeKey)
          .firstOrNull;
      if (node == null || snap.activeNode == node.tag) return;
      if (snap.phase == ConnectionPhase.connected &&
          (snap.activeProfile?.interruptExistConnections ?? true)) {
        await _withWindow((ctx) => selectWithConsent(ctx, controller, node));
      } else if (!snap.phase.isBusyStarting &&
          snap.phase != ConnectionPhase.controlApiLost &&
          snap.phase != ConnectionPhase.disconnecting) {
        await controller.selectNode(node.tag);
      }
    } else if (key == 'quit') {
      await safeQuit();
    }
  }

  void dispose() {
    controller.onTunReconnect = null;
    if (Platform.isWindows) {
      windowManager.removeListener(this);
      if (_trayReady) {
        trayManager.removeListener(this);
      }
    }
  }
}
