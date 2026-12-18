import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/desktop/desktop_host.dart';
import 'package:chengliu/theme/orbit_theme.dart';
import 'fake_client_backend.dart';

class ShutdownBackend extends FakeClientBackend {
  ShutdownBackend(this.kind)
    : super(
        initial: FakeClientBackend.createSampleConnectedSnapshot(
          phase: switch (kind) {
            'already stopping' => ConnectionPhase.disconnecting,
            'submitting' => ConnectionPhase.disconnected,
            _ => ConnectionPhase.connected,
          },
        ),
      );
  final String kind;
  final gate = Completer<void>();
  int count = 0;
  int exitCleanupCount = 0;
  bool exitCleanupConfirmed = true;

  @override
  Future<bool> cleanupUnusedPortalLogins() async {
    exitCleanupCount++;
    return exitCleanupConfirmed;
  }

  @override
  Future<String> connect(String profileId, int expectedRevision) async {
    if (kind == 'submitting') await gate.future;
    return super.connect(profileId, expectedRevision);
  }

  @override
  Future<AppSnapshot> disconnect({String? sessionId}) async {
    count++;
    if (kind == 'IPC failure') throw StateError('fake IPC failure');
    if (kind == 'slow') await gate.future;
    if (kind == 'still running') return getSnapshot();
    return super.disconnect(sessionId: sessionId);
  }
}

void main() {
  testWidgets(
    'quit waits for an unregistered start and stops the new session',
    (tester) async {
      final backend = ShutdownBackend('submitting');
      final ctrl = ClientController(backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      final start = ctrl.connectActive();
      var finished = false;
      final quit = ctrl.prepareForExit().whenComplete(() => finished = true);
      await tester.pump();
      expect(finished, isFalse);
      backend.gate.complete();
      await start;
      expect(await quit, isNull);
      expect(backend.count, 1);
      expect(ctrl.currentSnapshot.readyToExit, isTrue);
    },
  );

  testWidgets('quit awaits temporary portal cleanup and reports failure', (
    tester,
  ) async {
    final backend = ShutdownBackend('normal')..exitCleanupConfirmed = false;
    final ctrl = ClientController(backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    final reason = await ctrl.prepareForExit();
    expect(reason, contains('临时登录'));
    expect(backend.exitCleanupCount, 1);
  });

  test('network residuals and active system proxy block a clean exit', () {
    for (final flags in [
      {'system_proxy_active': true},
      {'cleanup_required': true},
      {'phase': 'recovery_pending'},
      {'operation_id': 'late'},
      {'session_id': 'stale'},
      {
        'recovery_items': [
          {'category': 'system_proxy', 'description': 'pending'},
        ],
      },
    ]) {
      expect(
        AppSnapshot.fromJson({
          'phase': 'disconnected',
          'core': const <String, dynamic>{},
          ...flags,
        }).readyToExit,
        isFalse,
        reason: flags.toString(),
      );
    }
  });
  for (final kind in [
    'normal',
    'already stopping',
    'IPC failure',
    'slow',
    'still running',
    'force',
  ]) {
    testWidgets('safe exit: $kind', (tester) async {
      final calls = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const wm = MethodChannel('window_manager');
      messenger.setMockMethodCallHandler(wm, (call) async {
        calls.add(call.method);
        return true;
      });
      final backend = ShutdownBackend(kind == 'force' ? 'IPC failure' : kind);
      final ctrl = ClientController(backend);
      final key = GlobalKey<NavigatorState>();
      final host = DesktopHost(controller: ctrl, navigatorKey: key);
      try {
        await ctrl.initialize();
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: key,
            theme: buildOrbitTheme(highContrast: false),
            home: const Scaffold(),
          ),
        );
        final future = host.safeQuit();
        await host.handleCloseButton();
        await tester.pump();
        if (kind == 'slow') {
          await tester.pump();
          expect(find.byType(CircularProgressIndicator), findsOneWidget);
          await tester.pump(const Duration(seconds: 16));
          await host.safeQuit();
          expect(calls, isNot(contains('destroy')));
        }
        final clean = kind == 'normal' || kind == 'already stopping';
        if (!clean) {
          await tester.pumpAndSettle();
          expect(find.text('尚未确认网络已恢复'), findsOneWidget);
          if (kind == 'slow') {
            expect(find.textContaining('等待网络清理超时'), findsOneWidget);
          }
          await tester.tap(find.text(kind == 'force' ? '仍然退出' : '留下来查看'));
          await tester.pumpAndSettle();
        }
        await future;
        if (kind == 'slow') {
          backend.gate.complete();
          await tester.pump();
        }
        expect(backend.count, 1);
        expect(
          calls.where((call) => call == 'destroy').length,
          clean || kind == 'force' ? 1 : 0,
        );
        expect(ctrl.stoppingForExit, clean || kind == 'force');
      } finally {
        ctrl.dispose();
        messenger.setMockMethodCallHandler(wm, null);
      }
    });
  }
}
