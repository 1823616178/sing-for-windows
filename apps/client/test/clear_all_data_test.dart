import 'package:chengliu/main.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:chengliu/widgets/orbit_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_client_backend.dart';

Widget _buildTestApp(FakeClientBackend backend) {
  return ProviderScope(
    overrides: [clientBackendProvider.overrideWithValue(backend)],
    child: const ChengliuApp(enableDesktopHost: false),
  );
}

Future<void> _openSettings(WidgetTester tester) async {
  await tester.tap(find.byTooltip('设置'));
  await tester.pumpAndSettle();
  final btn = find.text('一键清除全部数据');
  await tester.ensureVisible(btn);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Cancel in clear-all-data modal keeps all data intact', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final backend = FakeClientBackend(
      initial: FakeClientBackend.createSampleConnectedSnapshot(portal: true),
    );
    await tester.pumpWidget(_buildTestApp(backend));
    await tester.pumpAndSettle();

    await _openSettings(tester);
    await tester.tap(find.text('一键清除全部数据'));
    await tester.pumpAndSettle();

    expect(find.text('清除全部本机数据？'), findsOneWidget);
    expect(find.text('同时删除已下载的代理核心（sing-box）'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    expect(backend.clearAllDataCount, 0);
    expect((await backend.getSnapshot()).profiles, isNotEmpty);
  });

  testWidgets(
    'One-click clear all data resets login, profiles, prefs and returns to welcome',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final backend = FakeClientBackend(
        initial: FakeClientBackend.createSampleConnectedSnapshot(
          portal: true,
          preferences: const UserPreferences(
            highContrast: true,
            localProxyPort: 7890,
          ),
        ),
      );
      await tester.pumpWidget(_buildTestApp(backend));
      await tester.pumpAndSettle();

      await _openSettings(tester);
      await tester.tap(find.text('一键清除全部数据'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('确认清除全部数据'));
      await tester.pumpAndSettle();

      expect(backend.clearAllDataCount, 1);
      expect(backend.lastClearCore, isFalse);
      final snap = await backend.getSnapshot();
      expect(snap.profiles, isEmpty);
      expect(snap.portalProfileId, isNull);
      expect(snap.logs, isEmpty);
      expect(snap.preferences.highContrast, isFalse);
      expect(snap.preferences.localProxyPort, defaultLocalProxyPort);
      expect(snap.core.verified, isTrue);

      expect(find.text('登录并获取配置'), findsOneWidget);
      expect(find.text('代理核心 v1.14.9 已就绪'), findsOneWidget);
      expect(find.text('已清除全部本机数据，设置已恢复默认'), findsOneWidget);
    },
  );

  testWidgets('Clear all data can optionally delete installed sing-box core', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final backend = FakeClientBackend(
      initial: FakeClientBackend.createSampleConnectedSnapshot(portal: false),
    );
    await tester.pumpWidget(_buildTestApp(backend));
    await tester.pumpAndSettle();

    await _openSettings(tester);
    await tester.tap(find.text('一键清除全部数据'));
    await tester.pumpAndSettle();

    await tester.tap(
      find.descendant(
        of: find.byType(Dialog),
        matching: find.byType(OrbitSwitch),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('确认清除全部数据'));
    await tester.pumpAndSettle();

    expect(backend.clearAllDataCount, 1);
    expect(backend.lastClearCore, isTrue);
    final snap = await backend.getSnapshot();
    expect(snap.core.installed, isFalse);
    expect(snap.core.verified, isFalse);
    expect(snap.phase, ConnectionPhase.missingCore);
    expect(find.text('尚未安装代理核心（sing-box）'), findsOneWidget);
    expect(find.text('已清除全部本机数据（含代理核心），设置已恢复默认'), findsOneWidget);
  });

  testWidgets(
    'Clear all data warns when portal session could not be revoked remotely',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final backend = FakeClientBackend(
        initial: FakeClientBackend.createSampleConnectedSnapshot(portal: true),
      )..clearAllPortalRevoked = false;
      await tester.pumpWidget(_buildTestApp(backend));
      await tester.pumpAndSettle();

      await _openSettings(tester);
      await tester.tap(find.text('一键清除全部数据'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认清除全部数据'));
      await tester.pumpAndSettle();

      expect(
        find.text('已清除全部本机数据，但未能通知服务器下线，建议稍后在登录设备中检查'),
        findsOneWidget,
      );
    },
  );

  testWidgets('Clear all data surfaces backend error without sticking overlay', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final backend = FakeClientBackend(
      initial: FakeClientBackend.createSampleConnectedSnapshot(portal: false),
    )..clearAllError = const ClientError(
      code: 'storage',
      stage: 'storage',
      userMessage: '部分缓存文件被占用，未能删除',
      retryable: true,
    );
    await tester.pumpWidget(_buildTestApp(backend));
    await tester.pumpAndSettle();

    await _openSettings(tester);
    await tester.tap(find.text('一键清除全部数据'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认清除全部数据'));
    await tester.pumpAndSettle();

    expect(find.text('部分缓存文件被占用，未能删除'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });
}
