import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:chengliu/main.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:chengliu/state/node_probe_controller.dart';

import 'fake_client_backend.dart';

Widget _buildMobileApp(FakeClientBackend backend) => ProviderScope(
  overrides: [clientBackendProvider.overrideWithValue(backend)],
  child: const ChengliuApp(enableDesktopHost: false),
);

void main() {
  testWidgets(
    'Mobile UI exposes IP routing, DNS whitelist, APK update card, manual import, and touch probe button',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final mobileCaps = const PlatformCapabilities(
        supportsTun: true,
        supportsLocalProxy: false,
        supportsLiveSelect: true,
        supportsTraffic: true,
        canInstallCore: false,
        supportsTray: false,
        tunServiceInstalled: true,
      );
      final snap = FakeClientBackend.createSampleConnectedSnapshot(
        capabilities: mobileCaps,
      );
      final backend = FakeClientBackend(initial: snap);
      await tester.pumpWidget(_buildMobileApp(backend));
      await tester.pumpAndSettle();

      // Nodes page: single-node latency probe button is visible without mouse hover on narrow touchscreens.
      await tester.tap(find.text('节点'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('单独测速'), findsAtLeastNWidgets(1));

      // Profiles page: manual JSON / URL import buttons visible on mobile TUN builds.
      await tester.tap(find.text('配置'));
      await tester.pumpAndSettle();
      expect(find.text('本地 JSON'), findsOneWidget);
      expect(find.text('订阅 URL'), findsOneWidget);

      // Settings page: mobile routing rules, runtime status card, and app updates visible; desktop-only hidden.
      await tester.tap(find.text('设置'));
      await tester.pumpAndSettle();
      expect(find.text('分流与规则'), findsOneWidget);
      expect(find.text('个人直连白名单'), findsOneWidget);
      expect(find.text('自定义 IP 分流'), findsOneWidget);
      expect(find.text('连接设置'), findsOneWidget);
      expect(find.textContaining('移动端模式'), findsOneWidget);
      expect(find.text('应用更新'), findsOneWidget);
      expect(find.text('关闭窗口时'), findsNothing);
      expect(find.text('代理核心组件（sing-box）'), findsNothing);
      expect(find.text('网络恢复检查'), findsNothing);
    },
  );

  testWidgets('NodeProbeController works on mobile connected snapshot', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final mobileCaps = const PlatformCapabilities(
      supportsTun: true,
      supportsLocalProxy: false,
      supportsLiveSelect: true,
      supportsTraffic: true,
      canInstallCore: false,
      supportsTray: false,
      tunServiceInstalled: true,
    );
    final backend = FakeClientBackend(
      initial: FakeClientBackend.createSampleConnectedSnapshot(
        capabilities: mobileCaps,
      ),
    )..delays = {'香港 01': 38};

    await tester.pumpWidget(_buildMobileApp(backend));
    await tester.pumpAndSettle();

    final container = ProviderScope.containerOf(
      tester.element(find.byType(ChengliuApp)),
    );
    final probe = container.read(nodeProbeProvider.notifier);
    expect(probe.enabled, isTrue);
    final best = await probe.probe();
    expect(best, '香港 01');
  });

  testWidgets('Mobile welcome view omits early VPN authorization and runtime check buttons', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final mobileCaps = const PlatformCapabilities(
      supportsTun: true,
      supportsLocalProxy: false,
      supportsLiveSelect: true,
      supportsTraffic: true,
      canInstallCore: false,
      supportsTray: false,
      tunServiceInstalled: true,
    );
    final empty = AppSnapshot.empty();
    final backend = FakeClientBackend(
      initial: AppSnapshot(
        seq: empty.seq,
        phase: ConnectionPhase.disconnected,
        reachability: empty.reachability,
        core: empty.core,
        profiles: const [],
        controlApiHealthy: false,
        elapsedSecs: 0,
        trafficHistory: const [],
        logs: const [],
        recoveryItems: const [],
        preferences: empty.preferences,
        capabilities: mobileCaps,
      ),
    );
    backend.nextUpdateResult = AppUpdateInfo(
      currentVersion: '1.0.4',
      status: UpdateCheckStatus.updateAvailable,
      checkedAtMs: DateTime.now().millisecondsSinceEpoch,
      latestVersion: '1.0.5',
      releaseTag: 'v1.0.5',
      releaseName: '澄流 v1.0.5',
      releaseNotes: 'Android 首次登录页更新提醒',
      publishedAt: '2026-12-22T09:00:00Z',
      releasePageUrl:
          'https://github.com/1823616178/sing-for-windows/releases/tag/v1.0.5',
      assetName: 'Chengliu-1.0.5-android-arm64-v8a.apk',
      assetDownloadUrl:
          'https://github.com/1823616178/sing-for-windows/releases/download/v1.0.5/Chengliu-1.0.5-android-arm64-v8a.apk',
      assetSizeBytes: 100 * 1024 * 1024,
      assetSha256: '1234567890abcdef' * 4,
      message: '发现新版本 v1.0.5',
    );
    await tester.pumpWidget(_buildMobileApp(backend));
    await tester.pumpAndSettle();

    expect(find.text('账号登录'), findsOneWidget);
    expect(find.text('授权 VPN'), findsNothing);
    expect(find.text('检查运行时'), findsNothing);
    expect(backend.updateCheckCount, 1);
    expect(find.textContaining('发现澄流新版本 v1.0.5'), findsOneWidget);
    expect(find.text('查看更新'), findsOneWidget);
  });

  testWidgets(
    'Mobile overview exposes live mode switch, telemetry strip, and navigates to Per-App, Connections, Diversion, and Stats pages',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const mobileCaps = PlatformCapabilities(
        supportsTun: true,
        supportsLocalProxy: false,
        supportsLiveSelect: true,
        supportsTraffic: true,
        canInstallCore: false,
        supportsTray: false,
        tunServiceInstalled: true,
      );
      final snap = FakeClientBackend.createSampleConnectedSnapshot(
        capabilities: mobileCaps,
      );
      final backend = FakeClientBackend(initial: snap);
      await tester.pumpWidget(_buildMobileApp(backend));
      await tester.pumpAndSettle();

      // Overview control card + live routing mode switch without disconnecting.
      expect(find.text('规则模式'), findsOneWidget);
      expect(find.text('全局模式'), findsOneWidget);
      expect(find.text('直连模式'), findsOneWidget);
      await tester.tap(find.text('全局模式'));
      await tester.pumpAndSettle();
      expect(
        (await backend.getSnapshot()).activeRoutingMode,
        LocalProxyRoutingMode.global,
      );

      // Enriched TrafficPanel telemetry tags & buttons visible.
      expect(find.textContaining('累计'), findsOneWidget);
      expect(find.text('实时连接'), findsOneWidget);
      expect(find.text('流量统计'), findsOneWidget);

      // Navigate to Per-App Proxy page, switch to exclude, select WeChat, and save.
      await tester.tap(find.textContaining('分应用：'));
      await tester.pumpAndSettle();
      expect(find.text('分应用代理'), findsOneWidget);
      await tester.tap(find.text('黑名单绕过'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('微信'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      final afterPerApp = (await backend.getSnapshot()).preferences.mobile.perApp;
      expect(afterPerApp.mode, PerAppMode.exclude);
      expect(afterPerApp.packages, contains('com.tencent.mm'));

      // Navigate to Connections page, inspect connection, and one-click add domain to whitelist.
      await tester.ensureVisible(find.text('实时连接'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('实时连接'));
      await tester.pumpAndSettle();
      expect(find.text('api.openai.com:443'), findsOneWidget);
      await tester.tap(find.text('api.openai.com:443'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('域名加入直连白名单'));
      await tester.pumpAndSettle();
      expect(
        (await backend.getSnapshot()).preferences.mobile.localWhitelistDomains,
        contains('api.openai.com'),
      );
      await tester.tap(find.byTooltip('返回'));
      await tester.pumpAndSettle();

      // Navigate to Diversion Hub, toggle preset, and run route diagnosis.
      await tester.ensureVisible(find.text('白名单 1 · 分流 0'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('白名单 1 · 分流 0'));
      await tester.pumpAndSettle();
      expect(find.text('白名单与分流中心'), findsOneWidget);
      await tester.tap(find.text('分流与预设'));
      await tester.pumpAndSettle();
      expect(find.text('广告与追踪拦截'), findsOneWidget);
      await tester.tap(find.text('规则诊断'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, 'api.openai.com');
      await tester.tap(find.text('开始诊断'));
      await tester.pumpAndSettle();
      expect(find.textContaining('AI 服务代理'), findsOneWidget);
      await tester.tap(find.byTooltip('返回'));
      await tester.pumpAndSettle();

      // Navigate to Local Traffic Stats page.
      await tester.ensureVisible(find.text('流量统计'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('流量统计'));
      await tester.pumpAndSettle();
      expect(find.text('本地流量统计'), findsOneWidget);
      expect(find.text('ChatGPT'), findsOneWidget);
      await tester.tap(find.byTooltip('返回'));
      await tester.pumpAndSettle();

      // Settings page exposes new TUN & System Integration sections.
      await tester.tap(find.text('设置'));
      await tester.pumpAndSettle();
      expect(find.text('TUN 与高级网络'), findsOneWidget);
      expect(find.text('系统集成与保活'), findsOneWidget);
      expect(find.text('区分软件代理（分应用）'), findsOneWidget);
    },
  );

  testWidgets(
    'Compact bottom bar places power button dead-center and toggles VPN from any page while keeping Logs accessible in title bar',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const mobileCaps = PlatformCapabilities(
        supportsTun: true,
        supportsLocalProxy: false,
        supportsLiveSelect: true,
        supportsTraffic: true,
        canInstallCore: false,
        supportsTray: false,
        tunServiceInstalled: true,
      );
      final backend = FakeClientBackend(
        initial: FakeClientBackend.createSampleConnectedSnapshot(
          capabilities: mobileCaps,
        ),
      );
      await tester.pumpWidget(_buildMobileApp(backend));
      await tester.pumpAndSettle();

      // Header must not duplicate the Connect/Disconnect button on compact screens.
      expect(find.text('断开连接'), findsNothing);

      // Center power button is positioned horizontally centered between 节点 and 配置.
      final powerFinder = find.byKey(const Key('compact-bottom-power-btn'));
      expect(powerFinder, findsOneWidget);
      final nodesCenter = tester.getCenter(find.text('节点'));
      final powerCenter = tester.getCenter(powerFinder);
      final profilesCenter = tester.getCenter(find.text('配置'));
      expect(powerCenter.dx, greaterThan(nodesCenter.dx));
      expect(powerCenter.dx, lessThan(profilesCenter.dx));
      expect((powerCenter.dx - 195.0).abs(), lessThan(4.0));
      expect(powerCenter.dy, greaterThan(760.0));

      // Switch to Nodes page and toggle disconnect/connect right from the bottom center button.
      await tester.tap(find.text('节点'));
      await tester.pumpAndSettle();
      expect(find.text('断开'), findsOneWidget);
      await tester.tap(powerFinder);
      await tester.pumpAndSettle();
      expect((await backend.getSnapshot()).phase, ConnectionPhase.disconnected);
      expect(find.text('连接'), findsOneWidget);

      await tester.tap(powerFinder);
      await tester.pumpAndSettle();
      expect((await backend.getSnapshot()).phase, ConnectionPhase.connected);
      expect(find.text('断开'), findsOneWidget);

      // Logs page remains 1-tap reachable via the compact title bar action.
      await tester.tap(find.byTooltip('运行日志'));
      await tester.pumpAndSettle();
      expect(find.text('运行日志'), findsAtLeastNWidgets(1));
    },
  );

  testWidgets(
    'Compact node drawer slides smoothly in/out and supports interactive swipe-to-close and edge swipe-to-open',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const mobileCaps = PlatformCapabilities(
        supportsTun: true,
        supportsLocalProxy: false,
        supportsLiveSelect: true,
        supportsTraffic: true,
        canInstallCore: false,
        supportsTray: false,
        tunServiceInstalled: true,
      );
      final backend = FakeClientBackend(
        initial: FakeClientBackend.createSampleConnectedSnapshot(
          capabilities: mobileCaps,
        ),
      );
      await tester.pumpWidget(_buildMobileApp(backend));
      await tester.pumpAndSettle();

      final panelFinder = find.byKey(const Key('compact-node-drawer-panel'));
      expect(panelFinder, findsNothing);

      // Tap hamburger icon -> drawer slides in smoothly (intermediate frame is partially translated).
      await tester.tap(find.byTooltip('打开节点列表'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 90));
      expect(panelFinder, findsOneWidget);
      final midTranslation =
          tester.widget<FractionalTranslation>(panelFinder).translation.dx;
      expect(midTranslation, lessThan(0.0));
      expect(midTranslation, greaterThan(-1.0));

      await tester.pumpAndSettle();
      expect(
        tester.widget<FractionalTranslation>(panelFinder).translation.dx,
        closeTo(0.0, 0.001),
      );
      expect(find.text('节点列表'), findsOneWidget);

      // Drag left on the open drawer -> closes and unmounts cleanly.
      await tester.drag(panelFinder, const Offset(-220, 0));
      await tester.pumpAndSettle();
      expect(panelFinder, findsNothing);
      expect(find.text('节点列表'), findsNothing);

      // Swipe right from the left edge -> pulls open the node drawer.
      await tester.dragFrom(const Offset(4, 300), const Offset(200, 0));
      await tester.pumpAndSettle();
      expect(panelFinder, findsOneWidget);
      expect(find.text('节点列表'), findsOneWidget);
    },
  );
}
