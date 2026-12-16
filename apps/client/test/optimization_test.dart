import 'dart:async';
import 'package:flutter/material.dart';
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
    expect(find.text('重新登录'), findsOneWidget);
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
    await tap('账号活动');
    expect(find.text('轮换代理凭据'), findsOneWidget);
    expect(find.textContaining('每 30 秒刷新'), findsOneWidget);
    await close();
    await tap('轮换凭据');
    final field = find.descendant(
      of: find.byType(Dialog),
      matching: find.byType(TextField),
    );
    await tap('轮换全部代理凭据');
    expect(b.rotations, 0);
    expect(t.widget<TextField>(field).obscureText, isTrue);
    await t.enterText(field, 'test-password');
    await tap('轮换全部代理凭据');
    await tap('取消');
    expect(b.rotations, 0);
    expect(t.widget<TextField>(field).controller!.text, isEmpty);
    await t.enterText(field, 'test-password');
    await tap('轮换全部代理凭据');
    await tap('确认轮换');
    expect(b.rotations, 1);
    expect(find.textContaining('已提交轮换'), findsOneWidget);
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
    expect(find.textContaining('中心推荐 ·'), findsOneWidget);
    await press(t, find.byTooltip('仅导入此服务器 · 香港中心'));
    expect(find.textContaining('单服务器配置 · hk'), findsOneWidget);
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
    final c = PortalController(b, 'id', 1);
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
        await t.pumpAndSettle();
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
  testWidgets(
    'unauthenticated welcome view renders and switches modes cleanly',
    (t) async {
      final b = FakeClientBackend(initial: AppSnapshot.empty());
      await start(t, b);
      expect(find.text('SBM 用户门户'), findsOneWidget);
      expect(find.text('纯内存日志 · 零盘刷写'), findsOneWidget);
      expect(find.text('登录并获取配置'), findsOneWidget);
      expect(find.text('实时流量'), findsNothing);
      expect(find.text('节点列表'), findsNothing);
      // Switch to register mode via segmented control
      await press(t, find.text('注册账号'));
      expect(find.text('提交注册'), findsOneWidget);
      // Toggle password visibility
      await press(t, find.byTooltip('显示密码').first);
      expect(find.byTooltip('隐藏密码'), findsOneWidget);
      // Responsive narrow & large text check on welcome view
      t.view.physicalSize = const Size(390, 844);
      t.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    },
  );
  testWidgets(
    'logs page supports keyword filtering, counts and zero-SSD badge',
    (t) async {
      final c = await start(t, FakeClientBackend());
      c.setPage(NavPage.logs);
      await t.pumpAndSettle();
      expect(find.text('纯内存 · 零盘写入'), findsOneWidget);
      expect(find.text('规则来源含 HTTP，已确认本次快照'), findsOneWidget);
      await t.enterText(find.byType(TextField).last, 'HTTP');
      await t.pumpAndSettle();
      expect(find.text('规则来源含 HTTP，已确认本次快照'), findsOneWidget);
      expect(find.text('运行配置已通过检查'), findsNothing);
      await press(t, find.byTooltip('清除日志筛选'));
      expect(find.text('运行配置已通过检查'), findsOneWidget);
    },
  );

  testWidgets('import modal choices and desktop inkwells use click cursor', (
    t,
  ) async {
    await start(t, FakeClientBackend());
    await press(t, find.byTooltip('添加配置'));

    for (final label in ['登录 SBM 获取配置', '从本地 JSON 文件导入', '从 URL 导入']) {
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
}
