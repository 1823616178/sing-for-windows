import 'dart:async';

import 'package:chengliu/main.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:chengliu/state/node_probe_controller.dart';
import 'package:chengliu/widgets/orbit_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_client_backend.dart';

class _SlowBackend extends FakeClientBackend {
  _SlowBackend()
    : super(
        initial: AppSnapshot.fromJson({
          'seq': 1,
          'session_id': 'live',
          'phase': 'connected',
          'core': {'verified': true},
          'control_api_healthy': true,
          'active_profile_id': 'profile',
          'active_node': 'n1',
          'profiles': [
            {
              'id': 'profile',
              'name': 'test',
              'revision': 1,
              'is_active': true,
              'nodes': [
                for (var i = 1; i <= 13; i++)
                  {'tag': 'n$i', 'protocol': 'HYSTERIA2'},
                {'tag': 'skip', 'protocol': 'DIRECT'},
              ],
            },
          ],
        }),
      );

  final requests = <List<String>>[];
  final pending = Completer<List<NodeMeasurement>>();
  @override
  Future<List<NodeMeasurement>> probeNodes(
    String sessionId,
    List<String> members,
  ) async {
    expect(sessionId, 'live');
    requests.add(members);
    if (requests.length == 2) return pending.future;
    return List.filled(
      members.length,
      const NodeMeasurement(87, countryCode: 'JP'),
    );
  }
}

Future<ClientController> _open(
  WidgetTester tester,
  FakeClientBackend backend, {
  double width = 1080,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, 800);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [clientBackendProvider.overrideWithValue(backend)],
      child: const ChengliuApp(enableDesktopHost: false),
    ),
  );
  await tester.pumpAndSettle();
  return ProviderScope.containerOf(
    tester.element(find.byType(ChengliuApp)),
  ).read(clientControllerProvider.notifier);
}

void main() {
  test('Country codes are optional and preserve the delay order', () {
    final batch = NodeMeasurement.parseBatch({
      'delays': [null, 40, 80],
      'countries': ['JP', null, 'SG'],
    });
    expect(batch.map((m) => m.country), ['日本', null, '新加坡']);
    expect(batch.map((m) => m.ms), [null, 40, 80]);
    expect(
      NodeMeasurement.parseBatch({
        'delays': [10],
      }).single.country,
      isNull,
    );
  });

  testWidgets(
    'Sidebar measures the full profile without switching and shares results',
    (t) async {
      final b = FakeClientBackend()
        ..countries = {'香港 01': 'JP', '香港 02': 'SG', '香港 03': 'US'};
      final c = await _open(t, b);
      expect(find.text('日本'), findsNothing);
      await t.enterText(find.byType(TextField).first, 'TUIC');
      await t.pumpAndSettle();
      expect(b.probeCount, 0);
      await t.tap(find.text('一键测速'));
      await t.pumpAndSettle();
      expect(find.text('120 ms'), findsOneWidget);
      expect(find.text('日本'), findsOneWidget);
      expect(find.text('美国'), findsOneWidget);
      expect(find.text('新加坡'), findsNothing);
      expect(find.text('不可达'), findsOneWidget);
      expect(find.text('最低延迟 香港 02 · 50 ms'), findsOneWidget);
      expect(c.currentSnapshot.activeNode, '香港 01');
      await t.enterText(find.byType(TextField).first, '新加');
      await t.pumpAndSettle();
      expect(find.text('新加坡'), findsOneWidget);
      expect(find.text('香港 02'), findsOneWidget);
      expect(find.text('日本'), findsNothing);
      await t.tap(find.byTooltip('清除搜索'));
      await t.pumpAndSettle();
      expect(find.text('50 ms'), findsOneWidget);
      c.setPage(NavPage.nodes);
      await t.pumpAndSettle();
      expect(find.text('50 ms'), findsNWidgets(2));
      expect(find.text('新加坡'), findsNWidgets(2));
      expect(find.byTooltip('未能确定节点服务器 IP 的归属地'), findsNWidgets(2));
      expect(b.probeCount, 1);
      await c.disconnectActive();
      await t.pumpAndSettle();
      expect(find.text('50 ms'), findsNothing);
      expect(find.text('新加坡'), findsNothing);
      expect(
        t
            .widget<OrbitButton>(find.widgetWithText(OrbitButton, '一键测速'))
            .onPressed,
        isNull,
      );
    },
  );

  testWidgets(
    'Single probe updates only its node and clears a stale country',
    (t) async {
      final b = FakeClientBackend()
        ..countries = {'香港 01': 'JP', '香港 02': 'SG'};
      await _open(t, b);
      final probe = ProviderScope.containerOf(
        t.element(find.byType(ChengliuApp)),
      ).read(nodeProbeProvider.notifier);
      await probe.probe();
      await t.pumpAndSettle();
      expect(find.text('日本'), findsOneWidget);
      b.countries.clear();
      await probe.probe(single: '香港 01');
      await t.pumpAndSettle();
      expect(find.text('日本'), findsNothing);
      expect(find.text('新加坡'), findsOneWidget);
      expect(find.text('120 ms'), findsOneWidget);
    },
  );

  testWidgets(
    'Stopping ignores a delayed batch and skips the remaining nodes',
    (t) async {
      final b = _SlowBackend();
      await _open(t, b);
      await t.tap(find.text('一键测速'));
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      expect(b.requests.map((batch) => batch.length), [6, 6]);
      expect(find.text('停止测速 · 6/13'), findsOneWidget);
      await t.tap(find.text('停止测速 · 6/13'));
      await t.pump();
      b.pending.complete(
        List.filled(6, const NodeMeasurement(1, countryCode: 'SG')),
      );
      await t.pumpAndSettle();
      expect(find.text('已停止测速'), findsOneWidget);
      expect(find.text('87 ms'), findsWidgets);
      expect(find.text('日本'), findsWidgets);
      expect(find.text('新加坡'), findsNothing);
      expect(find.text('1 ms'), findsNothing);
      expect(b.requests.length, 2);
    },
  );

  testWidgets('Compact drawer keeps results across closing and reopening', (
    t,
  ) async {
    final b = FakeClientBackend()..countries = {'香港 02': 'BA'};
    await _open(t, b, width: 390);
    for (final tooltip in ['打开节点列表', '关闭节点列表', '打开节点列表']) {
      await t.tap(find.byTooltip(tooltip));
      await t.pumpAndSettle();
      if (b.probeCount == 0) {
        await t.tap(find.text('一键测速'));
        await t.pumpAndSettle();
      }
    }
    expect(find.text('50 ms'), findsOneWidget);
    expect(find.text('波斯尼亚和黑塞哥维那'), findsOneWidget);
    expect(b.probeCount, 1);
  });

  testWidgets('Manual node switch cancels active probing and stops new batches', (
    t,
  ) async {
    final b = _SlowBackend();
    final c = await _open(t, b);
    await t.tap(find.text('一键测速'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    expect(b.requests.length, 2);
    expect(find.text('停止测速 · 6/13'), findsOneWidget);

    await t.tap(find.text('n2'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    expect(c.currentSnapshot.activeNode, 'n2');
    expect(find.text('已停止测速'), findsOneWidget);

    b.pending.complete(
      List.filled(6, const NodeMeasurement(1, countryCode: 'SG')),
    );
    await t.pumpAndSettle();
    expect(b.requests.length, 2);
  });
}
