import 'dart:async';

import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:chengliu/theme/orbit_theme.dart';
import 'package:chengliu/widgets/orbit_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_client_backend.dart';

Widget app(Widget child, {bool reduced = false}) => MaterialApp(
  theme: buildOrbitTheme(highContrast: false),
  home: MediaQuery(
    data: MediaQueryData(disableAnimations: reduced),
    child: Scaffold(body: Center(child: child)),
  ),
);

class SlowBackend extends FakeClientBackend {
  final gate = Completer<void>();
  int nodes = 0;
  int modes = 0;
  @override
  Future<AppSnapshot> selectNode({
    String? sessionId,
    required String groupTag,
    required String memberTag,
  }) async {
    nodes++;
    await gate.future;
    return super.selectNode(
      sessionId: sessionId,
      groupTag: groupTag,
      memberTag: memberTag,
    );
  }

  @override
  Future<AppSnapshot> setRoutingMode(LocalProxyRoutingMode mode) async {
    modes++;
    await gate.future;
    return super.setRoutingMode(mode);
  }
}

void main() {
  final loading = find.byType(OrbitLoadingIndicator);

  testWidgets('a busy child consumes taps instead of opening the parent row', (
    tester,
  ) async {
    final gate = Completer<void>();
    int parent = 0, child = 0;
    await tester.pumpWidget(
      app(
        OrbitInkWell(
          onTap: () => parent++,
          child: OrbitButton(
            label: '启用',
            onPressed: () {
              child++;
              return gate.future;
            },
          ),
        ),
      ),
    );
    await tester.tap(find.byType(OrbitButton));
    await tester.pump(const Duration(seconds: 1));
    await tester.tapAt(tester.getCenter(find.byType(OrbitButton)));
    expect(parent, 0);
    expect(child, 1);
    gate.complete();
    await tester.pumpAndSettle();
  });

  testWidgets(
    'pointer and keyboard share a lock across rebuilds and long waits',
    (tester) async {
      final gate = Completer<void>();
      var calls = 0;
      Widget button({bool disabled = false}) => app(
        OrbitButton(
          label: '保存',
          icon: Icons.save,
          onPressed: disabled
              ? null
              : () {
                  calls++;
                  return gate.future;
                },
        ),
      );
      await tester.pumpWidget(button());
      final target = find.byType(OrbitButton);
      final size = tester.getSize(target);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(calls, 1);
      await tester.tap(target);
      await tester.pump();
      expect(loading, findsOneWidget);
      expect(tester.getSize(target), size);
      await tester.pumpWidget(button(disabled: true));
      await tester.pumpWidget(button());
      await tester.pump(const Duration(seconds: 15));
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.tap(target);
      expect(calls, 1);
      expect(loading, findsOneWidget);
      gate.complete();
      await tester.pumpAndSettle();
      expect(loading, findsNothing);
      await tester.tap(target);
      expect(calls, 2);
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'same-frame double tap fires once and neighboring cancel remains enabled',
    (tester) async {
      var calls = 0, cancels = 0;
      await tester.pumpWidget(
        app(
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              OrbitButton(label: '提交', onPressed: () => calls++),
              OrbitButton(label: '取消', onPressed: () => cancels++),
            ],
          ),
        ),
      );
      await tester.tap(find.text('提交'));
      await tester.tap(find.text('提交'));
      await tester.pump();
      expect(loading, findsOneWidget);
      await tester.tap(find.text('取消'));
      expect(cancels, 1);
      expect(calls, 1);
      await tester.pumpAndSettle();
      await tester.tap(find.text('提交'));
      expect(calls, 2);
      await tester.pumpAndSettle();
    },
  );

  testWidgets('a failure releases the latch and allows retry', (tester) async {
    var attempts = 0;
    await tester.pumpWidget(
      app(
        OrbitButton(
          label: '重试',
          onPressed: () async {
            if (++attempts == 1) throw StateError('test');
          },
        ),
      ),
    );
    await tester.tap(find.text('重试'));
    await tester.pump();
    expect(tester.takeException(), isA<StateError>());
    await tester.pumpAndSettle();
    await tester.tap(find.text('重试'));
    expect(attempts, 2);
    await tester.pumpAndSettle();
  });

  testWidgets(
    'reduced motion uses a static indicator; disposal cancels feedback',
    (tester) async {
      final gate = Completer<void>();
      await tester.pumpWidget(
        app(
          OrbitIconButton(
            icon: const Icon(Icons.sync),
            onPressed: () => gate.future,
          ),
          reduced: true,
        ),
      );
      await tester.tap(find.byIcon(Icons.sync));
      await tester.pump();
      expect(
        tester
            .widget<CircularProgressIndicator>(
              find.byType(CircularProgressIndicator),
            )
            .value,
        isNotNull,
      );
      await tester.pumpWidget(const SizedBox());
      gate.complete();
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'waiting for a modal does not keep an animation ticking behind it',
    (tester) async {
      await tester.pumpWidget(
        app(
          Builder(
            builder: (context) => OrbitButton(
              label: '打开',
              onPressed: () => showDialog<void>(
                context: context,
                builder: (ctx) => AlertDialog(
                  actions: [
                    OrbitButton(
                      label: '返回',
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 50),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 2),
      );
      expect(loading, findsNothing);
      await tester.tap(find.text('返回'));
      await tester.pumpAndSettle();
      expect(find.text('打开'), findsOneWidget);
    },
  );

  testWidgets('switch, segment group, icon and card guard their own requests', (
    tester,
  ) async {
    final gate = Completer<void>();
    var calls = 0;
    Future<void> run() {
      calls++;
      return gate.future;
    }

    await tester.pumpWidget(
      app(
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            OrbitSwitch(value: false, onChanged: (_) => run()),
            OrbitSegmentedControl<int>(
              options: const [
                OrbitSegmentOption(value: 0, label: '规则'),
                OrbitSegmentOption(value: 1, label: '全局'),
              ],
              value: 0,
              onChanged: (_) => run(),
            ),
            OrbitIconButton(icon: const Icon(Icons.sync), onPressed: run),
            OrbitInkWell(onTap: run, child: const Text('节点')),
          ],
        ),
      ),
    );
    for (final target in [
      find.byType(OrbitSwitch),
      find.text('全局'),
      find.byIcon(Icons.sync),
      find.text('节点'),
    ]) {
      await tester.tap(target);
      await tester.pump(const Duration(seconds: 1));
      await tester.tapAt(tester.getCenter(target));
    }
    await tester.tapAt(tester.getCenter(find.text('规则')));
    expect(calls, 4);
    expect(loading, findsNWidgets(4));
    gate.complete();
    await tester.pumpAndSettle();
    expect(loading, findsNothing);
  });

  test(
    'duplicate node and routing requests from separate surfaces share completion',
    () async {
      final backend = SlowBackend();
      final controller = ClientController(backend);
      addTearDown(controller.dispose);
      await controller.initialize();
      final node = controller.selectNode('香港 02');
      final mode = controller.setRoutingMode(LocalProxyRoutingMode.global);
      expect(identical(node, controller.selectNode('香港 02')), isTrue);
      expect(
        identical(
          mode,
          controller.setRoutingMode(LocalProxyRoutingMode.global),
        ),
        isTrue,
      );
      expect(backend.nodes, 1);
      expect(backend.modes, 1);
      backend.gate.complete();
      await Future.wait([node, mode]);
      await controller.selectNode('香港 02');
      expect(backend.nodes, 2);
    },
  );
}
