import 'package:chengliu/main.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_client_backend.dart';

const _gateway = 'https://panel.example.test';

class _GatewayBackend extends FakeClientBackend {
  _GatewayBackend() : super(initial: AppSnapshot.empty());

  String? probed;

  @override
  Future<String> portalHealth(String base) {
    probed = base;
    return super.portalHealth(base);
  }
}

Future<void> _open(WidgetTester t, FakeClientBackend backend) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = const Size(1080, 800);
  addTearDown(t.view.reset);
  await t.pumpWidget(
    ProviderScope(
      overrides: [clientBackendProvider.overrideWithValue(backend)],
      child: const ChengliuApp(enableDesktopHost: false),
    ),
  );
  await t.pumpAndSettle();
}

Future<void> _press(WidgetTester t, String label) async {
  final button = find.text(label);
  await t.ensureVisible(button);
  await t.tap(button);
  await t.pumpAndSettle();
}

void main() {
  test('Older preferences and resetting the gateway use the built-in URL', () {
    final prefs = UserPreferences.fromJson({});
    expect(prefs.portalBaseUrl, defaultPortalBaseUrl);
    expect(prefs.toJson()['portal_base_url'], isNull);
    final custom = prefs.copyWith(portalBaseUrl: _gateway);
    final json = custom.copyWith(highContrast: true).toJson();
    expect(UserPreferences.fromJson(json).portalBaseUrl, _gateway);
  });

  testWidgets(
    'Switching gateways clears secrets and routes all portal requests',
    (t) async {
      final backend = _GatewayBackend();
      await _open(t, backend);
      final fields = find.byType(TextField);
      String value(int index) =>
          t.widget<TextField>(fields.at(index)).controller!.text;
      expect(find.text(defaultPortalBaseUrl), findsOneWidget);
      await _press(t, '注册账号');
      await t.enterText(fields.at(0), 'alice');
      await t.enterText(fields.at(2), 'old-code');
      await t.enterText(fields.at(3), 'old-password');
      await t.enterText(fields.at(4), 'old-password');
      await _press(t, '切换网关');
      await t.enterText(fields.last, '  $_gateway/portal/  ');
      await _press(t, '保存');
      expect(find.text(_gateway), findsOneWidget);
      expect(find.textContaining('无需审核'), findsNothing);
      expect((await backend.getSnapshot()).preferences.portalBaseUrl, _gateway);
      expect(value(0), 'alice');
      for (final i in [2, 3, 4]) {
        expect(value(i), isEmpty);
      }
      await _press(t, '检测服务器状态');
      expect(backend.probed, _gateway);
      await _press(t, '随机获取邀请码');
      expect(backend.invitationBaseUrl, _gateway);
      await t.enterText(fields.at(3), 'test-password');
      await t.enterText(fields.at(4), 'test-password');
      await _press(t, '提交注册');
      expect(backend.lastRegisterBaseUrl, _gateway);
      expect(find.textContaining('等待管理员审核'), findsOneWidget);
      await t.enterText(fields.at(1), ' test ');
      await _press(t, '登录并获取配置');
      expect(backend.lastLoginBaseUrl, _gateway);
      expect(find.text('导入预览'), findsNothing);
      expect(find.text('检查完成'), findsNothing);
      expect(backend.stageCount, 1);
      expect(backend.commitCount, 1);
      expect(
        (await backend.getSnapshot()).profiles.any(
          (p) => p.name == '澄流账号 · alice',
        ),
        isTrue,
      );
    },
  );

  testWidgets('Login modal gateway switch supports validation, cancellation and reset', (
    t,
  ) async {
    final backend = FakeClientBackend(
      initial: FakeClientBackend.createSampleConnectedSnapshot(
        preferences: const UserPreferences(portalBaseUrl: _gateway),
      ),
    );
    await _open(t, backend);
    expect(find.text('添加配置'), findsNothing);
    await t.tap(find.text('登录账号').first);
    await t.pumpAndSettle();
    expect(find.text(_gateway), findsOneWidget);
    await _press(t, '切换网关');
    for (final invalid in [
      'ftp://example.test',
      'https://user:pass@example.test',
      'https://example.test?token=secret',
      'https://example.test:65536',
      'https://example.test/other',
    ]) {
      await t.enterText(find.byType(TextField).last, invalid);
      await _press(t, '保存');
      expect(find.textContaining('请输入完整'), findsOneWidget);
    }
    await _press(t, '取消');
    expect((await backend.getSnapshot()).preferences.portalBaseUrl, _gateway);
    await _press(t, '切换网关');
    await _press(t, '恢复默认');
    await _press(t, '保存');
    expect(find.text(defaultPortalBaseUrl), findsOneWidget);
    expect(
      (await backend.getSnapshot()).preferences.portalBaseUrl,
      defaultPortalBaseUrl,
    );
  });
}
