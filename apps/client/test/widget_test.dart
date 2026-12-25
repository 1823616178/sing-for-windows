import 'fake_client_backend.dart';
import 'package:chengliu/desktop/desktop_host.dart';
import 'package:chengliu/widgets/import_dialogs.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:chengliu/main.dart';
import 'package:chengliu/widgets/cap_cat.dart';
import 'package:chengliu/widgets/sword_cat.dart';
import 'package:chengliu/widgets/border_racer.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/models/portal.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:chengliu/theme/orbit_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _buildTestApp(FakeClientBackend backend) {
  return ProviderScope(
    overrides: [clientBackendProvider.overrideWithValue(backend)],
    child: const ChengliuApp(enableDesktopHost: false),
  );
}

class _FailedModeBackend extends FakeClientBackend {
  bool failSave = false;
  bool denyElevation = false;

  @override
  Future<UserPreferences> updatePreferences(UserPreferences prefs) async {
    if (failSave) throw StateError('保存偏好失败');
    return super.updatePreferences(prefs);
  }

  @override
  Future<String> connect(String profileId, int expectedRevision) async {
    if (denyElevation &&
        (await getSnapshot()).preferences.proxyMode == ProxyMode.tun) {
      throw StateError('用户取消了提权');
    }
    return super.connect(profileId, expectedRevision);
  }
}

class _RecoveryBackend extends FakeClientBackend {
  _RecoveryBackend(String category)
    : super(
        initial: AppSnapshot.fromJson({
          'seq': 11,
          'phase': 'recovery_pending',
          'core': {'verified': true},
          'recovery_items': [
            {'category': category, 'identifier': 'test'},
          ],
        }),
      );

  int checks = 0;

  @override
  Future<AppSnapshot> recheckRecovery() {
    checks++;
    return super.recheckRecovery();
  }
}

void main() {
  testWidgets('Startup animates the pets and leaves cancellation available', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final backend = FakeClientBackend(
      initial: FakeClientBackend.createSampleConnectedSnapshot(
        phase: ConnectionPhase.starting,
      ),
    );
    await tester.pumpWidget(_buildTestApp(backend));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(tester.widget<CapCat>(find.byType(CapCat)).starting, isTrue);
    expect(tester.widget<SwordCat>(find.byType(SwordCat)).starting, isTrue);
    expect(tester.getSize(find.byType(SwordCat)).width, 48);
    expect(
      tester.widget<BorderRacer>(find.byType(BorderRacer)).starting,
      isTrue,
    );
    expect(find.byType(CircularProgressIndicator), findsWidgets);
    await tester.tap(find.text('连接中 · 取消'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<BorderRacer>(find.byType(BorderRacer)).starting,
      isFalse,
    );
    expect(find.text('连接中 · 取消'), findsNothing);
  });

  testWidgets('Saved signed-out profiles show no title tab or account', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final backend = FakeClientBackend(
      initial: AppSnapshot.fromJson({
        'seq': 1,
        'phase': 'disconnected',
        'core': {'verified': true},
        'active_profile_id': 'old',
        'profiles': [
          {'id': 'old', 'name': 'Saved profile', 'source_kind': 'sbm_portal'},
        ],
      }),
    );
    await tester.pumpWidget(_buildTestApp(backend));
    await tester.pumpAndSettle();
    expect(find.byTooltip('添加配置'), findsNothing);
    expect(find.byIcon(LucideIcons.plus), findsNothing);
    for (final element in find.text('Saved profile').evaluate()) {
      expect(
        tester.getTopLeft(find.byWidget(element.widget)).dy,
        greaterThanOrEqualTo(36),
      );
    }
    expect(find.text('退出登录'), findsNothing);
    expect(find.text('重新登录'), findsOneWidget);
    expect(find.text('添加配置'), findsNothing);
    expect(backend.syncCount, 0);
    await tester.tap(find.text('登录账号').first);
    await tester.pumpAndSettle();
    expect(find.text('账号登录'), findsOneWidget);
  });

  testWidgets('Single login remains reachable and manual import is disabled', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final snapshot = AppSnapshot.fromJson({
      'seq': 1,
      'phase': 'disconnected',
      'core': {'verified': true},
      'active_profile_id': 'local',
      'portal_profile_id': 'current',
      'profiles': [
        {'id': 'current', 'name': 'SBM', 'source_kind': 'sbm_portal'},
        {'id': 'local', 'name': 'Local', 'is_active': true},
        {'id': 'old', 'name': 'Old', 'source_kind': 'sbm_portal'},
      ],
    });
    expect(snapshot.copyWith(seq: 2).portalProfile?.id, 'current');
    final backend = FakeClientBackend(initial: snapshot);
    await tester.pumpWidget(_buildTestApp(backend));
    await tester.pumpAndSettle();
    expect(find.byType(CapCat), findsOneWidget);
    expect(find.text('添加配置'), findsNothing);
    expect(find.text('本地配置文件'), findsNothing);
    expect(find.text('订阅链接导入'), findsNothing);
    await tester.tap(find.text('退出登录'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认退出'));
    await tester.pumpAndSettle();
    expect(find.text('登录并获取配置'), findsOneWidget);
    expect(find.text('本地配置文件'), findsNothing);
    expect(find.text('订阅链接导入'), findsNothing);
    expect(find.byType(CapCat), findsOneWidget);
    expect(find.byTooltip('节点列表'), findsNothing);
    final loggedOut = await backend.getSnapshot();
    expect(loggedOut.activeProfileId, isNull);
    expect(loggedOut.profiles.map((p) => p.id), ['local', 'old']);
    await tester.tap(find.text('使用已有配置'));
    await tester.pumpAndSettle();
    expect(find.text('配置管理'), findsOneWidget);
  });

  testWidgets('Only a tap reveals the sword cat, even with reduced motion', (
    tester,
  ) async {
    Future<void> showCat(bool connected) => tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: Center(
            child: SwordCat(connected: connected, starting: !connected),
          ),
        ),
      ),
    );
    final cat = find.byType(SwordCat);
    await showCat(false);
    await showCat(true);
    await tester.pump(const Duration(seconds: 4));
    expect(tester.getSize(cat).width, 48);
    await tester.tap(cat);
    await tester.pump();
    expect(tester.getSize(cat).width, 128);
    await tester.tap(cat);
    await tester.pump();
    expect(tester.getSize(cat).width, 48);
  });

  testWidgets('Welcome cat responds to taps in both layouts', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.view.physicalSize = const Size(1080, 740);
    final backend = FakeClientBackend(initial: AppSnapshot.empty());
    await tester.pumpWidget(_buildTestApp(backend));
    await tester.pumpAndSettle();
    for (final width in [1080.0, 390.0]) {
      tester.view.physicalSize = Size(width, 740);
      await tester.pumpAndSettle();
      expect(find.byType(CapCat), findsOneWidget);
      expect(find.text('登录并获取配置'), findsOneWidget);
      expect(find.byTooltip('打开节点列表'), findsNothing);
      expect(find.byTooltip('概览'), findsNothing);
      expect(find.text('概览'), findsNothing);
      await tester.tap(find.byType(CapCat));
      final cat = find.byType(SwordCat);
      expect(tester.getSize(cat).width, 48);
      await tester.tap(find.bySemanticsLabel('摸摸剑客猫'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 210));
      expect(tester.getSize(cat).width, inExclusiveRange(48, 128));
      await tester.pumpAndSettle();
      expect(tester.getSize(cat).width, 128);
      await tester.tap(cat);
      await tester.pumpAndSettle();
      expect(tester.getSize(cat).width, 48);
      expect(tester.takeException(), isNull);
    }
  });

  for (final elevated in [false, true]) {
    testWidgets('Recovery prompts only for TUN (elevated=$elevated)', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = _RecoveryBackend(
        elevated ? 'tun_ledger' : 'local_ledger',
      );
      await tester.pumpWidget(_buildTestApp(backend));
      await tester.pumpAndSettle();
      if (elevated) {
        for (final consent in [false, true]) {
          await tester.tap(find.text('检查网络残留').first);
          await tester.pumpAndSettle();
          expect(find.textContaining('chengliu-helper.exe'), findsOneWidget);
          expect(backend.checks, 0);
          await tester.tap(find.text(consent ? '授权并检查' : '关闭').last);
          await tester.pumpAndSettle();
          expect(backend.checks, consent ? 1 : 0);
        }
      } else {
        await tester.tap(find.text('重新检查').first);
        await tester.pumpAndSettle();
        expect(backend.checks, 1);
        expect(find.text('授权并检查'), findsNothing);
      }
    });
  }

  testWidgets('One click connects TUN without an app dialog', (tester) async {
    tester.view.physicalSize = const Size(1080, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final backend = FakeClientBackend(
      initial: FakeClientBackend.createSampleConnectedSnapshot(
        phase: ConnectionPhase.disconnected,
        preferences: const UserPreferences(proxyMode: ProxyMode.tun),
      ),
    );
    await tester.pumpWidget(_buildTestApp(backend));
    await tester.pumpAndSettle();
    await tester.tap(find.text('连接').first);
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
    expect(backend.connectCount, 1);
    expect((await backend.getSnapshot()).activeProxyMode, ProxyMode.tun);
  });

  testWidgets('Tray connects without opening a window', (tester) async {
    final backend = FakeClientBackend(
      initial: FakeClientBackend.createSampleConnectedSnapshot(
        phase: ConnectionPhase.disconnected,
      ),
    );
    final ctrl = ClientController(backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    final host = DesktopHost(
      controller: ctrl,
      navigatorKey: GlobalKey<NavigatorState>(),
    );
    host.onTrayMenuItemClick(MenuItem(key: 'toggle_power', label: '连接'));
    await tester.pump();
    expect(backend.connectCount, 1);
    expect(ctrl.currentSnapshot.phase, ConnectionPhase.connected);
  });

  testWidgets('TUN reconnect fallback requires local consent', (tester) async {
    tester.view.physicalSize = const Size(1080, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final backend = FakeClientBackend(
      initial: FakeClientBackend.createSampleConnectedSnapshot(
        phase: ConnectionPhase.disconnected,
        preferences: const UserPreferences(proxyMode: ProxyMode.tun),
      ),
    );
    await tester.pumpWidget(_buildTestApp(backend));
    await tester.pumpAndSettle();
    for (final consent in [false, true]) {
      final context = tester.element(find.text('连接').first);
      final ctrl = ProviderScope.containerOf(
        context,
        listen: false,
      ).read(clientControllerProvider.notifier);
      final result = confirmConnection(
        context,
        ctrl,
        ctrl.currentSnapshot.activeProfile!,
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('chengliu-helper.exe'), findsOneWidget);
      expect(find.text('授权并连接'), findsOneWidget);
      await tester.tap(find.text('改用本地代理'));
      await tester.pumpAndSettle();
      expect(find.text('准备启动本地代理'), findsOneWidget);
      await tester.tap(find.text(consent ? '启动本地代理' : '取消'));
      await tester.pumpAndSettle();
      await result;
      expect(backend.connectCount, consent ? 1 : 0);
      expect(
        (await backend.getSnapshot()).preferences.proxyMode,
        consent ? ProxyMode.localProxy : ProxyMode.tun,
      );
    }
  });

  for (final saveFailure in [true, false]) {
    testWidgets(
      'Mode switch offers opt-in recovery on ${saveFailure ? "failed save" : "cancelled UAC"}',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 740);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final backend = _FailedModeBackend()
          ..failSave = saveFailure
          ..denyElevation = !saveFailure;
        await tester.pumpWidget(_buildTestApp(backend));
        await tester.pumpAndSettle();
        await tester.tap(find.text('全局网卡（TUN）'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('断开并切换'));
        await tester.pumpAndSettle();
        expect(backend.connectCount, 0);
        expect(
          (await backend.getSnapshot()).phase,
          ConnectionPhase.disconnected,
        );
        expect(find.text('恢复原模式'), findsOneWidget);
        expect(find.text('保持断开'), findsOneWidget);
        backend.failSave = false;
        await tester.tap(find.text('恢复原模式'));
        await tester.pumpAndSettle();
        expect(backend.connectCount, 1);
        expect(
          (await backend.getSnapshot()).activeProxyMode,
          ProxyMode.localProxy,
        );
        expect(find.text('恢复原模式'), findsNothing);
      },
    );
  }

  testWidgets('TUN switch preview honors bypass preferences and cancel', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final backend = FakeClientBackend(
      initial: FakeClientBackend.createSampleConnectedSnapshot(
        preferences: const UserPreferences(
          proxyMode: ProxyMode.tun,
          bypassLocalAddresses: false,
        ),
      ),
    );
    await tester.pumpWidget(_buildTestApp(backend));
    await tester.pumpAndSettle();
    await tester.tap(find.text('本地代理'));
    await tester.pumpAndSettle();
    expect(find.textContaining('不添加本地和局域网绕过规则'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect((await backend.getSnapshot()).activeProxyMode, ProxyMode.tun);
    expect(backend.connectCount, 0);
  });

  testWidgets(
    'Real session delay UI keeps manual choice and selects the fastest successful result on request',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = FakeClientBackend();
      await tester.pumpWidget(_buildTestApp(backend));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('节点'));
      await tester.pumpAndSettle();
      expect(backend.probeCount, 0);
      await tester.tap(find.text('测试延迟'));
      await tester.pumpAndSettle();
      expect(find.text('50 ms'), findsNWidgets(2));
      expect((await backend.getSnapshot()).activeNode, '香港 01');
      await tester.tap(find.text('测速并优选'));
      await tester.pumpAndSettle();
      expect((await backend.getSnapshot()).activeNode, '香港 02');
      backend.delays.clear();
      await tester.tap(find.text('测速并优选'));
      await tester.pumpAndSettle();
      expect(find.textContaining('没有节点返回延迟'), findsOneWidget);
      expect((await backend.getSnapshot()).activeNode, '香港 02');
    },
  );

  testWidgets(
    'Failed auto-import after login discards the temporary session',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final backend = FakeClientBackend()
        ..failStageRules = const ClientError(
          code: 'rule_set_partial_failure',
          stage: 'rule_stage',
          retryable: true,
          userMessage: '规则集下载失败',
        );
      await tester.pumpWidget(_buildTestApp(backend));
      await tester.pumpAndSettle();
      await tester.tap(find.text('登录账号').first);
      await tester.pumpAndSettle();
      final fields = find.descendant(
        of: find.byType(Dialog),
        matching: find.byType(TextField),
      );
      expect(fields, findsNWidgets(2));
      expect(find.text('中心地址'), findsNothing);
      await tester.enterText(fields.at(0), 'alice');
      await tester.enterText(fields.at(1), ' test ');
      await tester.tap(find.text('登录并获取配置'));
      await tester.pumpAndSettle();
      expect(backend.lastLoginBaseUrl, defaultPortalBaseUrl);
      expect(find.text('导入预览'), findsNothing);
      expect(find.text('检查完成'), findsNothing);
      expect(backend.stageCount, 1);
      expect(backend.commitCount, 0);
      expect(backend.discardedLogin, 'prv-sbm');
    },
  );

  testWidgets(
    'Account registration uses default gateway, accepts invitation and explains review',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = FakeClientBackend();
      await tester.pumpWidget(_buildTestApp(backend));
      await tester.pumpAndSettle();
      await tester.tap(find.text('登录账号').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('注册账号'));
      await tester.pumpAndSettle();
      final fields = find.descendant(
        of: find.byType(Dialog),
        matching: find.byType(TextField),
      );
      expect(fields, findsNWidgets(5));
      for (final pair in [
        'alice',
        '中文昵称',
        ' test-invite ',
        ' test1234 ',
        ' test1234 ',
      ].indexed) {
        await tester.enterText(fields.at(pair.$1), pair.$2);
      }
      await tester.ensureVisible(find.text('提交注册'));
      await tester.tap(find.text('提交注册'));
      await tester.pumpAndSettle();
      expect(backend.lastRegisterBaseUrl, defaultPortalBaseUrl);
      expect(backend.invitation, 'test-invite');
      expect(backend.loginCount, 0);
      expect(find.textContaining('等待管理员审核'), findsOneWidget);
      expect(fields, findsNWidgets(2));
      expect(tester.widget<TextField>(fields.at(1)).controller!.text, isEmpty);
    },
  );

  testWidgets('SBM notice, usage, devices and logout', (tester) async {
    tester.view.physicalSize = const Size(1080, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final backend = FakeClientBackend(
      initial: FakeClientBackend.createSampleConnectedSnapshot(portal: true),
    );
    await tester.pumpWidget(_buildTestApp(backend));
    await tester.pumpAndSettle();
    Future<void> press(String text) async {
      await tester.ensureVisible(find.text(text));
      await tester.tap(find.text(text));
      await tester.pumpAndSettle();
    }

    Future<void> close() async {
      await tester.tap(
        find.descendant(
          of: find.byType(Dialog),
          matching: find.byTooltip('关闭'),
        ),
      );
      await tester.pumpAndSettle();
    }

    expect(find.text('今晚维护窗口'), findsOneWidget);
    await press('查看公告');
    expect(find.text('系统公告'), findsOneWidget);
    await close();
    await press('流量历史');
    expect(find.text('合计 4 KiB'), findsOneWidget);
    expect(backend.historyDays, 7);
    await press('近 30 天');
    expect(backend.historyDays, 30);
    expect(find.text('测试服务器'), findsOneWidget);
    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpAndSettle();
    await close();
    await press('登录设备');
    expect(find.text('当前设备'), findsOneWidget);
    expect(find.text('下线'), findsOneWidget);
    await press('下线');
    await press('确认下线');
    expect(backend.revoked, isTrue);
    expect(find.text('测试浏览器'), findsNothing);
    await close();
    await press('退出登录');
    await press('确认退出');
    expect(backend.loggedOut, isTrue);
    expect(find.text('登录并获取配置'), findsOneWidget);
    expect(find.byType(CapCat), findsOneWidget);
    expect(find.text('今晚维护窗口'), findsNothing);
    final before = backend.syncCount;
    await tester.pump(const Duration(minutes: 16));
    expect(backend.syncCount, before);
  });

  test(
    'Portal preserves large byte counts and distinguishes unlimited traffic',
    () {
      final account = PortalOverview.fromJson({
        'account': {
          'user_name': 'alice',
          'display_name': '',
          'groups': [],
          'limit_bytes': '0',
          'used_bytes': '18446744073709551616',
          'remaining_bytes': null,
        },
        'nodes': [],
      });
      expect(account.usage, isNull);
      expect(account.unlimited, isTrue);
      expect(account.used, BigInt.one << 64);
      expect(PortalOverview.bytes(account.used), '16 EiB');
      expect(PortalOverview.bytes(BigInt.from(10240)), '10 KiB');
      expect(
        const UserPreferences(
          portalAutoSave: true,
        ).copyWith(highContrast: true).toJson()['portal_auto_save'],
        isTrue,
      );
      expect(UserPreferences.fromJson({}).portalAutoSave, isFalse);
    },
  );

  testWidgets(
    'SBM quota, timer, node status, expired session and narrow layout',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = FakeClientBackend(
        initial: FakeClientBackend.createSampleConnectedSnapshot(portal: true),
      );
      await tester.pumpWidget(_buildTestApp(backend));
      await tester.pumpAndSettle();
      expect(find.text('账号 · 测试用户 · alice'), findsOneWidget);
      expect(find.text('剩余 8 GiB'), findsOneWidget);
      expect(find.text('本期已用 2 GiB / 10 GiB'), findsOneWidget);
      expect(find.text('长期有效'), findsOneWidget);
      expect(find.text('用户组 研发组'), findsOneWidget);
      expect(find.text('配置有更新'), findsOneWidget);
      expect(backend.syncCount, 1);
      await tester.tap(find.text('可用节点 1/2'));
      await tester.pumpAndSettle();
      expect(find.text('香港中心 · HK-1'), findsOneWidget);
      expect(find.text('状态超时'), findsOneWidget);
      await tester.pump(const Duration(minutes: 15));
      await tester.pumpAndSettle();
      expect(backend.syncCount, 2);
      tester.view.physicalSize = const Size(390, 844);
      await tester.pumpAndSettle();
      expect(find.text('账号可用节点'), findsOneWidget);
      backend.sessionExpired = true;
      await tester.tap(find.text('同步'));
      await tester.pumpAndSettle();
      expect(find.text('重新登录'), findsOneWidget);
      expect(find.text('香港中心 · HK-1'), findsNothing);
      await tester.tap(find.text('重新登录'));
      await tester.pumpAndSettle();
      expect(find.text('重新登录账号'), findsOneWidget);
      expect(find.text('https://config.example.invalid'), findsOneWidget);
      expect(find.text('切换网关'), findsNothing);
    },
  );

  testWidgets(
    'Account login uses default gateway, retries and previews before saving',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = FakeClientBackend();
      await tester.pumpWidget(_buildTestApp(backend));
      await tester.pumpAndSettle();
      await tester.tap(find.text('登录账号').first);
      await tester.pumpAndSettle();
      final fields = find.descendant(
        of: find.byType(Dialog),
        matching: find.byType(TextField),
      );
      expect(fields, findsNWidgets(2));
      expect(find.text('中心地址'), findsNothing);
      expect(
        find.descendant(
          of: find.byType(Dialog),
          matching: find.byType(Scrollbar),
        ),
        findsOneWidget,
      );
      expect(tester.widget<TextField>(fields.at(1)).obscureText, isTrue);
      await tester.enterText(fields.at(0), ' alice ');
      await tester.enterText(fields.at(1), 'wrong');
      await tester.tap(find.text('登录并获取配置'));
      await tester.pumpAndSettle();
      expect(backend.loginCount, 1);
      expect(backend.lastLoginBaseUrl, defaultPortalBaseUrl);
      expect(find.text('用户名或密码错误'), findsOneWidget);
      expect(tester.widget<TextField>(fields.at(1)).controller!.text, isEmpty);
      await tester.tap(
        find.descendant(of: find.byType(Dialog), matching: find.text('全局代理')),
      );
      await tester.pumpAndSettle();
      await tester.enterText(fields.at(1), ' test ');
      await tester.tap(find.text('登录并获取配置'));
      await tester.pumpAndSettle();
      expect(backend.loginCount, 2);
      expect(backend.loginRouting, 'global');
      expect(find.text('导入预览'), findsNothing);
      expect(find.text('检查完成'), findsNothing);
      expect(backend.stageCount, 1);
      expect(backend.commitCount, 1);
      expect(find.text('已连接'), findsOneWidget);
      final snapshot = await backend.getSnapshot();
      expect(snapshot.profiles.any((p) => p.name == '澄流账号 · alice'), isTrue);
    },
  );

  testWidgets(
    'U01 & U02: Desktop 1080x740 five pages, search, filter, and high contrast',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final backend = FakeClientBackend();
      await tester.pumpWidget(_buildTestApp(backend));
      await tester.pumpAndSettle();

      // Overview renders core status, nodes, traffic, and recent logs
      expect(find.text('连接概览'), findsOneWidget);
      expect(find.text('已连接'), findsOneWidget);
      expect(find.text('实时流量'), findsOneWidget);
      expect(find.text('最近事件'), findsOneWidget);
      expect(find.text('节点列表'), findsOneWidget);

      // Search & protocol filter in sidebar
      await tester.enterText(find.byType(TextField), '03');
      await tester.pumpAndSettle();
      expect(find.text('香港 03'), findsOneWidget);
      expect(find.text('香港 02'), findsNothing);

      // Clear search and navigate to Nodes page
      await tester.enterText(find.byType(TextField), '');
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('节点'));
      await tester.pumpAndSettle();
      expect(find.text('节点选择'), findsOneWidget);

      // Navigate to Profiles page
      await tester.tap(find.byTooltip('配置'));
      await tester.pumpAndSettle();
      expect(find.text('配置管理'), findsOneWidget);
      expect(find.text('当前配置包含 HTTP 来源'), findsNothing);
      expect(find.text('含 HTTP 规则'), findsNothing);

      // Navigate to Logs page
      await tester.tap(find.byTooltip('日志'));
      await tester.pumpAndSettle();
      expect(find.text('运行日志'), findsAtLeastNWidgets(1));
      expect(find.text('复制日志摘要'), findsOneWidget);

      // Navigate to Settings page and toggle High Contrast (U02)
      await tester.tap(find.byTooltip('设置'));
      await tester.pumpAndSettle();
      expect(find.text('黑曜金高对比度'), findsOneWidget);
      expect(find.text('代理核心组件（sing-box）'), findsOneWidget);

      await tester.tap(find.text('高对比度'));
      await tester.pumpAndSettle();
      final ctx = tester.element(find.text('黑曜金高对比度'));
      expect(ctx.orbit.appBg, OrbitColorTokens.highContrast.appBg);
    },
  );

  testWidgets(
    'W02: Live node switch confirmation modal and disconnect rate placeholder',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final backend = FakeClientBackend();
      await tester.pumpWidget(_buildTestApp(backend));
      await tester.pumpAndSettle();

      // Click another node in sidebar -> shows interrupt confirmation modal
      await tester.tap(find.text('香港 02'));
      await tester.pumpAndSettle();
      expect(find.text('切换到「香港 02」？'), findsOneWidget);

      // Confirm switch -> updates to 香港 02
      await tester.tap(find.text('确认切换'));
      await tester.pumpAndSettle();
      expect(find.textContaining('香港 02'), findsAtLeastNWidgets(2));

      // Disconnect -> traffic metrics display '—' (never 0.00)
      await tester.tap(find.text('断开连接'));
      await tester.pumpAndSettle();
      expect(find.text('已断开'), findsOneWidget);
      expect(find.text('—'), findsAtLeastNWidgets(2));
    },
  );

  testWidgets(
    'U01 & U02: Responsive 759/760 switch and 390x844 mobile hides desktop settings',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final mobileSnap = FakeClientBackend.createSampleConnectedSnapshot(
        capabilities: const PlatformCapabilities(
          supportsTun: true,
          supportsLiveSelect: true,
          supportsTraffic: true,
          canInstallCore: false,
          supportsTray: false,
        ),
      );
      final backend = FakeClientBackend(initial: mobileSnap);
      await tester.pumpWidget(_buildTestApp(backend));
      await tester.pumpAndSettle();

      // Compact bottom nav visible
      expect(find.text('概览'), findsOneWidget);
      expect(find.text('节点'), findsOneWidget);
      expect(find.text('设置'), findsOneWidget);

      // Open mobile node drawer
      await tester.tap(find.byTooltip('打开节点列表'));
      await tester.pumpAndSettle();
      expect(find.text('节点列表'), findsOneWidget);

      // Close drawer
      await tester.tap(find.byTooltip('关闭节点列表'));
      await tester.pumpAndSettle();

      // Mobile settings must NOT show desktop-only EXE install or tray close settings (U01)
      await tester.tap(find.text('设置'));
      await tester.pumpAndSettle();
      expect(find.text('代理核心组件（sing-box）'), findsNothing);
      expect(find.text('关闭窗口时'), findsNothing);
      expect(find.textContaining('移动端模式'), findsOneWidget);

      // Resize across 759 -> 760 breakpoint without losing state (U02)
      tester.view.physicalSize = const Size(760, 620);
      await tester.pumpAndSettle();
      expect(find.byTooltip('概览'), findsOneWidget);
      expect(find.text('节点列表'), findsOneWidget);
    },
  );

  testWidgets(
    'LocalProxy Rule/Global/Direct live switching, system proxy toggle, TUN switch modal, and port settings',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final backend = FakeClientBackend();
      await tester.pumpWidget(_buildTestApp(backend));
      await tester.pumpAndSettle();

      // Default desktop mode: LocalProxy · Rule on port 3067 with System Proxy on
      expect(find.text('本地代理'), findsOneWidget);
      expect(find.text('全局网卡（TUN）'), findsOneWidget);
      expect(find.text('127.0.0.1:3067'), findsOneWidget);
      expect(find.text('系统代理已开启'), findsOneWidget);
      expect(find.text('本地代理 · 规则 :3067'), findsOneWidget);

      // Live switch Rule -> Global without reconnecting
      await tester.tap(find.text('全局模式'));
      await tester.pumpAndSettle();
      expect(find.text('全局代理'), findsOneWidget);
      expect(find.text('本地代理 · 全局 :3067'), findsOneWidget);
      expect(
        (await backend.getSnapshot()).activeRoutingMode,
        LocalProxyRoutingMode.global,
      );

      // Live switch Global -> Direct without reconnecting
      await tester.tap(find.text('直连模式'));
      await tester.pumpAndSettle();
      expect(find.text('直连代理'), findsOneWidget);
      expect(find.text('本地代理 · 直连 :3067'), findsOneWidget);
      expect(
        (await backend.getSnapshot()).activeRoutingMode,
        LocalProxyRoutingMode.direct,
      );

      // Toggle Windows System Proxy off live
      await tester.tap(find.bySemanticsLabel('Windows 系统代理'));
      await tester.pumpAndSettle();
      expect(find.text('系统代理已关闭'), findsOneWidget);
      expect((await backend.getSnapshot()).systemProxyActive, isFalse);

      // Switch LocalProxy -> TUN while connected shows confirmation modal
      await tester.tap(find.text('全局网卡（TUN）'));
      await tester.pumpAndSettle();
      expect(find.text('切换到全局网卡（TUN）？'), findsOneWidget);
      await tester.tap(find.text('断开并切换'));
      await tester.pumpAndSettle();
      expect(find.text('虚拟网卡 DesignDemo'), findsOneWidget);
      expect((await backend.getSnapshot()).activeProxyMode, ProxyMode.tun);

      // Update local proxy port in Settings
      await tester.tap(find.byTooltip('设置'));
      await tester.pumpAndSettle();
      expect(find.text('代理与网络'), findsOneWidget);
      final portField = find.descendant(
        of: find.byType(SingleChildScrollView),
        matching: find.byType(TextField),
      );
      await tester.enterText(portField, '7890');
      await tester.tap(find.text('应用'));
      await tester.pumpAndSettle();
      expect((await backend.getSnapshot()).preferences.localProxyPort, 7890);

      // Connect directly with the saved local proxy port.
      await tester.tap(find.byTooltip('概览'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('断开连接'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('本地代理'));
      await tester.pumpAndSettle();
      final before = backend.connectCount;
      await tester.tap(find.text('连接'));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
      expect(backend.connectCount, before + 1);
      expect(find.text('已连接'), findsOneWidget);
      expect(find.text('127.0.0.1:7890'), findsOneWidget);
    },
  );

  testWidgets(
    'HTTP URL import, HTTP profile refresh, and Profiles page do not prompt risk warnings',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final backend = FakeClientBackend();
      await tester.pumpWidget(_buildTestApp(backend));
      await tester.pumpAndSettle();

      // 1. Manual import entry points are disabled across the app
      expect(find.text('添加配置'), findsNothing);
      expect(find.text('从订阅链接导入'), findsNothing);
      expect(find.text('从本地 JSON 文件导入'), findsNothing);

      // 2. Profiles page: HTTP profile refreshes and saves directly without preview or risk modal
      await tester.tap(find.byTooltip('配置'));
      await tester.pumpAndSettle();
      expect(find.text('当前配置包含 HTTP 来源'), findsNothing);
      expect(find.text('含 HTTP 规则'), findsNothing);
      expect(find.text('HTTP 订阅'), findsOneWidget);

      await tester.tap(find.text('立即更新'));
      await tester.pumpAndSettle();
      expect(find.text('确认刷新明文来源'), findsNothing);
      expect(find.text('了解风险并预览'), findsNothing);
      expect(find.text('更新预览'), findsNothing);
      expect(find.text('检查完成'), findsNothing);
      expect(backend.stageCount, 1);
      expect(backend.commitCount, 1);
    },
  );

  testWidgets(
    'Top-right title bar displays logged-in username and logout button across all pages',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // Non-portal profile must not show top-right logout button or username
      final nonPortal = FakeClientBackend();
      await tester.pumpWidget(
        KeyedSubtree(
          key: const ValueKey('non-portal'),
          child: _buildTestApp(nonPortal),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('退出登录'), findsNothing);
      expect(find.text('alice'), findsNothing);

      // Portal profile shows username and logout button on every page
      final backend = FakeClientBackend(
        initial: FakeClientBackend.createSampleConnectedSnapshot(portal: true),
      );
      await tester.pumpWidget(
        KeyedSubtree(
          key: const ValueKey('portal'),
          child: _buildTestApp(backend),
        ),
      );
      await tester.pumpAndSettle();

      for (final tooltip in ['概览', '节点', '配置', '日志', '设置']) {
        await tester.tap(find.byTooltip(tooltip));
        await tester.pumpAndSettle();
        expect(find.text('alice'), findsOneWidget);
        expect(find.text('退出登录'), findsOneWidget);
      }

      // Click top-right logout button from Settings page -> confirm -> hides username & button
      await tester.tap(find.text('退出登录'));
      await tester.pumpAndSettle();
      expect(find.text('退出登录？'), findsOneWidget);
      await tester.tap(find.text('确认退出'));
      await tester.pumpAndSettle();

      expect(backend.loggedOut, isTrue);
      expect(find.text('alice'), findsNothing);
      expect(find.text('退出登录'), findsNothing);
      expect(find.text('已退出登录'), findsOneWidget);
      expect(find.text('登录并获取配置'), findsOneWidget);
      expect(find.byType(CapCat), findsOneWidget);
      expect(find.byTooltip('设置'), findsNothing);
    },
  );

  testWidgets(
    'SBM portal routing strategy switch, rules manifest dialog, and link routing selection',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final backend = FakeClientBackend(
        initial: FakeClientBackend.createSampleConnectedSnapshot(portal: true),
      );
      await tester.pumpWidget(_buildTestApp(backend));
      await tester.pumpAndSettle();

      // Displays inherited routing strategy and ready badge
      expect(find.text('分流方式 · 默认分流（智能分流）'), findsOneWidget);
      expect(find.text('分流规则可用'), findsOneWidget);

      // Open rules manifest modal and verify rule file list
      await tester.ensureVisible(find.text('规则明细'));
      await tester.tap(find.text('规则明细'));
      await tester.pumpAndSettle();
      expect(find.text('分流规则明细'), findsOneWidget);
      expect(find.text('国内域名 (geosite-cn)'), findsOneWidget);
      expect(find.text('国内 IP (geoip-cn)'), findsOneWidget);
      expect(find.text('广告拦截 (ads)'), findsOneWidget);
      await tester.tap(find.text('知道了'));
      await tester.pumpAndSettle();

      // Switch routing mode to global -> auto stages & saves without preview modal
      await tester.ensureVisible(find.text('全局代理'));
      await tester.tap(find.text('全局代理'));
      await tester.pumpAndSettle();
      expect(find.text('更新预览'), findsNothing);
      expect(find.text('检查完成'), findsNothing);
      expect(backend.stageCount, 1);
      expect(backend.commitCount, 1);
      expect(backend.selectedRouting, 'global');

      // Open subscription link dialog and select routing=cn before creating
      await tester.ensureVisible(find.text('订阅链接'));
      await tester.tap(find.text('订阅链接'));
      await tester.pumpAndSettle();
      final modalCn = find.descendant(
        of: find.byType(Dialog),
        matching: find.text('智能分流'),
      );
      await tester.ensureVisible(modalCn);
      await tester.tap(modalCn);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('生成订阅链接'));
      await tester.tap(find.text('生成订阅链接'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认生成'));
      await tester.pumpAndSettle();
      expect(backend.lastLinkRouting, 'cn');
    },
  );
}
