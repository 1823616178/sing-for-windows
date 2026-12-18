import 'dart:async';

import 'package:chengliu/main.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:chengliu/widgets/orbit_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_client_backend.dart';

class _InviteBackend extends FakeClientBackend {
  _InviteBackend() : super(initial: AppSnapshot.empty());

  final firstRequest = Completer<String>();

  @override
  Future<String> portalInvitation(String baseUrl) async {
    final code = await super.portalInvitation(baseUrl);
    return invitationRequests == 1 ? firstRequest.future : code;
  }

  @override
  Future<bool> portalRegister({
    required String baseUrl,
    required String userName,
    required String password,
    required String displayName,
    required String invite,
  }) async {
    invitation = invite;
    if (invite == 'used') {
      throw const ClientError(
        code: 'validation_failed',
        stage: 'import',
        fieldPath: 'invite',
        retryable: false,
        userMessage: '邀请码已被使用，请重新获取',
      );
    }
    return false;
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
  await t.tap(find.text('注册账号'));
  await t.pumpAndSettle();
}

void main() {
  testWidgets(
    'Registration requires a code and lets users replace a used one',
    (t) async {
      final backend = _InviteBackend();
      await _open(t, backend);
      final fields = find.byType(TextField);
      String field(int i) => t.widget<TextField>(fields.at(i)).controller!.text;
      Future<void> press(String label) async {
        await t.ensureVisible(find.text(label));
        await t.tap(find.text(label));
        await t.pumpAndSettle();
      }

      expect(backend.invitationRequests, 0);
      expect(find.textContaining('无需审核，注册成功后即可登录'), findsOneWidget);
      await t.enterText(fields.at(0), 'alice');
      await t.enterText(fields.at(3), 'test-password');
      await t.enterText(fields.at(4), 'test-password');
      await t.enterText(fields.at(2), '   ');
      await press('提交注册');
      expect(find.text('请输入或随机获取邀请码'), findsOneWidget);
      await t.enterText(fields.at(2), 'a' * 129);
      await press('提交注册');
      expect(find.text('邀请码最多 128 个字符'), findsOneWidget);
      expect(backend.invitation, isNull);

      await t.tap(find.text('随机获取邀请码'));
      await t.pump();
      expect(find.text('正在获取…'), findsOneWidget);
      expect(
        t
            .widget<OrbitButton>(find.widgetWithText(OrbitButton, '提交注册'))
            .onPressed,
        isNull,
      );
      expect(backend.invitationBaseUrl, defaultPortalBaseUrl);
      backend.firstRequest.complete('used');
      await t.pumpAndSettle();
      expect(field(2), 'used');
      expect(find.textContaining('领取后不会预留'), findsOneWidget);
      await press('提交注册');
      expect(find.text('邀请码已被使用，请重新获取'), findsOneWidget);
      expect(field(2), isEmpty);
      expect(field(0), 'alice');
      expect(field(3), 'test-password');
      expect(backend.invitationRequests, 1);
      await press('随机获取邀请码');
      expect(field(2), 'test-code-2');
      await press('提交注册');
      expect(backend.invitation, 'test-code-2');
      // The gateway accepts registration but rejects the separate login.
      expect(find.textContaining('账号已创建'), findsOneWidget);
      expect(find.textContaining('等待管理员审核'), findsNothing);
      expect(backend.loginCount, 1);
      expect(field(1), isEmpty);
    },
  );

  testWidgets('Failed request preserves a manually entered invite', (t) async {
    final backend = _InviteBackend();
    await _open(t, backend);
    final invite = find.byType(TextField).at(2);
    await t.enterText(invite, 'manual');
    await t.tap(find.text('随机获取邀请码'));
    await t.pump();
    backend.firstRequest.completeError(
      const ClientError(
        code: 'validation_failed',
        stage: 'import',
        retryable: true,
        userMessage: '暂无可用邀请码',
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('暂无可用邀请码'), findsOneWidget);
    expect(t.widget<TextField>(invite).controller!.text, 'manual');
    await t.ensureVisible(find.text('提交注册'));
    await t.tap(find.text('提交注册'));
    await t.pumpAndSettle();
    expect(find.text('请输入用户名和密码'), findsOneWidget);
    expect(find.text('暂无可用邀请码'), findsNothing);
    await t.ensureVisible(find.text('登录账号'));
    await t.tap(find.text('登录账号'));
    await t.pumpAndSettle();
    await t.ensureVisible(find.text('注册账号'));
    await t.tap(find.text('注册账号'));
    await t.pumpAndSettle();
    expect(t.widget<TextField>(invite).controller!.text, isEmpty);
    expect(backend.invitationRequests, 1);
  });
}
