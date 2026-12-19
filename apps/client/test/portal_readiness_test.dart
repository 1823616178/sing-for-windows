import 'package:chengliu/main.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/models/portal.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:chengliu/state/portal_controller.dart';
import 'package:chengliu/widgets/cap_cat.dart';
import 'package:chengliu/widgets/portal_login.dart';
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

class _QuotaBackend extends FakeClientBackend {
  _QuotaBackend() : super(initial: AppSnapshot.empty());
  int polls = 0;
  int used = 900;

  @override
  Future<PortalOverview> portalOverview(String profileId) async =>
      PortalOverview.fromJson({
        'account': {
          'user_name': 'alice',
          'display_name': '',
          'groups': [],
          'limit_bytes': '1000',
          'used_bytes': used.toString(),
          'remaining_bytes': (1000 - used).toString(),
        },
        'nodes': [],
      });

  @override
  Future<PortalOverview> portalReadiness(String profileId) {
    polls++;
    return portalOverview(profileId);
  }
}

void main() {
  testWidgets(
    'Connected quota polling survives hiding, accelerates at 90% and stops after disconnect',
    (t) async {
      final backend = _QuotaBackend();
      final client = ClientController(backend);
      final portal = PortalController(backend, client, 'id', 1);
      addTearDown(client.dispose);
      addTearDown(portal.dispose);
      await t.pump();
      portal.onConnectionChanged(true);
      portal.didChangeAppLifecycleState(AppLifecycleState.hidden);
      backend.used = 999;
      await t.pump(const Duration(seconds: 3));
      expect(backend.polls, 1);
      expect(portal.state.data!.usagePercent, 99);
      backend.used = 899;
      await t.pump(const Duration(seconds: 3));
      expect(backend.polls, 2);
      await t.pump(const Duration(seconds: 14));
      expect(backend.polls, 2);
      await t.pump(const Duration(seconds: 1));
      expect(backend.polls, 3);
      expect(backend.syncCount, 0);
      portal.onConnectionChanged(false);
      await t.pump(const Duration(seconds: 30));
      expect(backend.polls, 3);
    },
  );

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
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      expect(
        find.text('别急，正在下发节点，大概30秒，页面并没有卡死，你看他们三个还在踢球不是吗？'),
        findsOneWidget,
      );
      expect(find.byType(ProvisioningMarquee), findsOneWidget);
      expect(t.widget<CapCat>(find.byType(CapCat)).starting, isTrue);
      expect(find.textContaining('已生效 1 / 2'), findsOneWidget);
      await t.pump(const Duration(seconds: 3));
      expect(backend.polls, 1);
      if (action == 'cancel') {
        backend.revokeConfirmed = false;
        await t.tap(find.text('取消本次登录'));
        await t.pumpAndSettle();
        expect(find.byType(ProvisioningMarquee), findsNothing);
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
        expect(find.byType(ProvisioningMarquee), findsNothing);
        expect(backend.requestedServer, action == 'scope' ? 'hk' : null);
        expect(find.text('导入预览'), findsNothing);
        expect(find.text('检查完成'), findsNothing);
        expect(backend.stageCount, 1);
        expect(backend.commitCount, 1);
        final snap = await backend.getSnapshot();
        expect(snap.profiles.any((p) => p.name == '账号'), isTrue);
      }
      expect(backend.loginCount, 1);
    });
  }

  testWidgets('ProvisioningMarquee sweeps back and forth and pauses when hidden', (
    t,
  ) async {
    Future<void> mount({bool reduced = false}) async {
      await t.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(disableAnimations: reduced),
            child: const Scaffold(
              body: Center(
                child: SizedBox(width: 300, child: ProvisioningMarquee()),
              ),
            ),
          ),
        ),
      );
      await t.pump();
    }

    await mount();
    final paint = find.descendant(
      of: find.byType(ProvisioningMarquee),
      matching: find.byType(CustomPaint),
    );
    double value() =>
        (t.widget<CustomPaint>(paint).painter as dynamic).animation.value
            as double;

    final start = value();
    await t.pump(const Duration(milliseconds: 600));
    final mid = value();
    expect(mid, greaterThan(start));
    // Past one full 1250ms sweep it reverses back toward 0.
    await t.pump(const Duration(milliseconds: 900));
    final reversed = value();
    expect(reversed, lessThan(1.0));
    // Pauses when window is hidden.
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    final paused = value();
    await t.pump(const Duration(milliseconds: 400));
    expect(value(), paused);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    // Reduced motion stops animation cleanly.
    await mount(reduced: true);
    final staticVal = value();
    await t.pump(const Duration(milliseconds: 400));
    expect(value(), staticVal);
  });
}
