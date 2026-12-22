import 'dart:async';

import 'package:chengliu/desktop/desktop_host.dart';
import 'package:chengliu/main.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:chengliu/widgets/update_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_client_backend.dart';

class _DelayedInstaller extends FakeClientBackend {
  _DelayedInstaller()
    : super(
        initial: FakeClientBackend.createSampleConnectedSnapshot(
          preferences: const UserPreferences(autoCheckUpdates: false),
        ),
      );

  final launch = Completer<String>();

  @override
  Future<String> launchAppUpdateInstaller() {
    updateLaunchCount++;
    return launch.future;
  }
}

void main() {
  for (final success in [true, false]) {
    testWidgets('MSI handoff keeps exit state only on success: $success', (
      tester,
    ) async {
      final backend = _DelayedInstaller();
      await backend.downloadAppUpdate();
      final key = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [clientBackendProvider.overrideWithValue(backend)],
          child: MaterialApp(navigatorKey: key, home: const Scaffold()),
        ),
      );
      final context = key.currentState!.overlay!.context;
      final ctrl = ProviderScope.containerOf(
        context,
      ).read(clientControllerProvider.notifier);
      await ctrl.initialize();
      final host = DesktopHost(controller: ctrl, navigatorKey: key);
      final calls = <String>[];
      const channel = MethodChannel('window_manager');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      unawaited(
        showAppUpdateDialog(context, onExitForUpdate: host.exitForUpdate),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('断开并安装更新'));
      await tester.pump();
      expect(backend.updateLaunchCount, 1);
      expect(ctrl.currentSnapshot.readyToExit, isTrue);
      expect(calls, isEmpty);
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(Dialog), findsOneWidget);
      if (success) {
        backend.launch.complete('verified.msi');
      } else {
        backend.launch.completeError(StateError('launch failed'));
      }
      await tester.pumpAndSettle();
      expect(calls, success ? ['destroy'] : isEmpty);
      expect(ctrl.stoppingForExit, success);
      expect(find.byType(Dialog), success ? findsNothing : findsOneWidget);
    });
  }

  testWidgets(
    'App update check, banner, download, and disconnect-before-install flow',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final backend = FakeClientBackend();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [clientBackendProvider.overrideWithValue(backend)],
          child: const ChengliuApp(enableDesktopHost: false),
        ),
      );
      await tester.pumpAndSettle();

      // Startup auto-check runs once when autoCheckUpdates is enabled.
      expect(backend.updateCheckCount, 1);

      // Prepare a newer release from GitHub and trigger manual check in Settings.
      backend.nextUpdateResult = AppUpdateInfo(
        currentVersion: '0.2.0',
        status: UpdateCheckStatus.updateAvailable,
        checkedAtMs: DateTime.now().millisecondsSinceEpoch,
        latestVersion: '0.3.0',
        releaseTag: 'v0.3.0',
        releaseName: '澄流 v0.3.0',
        releaseNotes: '### 新特性\n- 自动更新检测与 MSI 升级支持',
        publishedAt: '2026-12-16T08:00:00Z',
        releasePageUrl:
            'https://github.com/1823616178/sing-for-windows/releases/tag/v0.3.0',
        assetName: 'Chengliu-0.3.0-x64.msi',
        assetDownloadUrl:
            'https://github.com/1823616178/sing-for-windows/releases/download/v0.3.0/Chengliu-0.3.0-x64.msi',
        assetSizeBytes: 24 * 1024 * 1024,
        assetSha256: '1234567890abcdef' * 4,
        message: '发现新版本 v0.3.0，可下载 MSI 安装包升级',
      );

      await tester.tap(find.byTooltip('设置'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('检查更新'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('检查更新'));
      await tester.pumpAndSettle();

      expect(backend.updateCheckCount, 2);
      expect(find.text('新版本 v0.3.0'), findsOneWidget);
      expect(find.text('查看更新'), findsOneWidget);

      // Dismissing the banner hides it while keeping the status bar & settings entry.
      await tester.ensureVisible(find.text('稍后'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('稍后'));
      await tester.pumpAndSettle();
      expect(find.text('查看更新'), findsNothing);
      expect(find.text('新版本 v0.3.0'), findsOneWidget);

      // Open update details modal via status bar and download + install.
      await tester.tap(find.text('新版本 v0.3.0'));
      await tester.pumpAndSettle();
      expect(find.textContaining('自动更新检测与 MSI 升级支持'), findsOneWidget);
      expect(find.text('Chengliu-0.3.0-x64.msi'), findsOneWidget);

      await tester.tap(
        find.descendant(
          of: find.byType(Dialog),
          matching: find.text('下载更新安装包'),
        ),
      );
      await tester.pumpAndSettle();
      expect(backend.updateDownloadCount, 1);
      expect(find.text('断开并安装更新'), findsOneWidget);

      // Installing while connected cleanly disconnects first, then launches msiexec.
      await tester.tap(find.text('断开并安装更新'));
      await tester.pumpAndSettle();
      expect((await backend.getSnapshot()).phase, ConnectionPhase.disconnected);
      expect(backend.updateLaunchCount, 1);
    },
  );

  testWidgets('Disabling autoCheckUpdates skips startup network check', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 740);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final backend = FakeClientBackend(
      initial: FakeClientBackend.createSampleConnectedSnapshot(
        preferences: const UserPreferences(autoCheckUpdates: false),
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [clientBackendProvider.overrideWithValue(backend)],
        child: const ChengliuApp(enableDesktopHost: false),
      ),
    );
    await tester.pumpAndSettle();

    expect(backend.updateCheckCount, 0);
  });

  testWidgets('Manual update button shows GitHub releases modal and opens page', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 740);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final backend = FakeClientBackend(
      initial: FakeClientBackend.createSampleConnectedSnapshot(
        preferences: const UserPreferences(autoCheckUpdates: false),
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [clientBackendProvider.overrideWithValue(backend)],
        child: const ChengliuApp(enableDesktopHost: false),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('手动更新'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('手动更新'));
    await tester.pumpAndSettle();

    expect(
      find.text(
        '手动更新请自行前往 https://github.com/1823616178/sing-for-windows/releases 下载对应的版本',
      ),
      findsOneWidget,
    );
    expect(find.text('复制链接'), findsOneWidget);
    await tester.tap(find.text('前往下载页'));
    await tester.pumpAndSettle();
    expect(backend.openReleasePageCount, 1);
  });

  testWidgets(
    'Startup update check runs on unauthenticated welcome screen and shows update banner',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final empty = AppSnapshot.empty();
      final backend = FakeClientBackend(
        initial: AppSnapshot(
          seq: 1,
          phase: ConnectionPhase.disconnected,
          reachability: empty.reachability,
          core: empty.core,
          profiles: const [],
          controlApiHealthy: false,
          elapsedSecs: 0,
          trafficHistory: const [],
          logs: const [],
          recoveryItems: const [],
          preferences: const UserPreferences(autoCheckUpdates: true),
          capabilities: empty.capabilities,
        ),
      );
      backend.nextUpdateResult = AppUpdateInfo(
        currentVersion: '1.0.4',
        status: UpdateCheckStatus.updateAvailable,
        checkedAtMs: DateTime.now().millisecondsSinceEpoch,
        latestVersion: '1.0.5',
        releaseTag: 'v1.0.5',
        releaseName: '澄流 v1.0.5',
        releaseNotes: '首次登录页也自动检查更新',
        publishedAt: '2026-12-22T09:00:00Z',
        releasePageUrl:
            'https://github.com/1823616178/sing-for-windows/releases/tag/v1.0.5',
        assetName: 'Chengliu-1.0.5-x64.msi',
        assetDownloadUrl:
            'https://github.com/1823616178/sing-for-windows/releases/download/v1.0.5/Chengliu-1.0.5-x64.msi',
        assetSizeBytes: 51 * 1024 * 1024,
        assetSha256: 'abcdef0123456789' * 4,
        message: '发现新版本 v1.0.5',
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [clientBackendProvider.overrideWithValue(backend)],
          child: const ChengliuApp(enableDesktopHost: false),
        ),
      );
      await tester.pumpAndSettle();

      // Still on unauthenticated welcome screen, startup check already ran once.
      expect(find.text('账号登录'), findsOneWidget);
      expect(backend.updateCheckCount, 1);
      expect(find.textContaining('发现澄流新版本 v1.0.5'), findsOneWidget);
      expect(find.text('查看更新'), findsOneWidget);

      // Opening the update dialog works directly from the login screen.
      await tester.tap(find.text('查看更新'));
      await tester.pumpAndSettle();
      expect(find.text('应用更新'), findsOneWidget);
      expect(find.textContaining('首次登录页也自动检查更新'), findsOneWidget);
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();

      // Dismissing hides the welcome banner cleanly.
      await tester.tap(find.text('稍后'));
      await tester.pumpAndSettle();
      expect(find.text('查看更新'), findsNothing);
    },
  );
}
