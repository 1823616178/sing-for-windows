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
}
