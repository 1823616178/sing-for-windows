import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'desktop/desktop_host.dart';
import 'state/client_controller.dart';
import 'theme/orbit_theme.dart';
import 'widgets/workbench_shell.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isAndroid || Platform.isIOS) {
    SystemChrome.setSystemUIOverlayStyle(
      const SystemUiOverlayStyle(
        statusBarColor: Color(0xFF0E0F12),
        statusBarIconBrightness: Brightness.light,
        statusBarBrightness: Brightness.dark,
        systemNavigationBarColor: Color(0xFF0E0F12),
        systemNavigationBarIconBrightness: Brightness.light,
      ),
    );
  }
  runApp(const ProviderScope(child: ChengliuApp()));
}

class ChengliuApp extends ConsumerStatefulWidget {
  const ChengliuApp({super.key, this.enableDesktopHost = true});

  final bool enableDesktopHost;

  @override
  ConsumerState<ChengliuApp> createState() => _ChengliuAppState();
}

class _ChengliuAppState extends ConsumerState<ChengliuApp>
    with WidgetsBindingObserver {
  final _navigatorKey = GlobalKey<NavigatorState>();
  DesktopHost? _host;
  bool _wasBackgrounded = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final ctrl = ref.read(clientControllerProvider.notifier);
      if (widget.enableDesktopHost && Platform.isWindows) {
        _host = DesktopHost(controller: ctrl, navigatorKey: _navigatorKey);
        await _host!.initWindowAndTray();
      }
      await ctrl.initialize();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _wasBackgrounded = true;
      ref.read(clientControllerProvider.notifier).onAppBackgrounded();
    } else if (state == AppLifecycleState.resumed && _wasBackgrounded) {
      _wasBackgrounded = false;
      ref.read(clientControllerProvider.notifier).onAppResumed();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _host?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final highContrast = ref.watch(
      clientControllerProvider.select(
        (s) => s.snapshot.preferences.highContrast,
      ),
    );
    ref.listen<ClientUiState>(clientControllerProvider, (prev, next) {
      if (prev?.snapshot.phase != next.snapshot.phase ||
          prev?.snapshot.profiles != next.snapshot.profiles ||
          prev?.snapshot.activeNode != next.snapshot.activeNode ||
          prev?.snapshot.preferredNode != next.snapshot.preferredNode ||
          prev?.snapshot.effectiveProxyMode !=
              next.snapshot.effectiveProxyMode ||
          prev?.snapshot.effectiveRoutingMode !=
              next.snapshot.effectiveRoutingMode ||
          prev?.snapshot.effectiveLocalProxyPort !=
              next.snapshot.effectiveLocalProxyPort ||
          prev?.snapshot.systemProxyActive != next.snapshot.systemProxyActive ||
          prev?.snapshot.preferences.autoSetSystemProxy !=
              next.snapshot.preferences.autoSetSystemProxy) {
        _host?.syncTrayMenu(next.snapshot);
      }
    });

    return MaterialApp(
      navigatorKey: _navigatorKey,
      debugShowCheckedModeBanner: false,
      title: '澄流 · sing-box 客户端',
      theme: buildOrbitTheme(highContrast: highContrast),
      home: WorkbenchShell(
        enableWindowChrome: widget.enableDesktopHost && Platform.isWindows,
        onWindowCloseRequested: () => _host?.handleCloseButton(),
        onExitForUpdate: () async => _host?.exitForUpdate(),
      ),
    );
  }
}
