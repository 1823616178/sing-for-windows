import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengliu/main.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/models/portal.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:chengliu/state/portal_controller.dart';
import 'package:chengliu/theme/orbit_theme.dart';
import 'package:chengliu/widgets/workbench_shell.dart';
import 'fake_client_backend.dart';

class _Events extends FakeClientBackend {
  final events = StreamController<Map<String, dynamic>>.broadcast();
  int opens = 0;
  bool failFirst = false;
  @override
  Stream<Map<String, dynamic>> subscribeEvents() {
    opens++;
    return failFirst && opens == 1 ? const Stream.empty() : events.stream;
  }
}

class _LockedHistory extends FakeClientBackend {
  _LockedHistory({required super.initial});

  bool locked = true;

  @override
  Future<AppSnapshot> clearLogs() async {
    if (locked) {
      throw const ClientError(
        code: 'storage',
        stage: 'storage',
        retryable: true,
        userMessage: '无法删除启动诊断记录',
      );
    }
    return super.clearLogs();
  }
}

class _Pending extends FakeClientBackend {
  @override
  Future<PortalOverview> portalOverview(String profileId) async =>
      PortalOverview.fromJson({
        'account': {
          'user_name': 'a',
          'display_name': '',
          'groups': [],
          'limit_bytes': '0',
          'used_bytes': '0',
          'config_ready': false,
          'config_blocked_reason': 'node_pending',
        },
        'nodes': [
          {
            'server_id': 'hk',
            'server_name': 'HK',
            'inbound_tag': 'in',
            'protocol': 'tuic',
            'status': 'pending',
            'enabled': true,
          },
        ],
      });
}

Future<ClientController> start(WidgetTester t, FakeClientBackend b) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = const Size(1080, 740);
  addTearDown(t.view.reset);
  await t.pumpWidget(
    ProviderScope(
      overrides: [clientBackendProvider.overrideWithValue(b)],
      child: const ChengliuApp(enableDesktopHost: false),
    ),
  );
  await t.pumpAndSettle();
  return ProviderScope.containerOf(
    t.element(find.byType(ChengliuApp)),
  ).read(clientControllerProvider.notifier);
}

Future<void> press(WidgetTester t, Finder f) async {
  await t.ensureVisible(f);
  await t.pumpAndSettle();
  await t.tap(f);
  await t.pumpAndSettle();
}

void main() {
  testWidgets('recover closed stream and freeze log view until resume', (
    t,
  ) async {
    final backend = _Events()..failFirst = true;
    final c = await start(t, backend);
    await t.pump(const Duration(seconds: 2));
    expect(backend.opens, 2);
    c.setPage(NavPage.logs);
    await t.pumpAndSettle();
    await press(t, find.text('暂停滚动'));
    backend.events.add({
      'kind': 'log_appended',
      'seq': 101,
      'entry': {'seq': 101, 'message': '新事件'},
    });
    await t.pumpAndSettle();
    expect(find.text('新事件'), findsNothing);
    await press(t, find.text('继续滚动 · 1 条新日志'));
    expect(find.text('新事件'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    await backend.events.close();
  });
  testWidgets('profile rename can cancel, reopen and submit', (t) async {
    final c = await start(t, FakeClientBackend());
    c.setPage(NavPage.profiles);
    await t.pumpAndSettle();
    for (final label in ['取消', '保存']) {
      await press(t, find.byTooltip('更多操作'));
      await press(t, find.text('重命名'));
      await t.enterText(find.byType(TextFormField), '新名字');
      await press(t, find.text(label));
      expect(t.takeException(), isNull);
    }
  });
  testWidgets('portal actions and sensitive confirmations', (t) async {
    final b = FakeClientBackend(
      initial: FakeClientBackend.createSampleConnectedSnapshot(portal: true),
    );
    await start(t, b);
    Future<void> tap(String s) => press(t, find.text(s).last);
    Future<void> close() => press(
      t,
      find.descendant(of: find.byType(Dialog), matching: find.byTooltip('关闭')),
    );
    final fields = find.descendant(
      of: find.byType(Dialog),
      matching: find.byType(TextField),
    );
    await tap('个人统计');
    expect(find.text('当前时段 · 3 KiB'), findsOneWidget);
    expect(find.text('上一时段 · 2 KiB'), findsOneWidget);
    expect(find.textContaining('本期增加 1 KiB'), findsOneWidget);
    expect(find.textContaining('23 次连接'), findsOneWidget);
    expect(find.textContaining('上报延迟'), findsOneWidget);
    await close();
    await tap('订阅链接');
    await tap('生成订阅链接');
    expect(b.linked, isFalse);
    await tap('确认生成');
    expect(b.linked, isTrue);
    await tap('撤销链接');
    await tap('确认撤销');
    expect(b.linked, isFalse);
    await close();
    await tap('修改昵称');
    await t.enterText(fields.first, '小明');
    await tap('保存昵称');
    expect(b.nickname, '小明');
    await tap('修改密码');
    for (final (i, value) in ['old', 'example.123', 'example.123'].indexed) {
      await t.enterText(fields.at(i), value);
    }
    await tap('确认改密并退出登录');
    expect(b.changed, isTrue);
    expect(find.text('登录并获取配置'), findsOneWidget);
  });
  testWidgets('activity fallback and rotation require explicit confirmation', (
    t,
  ) async {
    final b = FakeClientBackend(
      initial: FakeClientBackend.createSampleConnectedSnapshot(portal: true),
    );
    await start(t, b);
    Future<void> tap(String s) => press(t, find.text(s).last);
    Future<void> close() => press(
      t,
      find
          .descendant(of: find.byType(Dialog), matching: find.byTooltip('关闭'))
          .last,
    );
    await tap('账号记录');
    expect(find.text('重置节点密钥'), findsOneWidget);
    expect(find.textContaining('每 30 秒刷新'), findsOneWidget);
    await close();
    await tap('重置密钥');
    final field = find.descendant(
      of: find.byType(Dialog),
      matching: find.byType(TextField),
    );
    await tap('重置全部节点密钥');
    expect(b.rotations, 0);
    expect(t.widget<TextField>(field).obscureText, isTrue);
    await t.enterText(field, 'test-password');
    await tap('重置全部节点密钥');
    await tap('取消');
    expect(b.rotations, 0);
    expect(t.widget<TextField>(field).controller!.text, isEmpty);
    await t.enterText(field, 'test-password');
    await tap('重置全部节点密钥');
    await tap('确认重置');
    expect(b.rotations, 1);
    expect(find.textContaining('已提交密钥重置'), findsOneWidget);
    await close();
    await t.pump(const Duration(seconds: 35));
    expect(b.rotations, 1);
    expect(t.takeException(), isNull);
  });
  testWidgets('sidebar search, node mapping, server scope and probe sorting', (
    t,
  ) async {
    final b = FakeClientBackend(
      initial: FakeClientBackend.createSampleConnectedSnapshot(portal: true),
    );
    final c = await start(t, b);
    await t.enterText(find.byType(TextField).first, 'VLESS');
    await t.pumpAndSettle();
    expect(find.text('香港 03'), findsNothing);
    await press(t, find.byTooltip('清除搜索'));
    expect(find.text('香港 03'), findsOneWidget);
    c.setPage(NavPage.nodes);
    await t.pumpAndSettle();
    expect(find.textContaining('推荐线路 ·'), findsOneWidget);
    await press(t, find.byTooltip('仅使用此地区节点 · 香港中心'));
    expect(find.textContaining('仅使用此地区节点 · hk'), findsOneWidget);
    expect(b.requestedServer, 'hk');
    expect(find.text('更新预览'), findsOneWidget);
    expect(find.text('密码'), findsNothing);
    await press(
      t,
      find.descendant(of: find.byType(Dialog), matching: find.byTooltip('关闭')),
    );
    await press(t, find.text('测试延迟'));
    await press(t, find.text('按延迟排序'));
    expect(
      t.getTopLeft(find.text('香港 02').last).dx,
      lessThan(t.getTopLeft(find.text('香港 01').last).dx),
    );
    expect((await b.getSnapshot()).activeNode, '香港 01');
  });
  testWidgets('pending nodes skip download', (t) async {
    final b = _Pending();
    final client = ClientController(b);
    addTearDown(client.dispose);
    final c = PortalController(b, client, 'id', 1);
    await t.pump();
    expect(b.syncCount, 0);
    c.dispose();
  });
  testWidgets('desktop captions at minimum width', (t) async {
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    for (final portal in [false, true]) {
      for (final w in [720, 759, 760]) {
        t.view.physicalSize = Size(w.toDouble(), 560);
        await t.pumpWidget(
          ProviderScope(
            key: ValueKey((portal, w)),
            overrides: [
              clientBackendProvider.overrideWithValue(
                FakeClientBackend(
                  initial: FakeClientBackend.createSampleConnectedSnapshot(
                    portal: portal,
                  ),
                ),
              ),
            ],
            child: MaterialApp(
              theme: buildOrbitTheme(highContrast: false),
              home: const WorkbenchShell(),
            ),
          ),
        );
        await ProviderScope.containerOf(
          t.element(find.byType(WorkbenchShell)),
        ).read(clientControllerProvider.notifier).initialize();
        // The desktop frame has a continuously moving car.
        await t.pump();
        await t.pump(const Duration(milliseconds: 350));
        expect(find.byTooltip('关闭'), findsOneWidget);
        expect(find.byTooltip('最小化'), findsOneWidget);
        if (portal) {
          expect(find.text('alice'), findsOneWidget);
          expect(find.text('退出登录'), findsOneWidget);
        }
      }
    }
  });
  for (final size in [
    const Size(1080, 740),
    const Size(720, 560),
    const Size(390, 844),
  ]) {
    testWidgets('large text all pages $size', (t) async {
      final c = await start(
        t,
        FakeClientBackend(
          initial: FakeClientBackend.createSampleConnectedSnapshot(
            portal: true,
          ),
        ),
      );
      t.view.physicalSize = size;
      t.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      for (final page in NavPage.values) {
        c.setPage(page);
        await t.pumpAndSettle();
      }
    });
  }
  testWidgets('unauthenticated welcome view renders and switches modes cleanly', (
    t,
  ) async {
    final b = FakeClientBackend(initial: AppSnapshot.empty());
    await start(t, b);
    expect(find.text('账号登录'), findsOneWidget);
    expect(find.text('本机故障记录'), findsOneWidget);
    expect(find.text('登录并获取配置'), findsOneWidget);
    expect(find.text('中心地址'), findsNothing);
    expect(find.byType(Scrollbar), findsAtLeastNWidgets(1));
    expect(find.text('实时流量'), findsNothing);
    expect(find.text('节点列表'), findsNothing);
    // Switch to register mode via segmented control
    await press(t, find.text('注册账号'));
    expect(find.text('提交注册'), findsOneWidget);
    // Toggle password visibility
    await press(t, find.byTooltip('显示密码').first);
    expect(find.byTooltip('隐藏密码'), findsOneWidget);
    // Responsive short desktop & narrow large text check on welcome view (with Scrollbar)
    for (final size in [const Size(1080, 420), const Size(390, 480)]) {
      t.view.physicalSize = size;
      await t.pumpAndSettle();
      expect(find.byType(Scrollbar), findsAtLeastNWidgets(1));
      await t.drag(
        find.byType(SingleChildScrollView).first,
        const Offset(0, -180),
      );
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    }
    t.view.physicalSize = const Size(390, 844);
    t.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
  });
  testWidgets(
    'logs page supports keyword filtering, counts and diagnostic history badge',
    (t) async {
      final c = await start(t, FakeClientBackend());
      c.setPage(NavPage.logs);
      await t.pumpAndSettle();
      expect(find.text('故障记录 · 仅存本机'), findsOneWidget);
      expect(find.text('规则来源含 HTTP，已确认本次快照'), findsOneWidget);
      await t.enterText(find.byType(TextField).last, 'HTTP');
      await t.pumpAndSettle();
      expect(find.text('规则来源含 HTTP，已确认本次快照'), findsOneWidget);
      expect(find.text('运行配置已通过检查'), findsNothing);
      await press(t, find.byTooltip('清除日志筛选'));
      expect(find.text('运行配置已通过检查'), findsOneWidget);
    },
  );

  testWidgets(
    'startup diagnostics survive rotation, filter by date and clear',
    (t) async {
      final snapshot = AppSnapshot.fromJson({
        'seq': 600,
        'phase': 'failed',
        'core': {'verified': true},
        'logs': [
          {'seq': 599, 'level': 'info', 'message': '最新运行事件'},
        ],
        'startup_diagnostics': [
          for (final day in [16, 15])
            {
              'seq': day,
              'timestamp_ms': DateTime(
                2026,
                12,
                day,
                9,
                10,
                11,
              ).millisecondsSinceEpoch,
              'level': 'error',
              'message': '启动失败记录 $day',
            },
        ],
      });
      final backend = _LockedHistory(initial: snapshot);
      final c = await start(t, backend);
      c.setPage(NavPage.logs);
      await t.pumpAndSettle();
      expect(find.text('最新运行事件'), findsOneWidget);
      expect(find.text('启动失败记录 16'), findsNothing);
      await press(t, find.text('故障记录'));
      expect(find.text('最新运行事件'), findsNothing);
      expect(find.text('2026-12-15'), findsOneWidget);
      await t.enterText(find.byType(TextField).last, '2026-12-16');
      await t.pumpAndSettle();
      expect(find.text('启动失败记录 15'), findsNothing);
      expect(find.text('启动失败记录 16'), findsOneWidget);
      String? copied;
      final messenger = t.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = call.arguments['text'] as String;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await press(t, find.text('复制故障记录'));
      expect(copied, '2026-12-16 09:10:11 [ERROR]\n启动失败记录 16');
      await press(t, find.byTooltip('清除日志筛选'));
      await press(t, find.text('暂停滚动'));
      await press(t, find.text('清空全部日志'));
      expect(find.textContaining('故障记录文件被占用'), findsOneWidget);
      expect(find.text('启动失败记录 16'), findsOneWidget);
      expect(find.text('继续滚动'), findsOneWidget);
      backend.locked = false;
      await press(t, find.text('清空全部日志'));
      expect(find.text('已清空运行日志和故障记录'), findsOneWidget);
      expect(find.text('暂无启动故障记录'), findsOneWidget);
      expect(find.text('暂停滚动'), findsOneWidget);
      expect(c.currentSnapshot.logs, isEmpty);
      expect(c.currentSnapshot.startupDiagnostics, isEmpty);
    },
  );

  testWidgets(
    'export previews unfiltered logs before opening the save dialog',
    (t) async {
      final backend = FakeClientBackend();
      final c = await start(t, backend);
      c.setPage(NavPage.logs);
      await t.pumpAndSettle();
      const channel = MethodChannel('plugins.flutter.io/file_selector');
      final messenger = t.binding.defaultBinaryMessenger;
      var calls = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls++;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await t.enterText(find.byType(TextField).last, 'HTTP');
      await t.pumpAndSettle();
      await press(t, find.text('导出日志'));
      expect(find.text('导出安全日志'), findsOneWidget);
      expect(find.text(await backend.exportSanitizedLogs()), findsOneWidget);
      await press(t, find.text('取消'));
      expect(calls, 0);
      await press(t, find.text('导出日志'));
      await press(t, find.text('另存为 TXT'));
      expect(calls, 1);
      expect(find.textContaining('已保存脱敏日志'), findsNothing);
      expect(find.text('规则来源含 HTTP，已确认本次快照'), findsOneWidget);
    },
  );

  testWidgets('readiness details remain available after a page change', (
    t,
  ) async {
    final c = await start(
      t,
      FakeClientBackend(
        initial: AppSnapshot.fromJson({
          'seq': 101,
          'phase': 'failed',
          'core': {'verified': true},
          'logs': [
            {
              'seq': 100,
              'timestamp_ms': DateTime(
                2026,
                12,
                16,
                21,
                12,
                22,
              ).millisecondsSinceEpoch,
              'level': 'error',
              'message':
                  'TUN 启动失败（Readiness / ReadinessTimeout）\n未通过 · 节点组接口 /proxies HTTP 403。等待 20150 ms，共检查 9 次。',
            },
          ],
        }),
      ),
    );
    c.setPage(NavPage.logs);
    await t.pumpAndSettle();
    await press(t, find.text('详情'));
    expect(find.text('错误详情'), findsOneWidget);
    expect(
      find.textContaining('2026-12-16 21:12:22', findRichText: true),
      findsWidgets,
    );
    expect(find.text('复制详情'), findsOneWidget);
    await press(t, find.text('关闭').last);
    expect(find.textContaining('/proxies HTTP 403'), findsOneWidget);
  });

  testWidgets('import modal choices and desktop inkwells use click cursor', (
    t,
  ) async {
    await start(t, FakeClientBackend());
    await press(t, find.text('添加配置').first);

    for (final label in ['登录账号获取配置', '从本地 JSON 文件导入', '从订阅链接导入']) {
      final inkWell = t.widget<InkWell>(
        find
            .ancestor(of: find.text(label), matching: find.byType(InkWell))
            .first,
      );
      expect(inkWell.mouseCursor, SystemMouseCursors.click);
    }

    // Close modal and verify sidebar node row uses click cursor too.
    await press(
      t,
      find.descendant(of: find.byType(Dialog), matching: find.byTooltip('关闭')),
    );
    final nodeInk = t.widget<InkWell>(
      find
          .ancestor(
            of: find.text('香港 02').first,
            matching: find.byType(InkWell),
          )
          .first,
    );
    expect(nodeInk.mouseCursor, SystemMouseCursors.click);
  });

  testWidgets(
    'tun service capability and dns recovery category drive UI copy',
    (t) async {
      final base = FakeClientBackend.createSampleConnectedSnapshot();
      final withService = AppSnapshot(
        seq: base.seq + 1,
        phase: ConnectionPhase.recoveryPending,
        reachability: base.reachability,
        core: base.core,
        activeProfileId: base.activeProfileId,
        profiles: base.profiles,
        controlApiHealthy: false,
        elapsedSecs: 0,
        trafficHistory: const [],
        logs: const [],
        recoveryItems: const [
          RecoveryItem(
            category: 'dns',
            identifier: 'nrpt:sing-box-1',
            description: '检测到残留的 Windows NRPT 隧道 DNS 策略规则',
            ownedBySession: true,
            modifiedExternally: false,
          ),
        ],
        preferences: base.preferences.copyWith(proxyMode: ProxyMode.tun),
        capabilities: const PlatformCapabilities(tunServiceInstalled: true),
      );
      await start(t, FakeClientBackend(initial: withService));
      expect(find.text('已免弹窗授权'), findsOneWidget);
      await press(t, find.text('查看详情').first);
      expect(find.textContaining('无需弹窗授权'), findsOneWidget);
      expect(find.text('授权并检查'), findsNothing);
      await press(t, find.text('关闭').last);
    },
  );
}
