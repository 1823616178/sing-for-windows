import 'dart:async';
import 'package:chengliu/state/client_controller.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'fake_client_backend.dart';

class EventBackend extends FakeClientBackend {
  EventBackend({super.initial});

  final stream = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  @override
  Stream<Map<String, dynamic>> subscribeEvents() => stream.stream;
}

class PendingModeBackend extends EventBackend {
  bool starting = false;

  @override
  Future<String> connect(String profileId, int expectedRevision) async {
    starting = true;
    return 'pending-mode';
  }

  @override
  Future<AppSnapshot> getSnapshot() async {
    if (!starting) return super.getSnapshot();
    return FakeClientBackend.createSampleConnectedSnapshot(
      phase: ConnectionPhase.awaitingElevation,
      preferences: const UserPreferences(proxyMode: ProxyMode.tun),
    ).copyWith(seq: 20);
  }
}

void main() {
  for (final result in ['disconnected', 'recovery_pending', 'connected']) {
    test('Delayed mode switch result: $result', () async {
      final backend = PendingModeBackend();
      final controller = ClientController(backend);
      addTearDown(backend.stream.close);
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.switchProxyModeAndReconnect(ProxyMode.tun);
      expect(
        controller.currentSnapshot.phase,
        ConnectionPhase.awaitingElevation,
      );
      backend.stream.add({
        'kind': 'snapshot',
        'seq': 21,
        'snapshot': {
          'seq': 21,
          'phase': result,
          'core': {'verified': true},
          'active_profile_id': 'prf-daily',
          'profiles': [
            {'id': 'prf-daily', 'revision': 3, 'can_activate': true},
          ],
          'preferences': {'proxy_mode': 'tun'},
        },
      });
      expect(controller.modeRestore != null, result == 'disconnected');
      controller.dismissModeRestore();
      expect(controller.modeRestore != null, isFalse);
    });
  }

  testWidgets(
    'TUN reconnect requests confirmation without launching the helper',
    (tester) async {
      final backend = EventBackend(
        initial: FakeClientBackend.createSampleConnectedSnapshot(
          preferences: const UserPreferences(
            proxyMode: ProxyMode.tun,
            autoReconnect: true,
          ),
        ),
      );
      final controller = ClientController(backend);
      final prompts = <String>[];
      controller.onTunReconnect = (profile) async {
        prompts.add(profile.id);
      };
      await controller.initialize();
      backend.stream.add({
        'kind': 'snapshot',
        'seq': 11,
        'snapshot': {
          'seq': 11,
          'core': {'verified': true},
          'active_profile_id': 'prf-daily',
          'phase': 'failed',
          'profiles': [
            {'id': 'prf-daily', 'revision': 3, 'can_activate': true},
          ],
          'last_error': {'code': 'kernel_exited'},
          'preferences': {'auto_reconnect': true, 'proxy_mode': 'tun'},
        },
      });
      await tester.pump(const Duration(seconds: 4));
      expect(prompts, isEmpty);
      expect(controller.state.reconnectSeconds, 1);
      await tester.pump(const Duration(seconds: 2));
      expect(prompts, ['prf-daily']);
      expect(backend.connectCount, 0);
      controller.dispose();
      await backend.stream.close();
    },
  );

  for (final mode in [
    'success',
    'cancel',
    'exit',
    'disabled',
    'recovery',
    'manual',
  ]) {
    testWidgets('Opt-in reconnect after clean kernel exit: $mode', (
      tester,
    ) async {
      final backend = EventBackend();
      final c = ClientController(backend);
      await c.initialize();
      backend.stream.add({
        'kind': 'snapshot',
        'seq': 11,
        'snapshot': {
          'seq': 11,
          'core': {'verified': true},
          'active_profile_id': 'prf-daily',
          'phase': mode == 'recovery'
              ? 'recovery_pending'
              : mode == 'manual'
              ? 'disconnected'
              : 'failed',
          'profiles': [
            {'id': 'prf-daily', 'revision': 3, 'can_activate': true},
          ],
          'last_error': {'code': 'kernel_exited'},
          'preferences': {'auto_reconnect': mode != 'disabled'},
        },
      });
      await tester.pump(const Duration(seconds: 4));
      expect(backend.connectCount, 0);
      if (mode == 'cancel') c.cancelReconnect();
      if (mode == 'exit') c.stopForExit();
      await tester.pump(const Duration(seconds: 2));
      expect(backend.connectCount, mode == 'success' ? 1 : 0);
      c.dispose();
      await backend.stream.close();
    });
  }

  test(
    'Reject stale observations, old session ticks and delayed commands',
    () async {
      final backend = EventBackend();
      final controller = ClientController(backend);
      addTearDown(backend.stream.close);
      addTearDown(controller.dispose);
      await controller.initialize();
      final before = controller.currentSnapshot;
      void tick(int n, String? sid) => backend.stream.add({
        'kind': 'traffic_tick',
        'seq': n,
        'session_id': sid,
        'download_bps': n,
        'upload_bps': 4,
        'elapsed_secs': 120,
      });
      tick(12, before.sessionId);
      tick(11, before.sessionId);
      tick(13, 'old');
      expect(controller.currentSnapshot.downloadBps, 12);
      expect(controller.currentSnapshot.seq, 12);
      await controller.resyncSession();
      expect(controller.currentSnapshot.seq, 12);
      expect(controller.currentSnapshot.elapsedSecs, 120);
    },
  );
  test(
    'Traffic history rejects incomplete frames and expires by sample time',
    () async {
      final backend = EventBackend();
      final controller = ClientController(backend);
      addTearDown(backend.stream.close);
      addTearDown(controller.dispose);
      await controller.initialize();
      final sid = controller.currentSnapshot.sessionId;
      void tick(int seq, int time, {bool upload = true}) => backend.stream.add({
        'kind': 'traffic_tick',
        'seq': seq,
        'session_id': sid,
        'observed_at_ms': time,
        'download_bps': seq,
        if (upload) 'upload_bps': 4,
      });
      tick(12, 1000);
      tick(13, 1000);
      tick(14, 2000, upload: false);
      expect(controller.currentSnapshot.downloadBps, 13);
      expect(controller.currentSnapshot.trafficHistory, hasLength(1));
      tick(15, 60999);
      expect(controller.currentSnapshot.trafficHistory, hasLength(2));
      tick(16, 61000);
      expect(
        controller.currentSnapshot.trafficHistory.map((p) => p.timestampMs),
        [60999, 61000],
      );
    },
  );
  test(
    'Delayed poll adds missed peaks but displays only the newest speed',
    () async {
      final backend = EventBackend();
      final controller = ClientController(backend);
      addTearDown(backend.stream.close);
      addTearDown(controller.dispose);
      await controller.initialize();
      backend.stream.add({
        'kind': 'traffic_tick',
        'seq': 12,
        'session_id': controller.currentSnapshot.sessionId,
        'observed_at_ms': 62000,
        'download_bps': 0,
        'upload_bps': 3,
        'earlier_traffic': [
          for (final time in [2000, 60000, 60000, 61000, 63000])
            {'timestamp_ms': time, 'download_bps': 9000, 'upload_bps': 0},
          {'timestamp_ms': 61500, 'download_bps': 5},
        ],
      });
      final snap = controller.currentSnapshot;
      expect(snap.downloadBps, 0);
      expect(snap.uploadBps, 3);
      expect(snap.trafficHistory.map((p) => p.timestampMs), [
        60000,
        61000,
        62000,
      ]);
      expect(snap.trafficHistory.map((p) => p.downloadBps), [9000, 9000, 0]);
    },
  );

  test('Saved and live revisions stay separate during incremental updates', () {
    final snap = AppSnapshot.fromJson({
      'core': <String, dynamic>{},
      'active_profile_id': 'example',
      'profiles': [
        {'id': 'example', 'revision': 3},
      ],
      'running_profile': {'id': 'example', 'revision': 2},
    }).copyWith(elapsedSecs: 42);
    expect(snap.activeProfile?.revision, 2);
    expect(snap.savedProfile?.revision, 3);
  });
}
