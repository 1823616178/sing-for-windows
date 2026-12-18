import 'package:chengliu/main.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_client_backend.dart';

void main() {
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
}
