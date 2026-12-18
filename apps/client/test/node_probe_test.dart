import 'dart:async';

import 'package:chengliu/main.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/state/client_controller.dart';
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
  final pending = Completer<List<int?>>();
  @override
  Future<List<int?>> probeNodes(String sessionId, List<String> members) async {
    expect(sessionId, 'live');
    requests.add(members);
    if (requests.length == 2) return pending.future;
    return List.filled(members.length, 87);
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
  testWidgets(
    'Sidebar measures the full profile without switching and shares results',
    (t) async {
      final b = FakeClientBackend();
      final c = await _open(t, b);
      await t.enterText(find.byType(TextField).first, 'TUIC');
      await t.pumpAndSettle();
      expect(b.probeCount, 0);
      await t.tap(find.text('一键测速'));
      await t.pumpAndSettle();
      expect(find.text('120 ms'), findsOneWidget);
      expect(find.text('不可达'), findsOneWidget);
      expect(find.text('最低延迟 香港 02 · 50 ms'), findsOneWidget);
      expect(c.currentSnapshot.activeNode, '香港 01');
      await t.tap(find.byTooltip('清除搜索'));
      await t.pumpAndSettle();
      expect(find.text('50 ms'), findsOneWidget);
      c.setPage(NavPage.nodes);
      await t.pumpAndSettle();
      expect(find.text('50 ms'), findsNWidgets(2));
      expect(b.probeCount, 1);
      await c.disconnectActive();
      await t.pumpAndSettle();
      expect(find.text('50 ms'), findsNothing);
      expect(
        t
            .widget<OrbitButton>(find.widgetWithText(OrbitButton, '一键测速'))
            .onPressed,
        isNull,
      );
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
      b.pending.complete(List.filled(6, 1));
      await t.pumpAndSettle();
      expect(find.text('已停止测速'), findsOneWidget);
      expect(find.text('87 ms'), findsWidgets);
      expect(find.text('1 ms'), findsNothing);
      expect(b.requests.length, 2);
    },
  );

  testWidgets('Compact drawer keeps results across closing and reopening', (
    t,
  ) async {
    final b = FakeClientBackend();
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
    expect(b.probeCount, 1);
  });
}
