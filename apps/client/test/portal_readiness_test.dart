import 'package:chengliu/main.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/models/portal.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:chengliu/state/portal_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_client_backend.dart';

class _Provisioning extends FakeClientBackend {
  _Provisioning() : super(initial: AppSnapshot.empty());
  int polls = 0;
  bool ready = false;
  bool revokeConfirmed = true;
  LoginWaiting waiting() => LoginWaiting.fromJson({
    'waiting_id': 'candidate',
    'applied': 1,
    'enabled': 2,
    'reason': 'node_pending',
    'servers': {'hk': '香港'},
  });

  @override
  Future<PortalLoginStep> previewPortalLogin({
    required String baseUrl,
    required String userName,
    required String password,
    String? profileId,
    String? server,
    String? routing,
  }) async {
    loginCount++;
    return waiting();
  }

  @override
  Future<PortalLoginStep> resumePortalLogin(
    String waitingId,
    String? server,
  ) async {
    expect(waitingId, 'candidate');
    polls++;
    requestedServer = server;
    if (server == null && !ready) return waiting();
    return ImportPreview(
      previewId: 'preview',
      suggestedName: '账号',
      sourceKind: 'sbm_portal',
      sourceIsHttp: false,
      rawSha256: 'sha',
      summary: FakeClientBackend.createSampleConnectedSnapshot().profiles.first,
      risks: const [],
      canStageRules: true,
    );
  }

  @override
  Future<PortalOverview> portalOverview(String profileId) async {
    if (ready) return super.portalOverview(profileId);
    return PortalOverview.fromJson({
      'account': {
        'user_name': 'alice',
        'display_name': '',
        'groups': [],
        'limit_bytes': '0',
        'used_bytes': '0',
        'config_ready': false,
        'config_blocked_reason': 'node_pending',
      },
      'nodes': [
        for (final status in ['pending', 'applied', 'off'])
          {
            'server_id': 'hk',
            'server_name': '香港',
            'protocol': 'tuic',
            'enabled': status != 'off',
            'status': status,
            'inbound_tag': status,
          },
      ],
    });
  }

  @override
  Future<PortalOverview> portalReadiness(String profileId) {
    polls++;
    return portalOverview(profileId);
  }

  @override
  Future<bool> discardPortalLogin(String candidateId) async {
    await super.discardPortalLogin(candidateId);
    return revokeConfirmed;
  }
}

void main() {
  testWidgets(
    'Background status checks pause and never repeatedly export a config',
    (t) async {
      final backend = _Provisioning();
      final client = ClientController(backend);
      final portal = PortalController(backend, client, 'id', 1);
      addTearDown(client.dispose);
      addTearDown(portal.dispose);
      await t.pump();
      final data = portal.state.data!;
      expect(data.enabledCount, 2);
      expect(data.appliedCount, 1);
      expect(data.canExportServer('hk'), isFalse);
      await t.pump(const Duration(seconds: 3));
      expect(backend.polls, 1);
      expect(backend.syncCount, 0);
      portal.didChangeAppLifecycleState(AppLifecycleState.hidden);
      await t.pump(const Duration(seconds: 20));
      expect(backend.polls, 1);
      backend.ready = true;
      portal.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await t.pump(const Duration(seconds: 3));
      expect(backend.syncCount, 1);
      await t.pump(const Duration(seconds: 14));
      expect(backend.polls, 2);
      await t.pump(const Duration(seconds: 1));
      expect(backend.polls, 3);
      expect(backend.syncCount, 1);
    },
  );

  for (final action in ['scope', 'ready', 'cancel']) {
    testWidgets('Waiting login reuses its handle until $action', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1080, 800);
      addTearDown(t.view.reset);
      final backend = _Provisioning();
      await t.pumpWidget(
        ProviderScope(
          overrides: [clientBackendProvider.overrideWithValue(backend)],
          child: const ChengliuApp(enableDesktopHost: false),
        ),
      );
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextField).first, 'alice');
      await t.enterText(find.byType(TextField).last, 'dummy-test');
      await t.tap(find.text('登录并获取配置'));
      await t.pumpAndSettle();
      expect(find.textContaining('已生效 1 / 2'), findsOneWidget);
      await t.pump(const Duration(seconds: 3));
      expect(backend.polls, 1);
      if (action == 'cancel') {
        backend.revokeConfirmed = false;
        await t.tap(find.text('取消本次登录'));
        await t.pumpAndSettle();
        expect(find.textContaining('服务器未确认临时会话下线'), findsOneWidget);
        await t.pump(const Duration(seconds: 4));
        expect(backend.discardedLogin, 'candidate');
        expect(backend.polls, 1);
      } else {
        if (action == 'scope') {
          await t.tap(find.text('香港 · hk'));
        } else {
          backend.ready = true;
          await t.pump(const Duration(seconds: 3));
        }
        await t.pumpAndSettle();
        expect(backend.requestedServer, action == 'scope' ? 'hk' : null);
        expect(find.text('导入预览'), findsOneWidget);
      }
      expect(backend.loginCount, 1);
    });
  }
}
