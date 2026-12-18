import 'dart:async';

import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_client_backend.dart';

class ConfigBackend extends FakeClientBackend {
  final events = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  var prefs = const UserPreferences();
  var activeIpRouting = const IpRouting();
  int seq = 0, saved = 1, running = 1, stops = 0, rollbacks = 0;
  int port = defaultLocalProxyPort;
  bool bypass = true, service = false, cleanup = false, valid = true;
  String phase = 'connected';
  String sid = 'original';
  final starts = <int>[];
  final outcomes = <String>[];

  Map<String, dynamic> profile(int revision) => {
    'id': 'id',
    'revision': revision,
    'last_good_revision': running,
    'check_passed': valid,
    'rules_ready': true,
    'can_activate': true,
    'is_active': true,
  };

  Map<String, dynamic> get wire => {
    'seq': seq,
    'phase': phase,
    'core': {'verified': true},
    'cleanup_required': cleanup,
    'capabilities': {'tun_service_installed': service},
    'preferences': prefs.toJson(),
    'active_profile_id': 'id',
    'profiles': [profile(saved)],
    if (phase == 'starting') 'operation_id': 'op',
    if (phase == 'connected') ...{
      'session_id': sid,
      'active_node': 'node2',
      'active_proxy_mode': prefs.proxyMode.wire,
      'active_local_proxy_port': port,
      'active_bypass_local_addresses': bypass,
      'active_ip_routing': activeIpRouting.toJson(),
      if (running != saved) 'running_profile': profile(running),
    },
  };

  void emit() {
    seq++;
    events.add({'seq': seq, 'kind': 'snapshot', 'snapshot': wire});
  }

  @override
  Future<AppSnapshot> initApp({String? dataDir}) => getSnapshot();
  @override
  Future<AppSnapshot> getSnapshot() async => AppSnapshot.fromJson(wire);
  @override
  Stream<Map<String, dynamic>> subscribeEvents() => events.stream;
  @override
  Future<UserPreferences> updatePreferences(UserPreferences value) async {
    prefs = value;
    emit();
    return prefs;
  }

  @override
  Future<AppSnapshot> disconnect({String? sessionId}) async {
    assert(sessionId == sid);
    stops++;
    phase = 'disconnected';
    emit();
    return getSnapshot();
  }

  @override
  Future<String> connect(String profileId, int expectedRevision) async {
    assert(profileId == 'id');
    assert(expectedRevision == saved);
    starts.add(expectedRevision);
    phase = outcomes.isEmpty ? 'connected' : outcomes.removeAt(0);
    if (phase == 'connected') {
      running = saved;
      port = prefs.localProxyPort;
      bypass = prefs.bypassLocalAddresses;
      activeIpRouting = prefs.ipRouting;
      sid = 'session-${starts.length}';
    }
    emit();
    return 'op';
  }

  @override
  Future<ProfileSummary> rollbackProfile(
    String profileId, {
    int? expectedRevision,
    String? previousNode,
  }) async {
    assert(!cleanup);
    assert(expectedRevision == saved);
    assert(previousNode == 'node2');
    rollbacks++;
    saved = running;
    emit();
    return (await getSnapshot()).savedProfile!;
  }
}

void main() {
  late ConfigBackend backend;
  late ClientController ctrl;
  void configTest(String label, WidgetTesterCallback body) {
    testWidgets(label, (tester) async {
      backend = ConfigBackend();
      ctrl = ClientController(backend);
      try {
        await body(tester);
      } finally {
        ctrl.dispose();
        await backend.events.close();
      }
    });
  }

  const debounce = Duration(seconds: 1);
  const routing = IpRouting(
    rules: [(cidr: '203.0.113.10/32', target: IpTarget.proxy)],
    fallback: IpTarget.direct,
  );
  for (final mode in [ProxyMode.tun, ProxyMode.localProxy]) {
    configTest('IP rules apply once after reconnect in $mode', (tester) async {
      backend
        ..service = true
        ..prefs = UserPreferences(proxyMode: mode);
      await ctrl.initialize();
      await ctrl.setIpRouting(routing);
      expect(ctrl.currentSnapshot.hasPendingConfig, isTrue);
      await tester.pump(debounce);
      expect(backend.activeIpRouting, routing);
      expect(ctrl.currentSnapshot.hasPendingConfig, isFalse);
      await ctrl.setIpRouting(IpRouting.fromJson(routing.toJson()));
      await tester.pump(debounce);
      expect(backend.starts, [1]);
    });

    configTest('failed IP rule change restores running rules in $mode', (
      tester,
    ) async {
      backend
        ..service = true
        ..prefs = UserPreferences(proxyMode: mode)
        ..outcomes.add('failed');
      await ctrl.initialize();
      await ctrl.setIpRouting(routing);
      await tester.pump(debounce);
      expect(backend.starts, [1, 1]);
      expect(backend.prefs.ipRouting, const IpRouting());
      expect(ctrl.currentSnapshot.hasPendingConfig, isFalse);
    });
  }
  configTest('proxy mode failure restores local proxy once', (tester) async {
    backend.outcomes.add('failed');
    await ctrl.initialize();
    await ctrl.switchProxyModeAndReconnect(ProxyMode.tun);
    await tester.pump();
    expect(backend.starts, [1, 1]);
    expect(backend.prefs.proxyMode, ProxyMode.localProxy);
    expect(ctrl.modeRestore, isNull);
  });

  configTest('UAC cancellation never retries', (tester) async {
    backend.prefs = const UserPreferences(proxyMode: ProxyMode.tun);
    backend.outcomes.add('disconnected');
    await ctrl.initialize();
    backend
      ..saved = 2
      ..emit();
    await ctrl.applyPendingConfig();
    await tester.pump(const Duration(seconds: 6));
    expect(backend.starts, [2]);
    expect(backend.rollbacks, 0);
  });

  configTest(
    'missed cleanup snapshot is reconciled without a duplicate start',
    (tester) async {
      backend.outcomes.add('starting');
      await ctrl.initialize();
      backend
        ..saved = 2
        ..emit();
      await tester.pump(debounce);
      backend.phase = 'failed';
      backend.seq++;
      await tester.pump(const Duration(seconds: 4));
      expect(backend.starts, [2, 1]);
      expect(backend.rollbacks, 1);
    },
  );

  configTest('unrelated snapshots do not reset the debounce window', (
    tester,
  ) async {
    await ctrl.initialize();
    backend
      ..saved = 2
      ..emit();
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 250));
      backend.emit();
    }
    expect(backend.starts, [2]);
  });
  configTest('only the latest saved revision restarts the active session', (
    tester,
  ) async {
    await ctrl.initialize();
    backend
      ..saved = 2
      ..emit();
    await tester.pump(const Duration(milliseconds: 750));
    backend
      ..saved = 3
      ..emit();
    await tester.pump(const Duration(milliseconds: 500));
    expect(backend.stops, 0);
    await tester.pump(debounce);
    expect(backend.starts, [3]);
    expect(backend.stops, 1);
    expect(ctrl.currentSnapshot.hasPendingConfig, isFalse);
  });

  for (final action in [
    'offline',
    'manual',
    'exit',
    'invalid',
    'disabled',
    'other-session',
    'UAC',
  ]) {
    configTest('prevent unsolicited restart: $action', (tester) async {
      if (action == 'offline') backend.phase = 'disconnected';
      if (action == 'UAC') {
        backend.prefs = const UserPreferences(proxyMode: ProxyMode.tun);
      }
      if (action == 'invalid') backend.valid = false;
      await ctrl.initialize();
      backend
        ..saved = 2
        ..emit();
      if (action == 'manual') await ctrl.disconnectActive();
      if (action == 'exit') ctrl.stopForExit();
      if (action == 'disabled') {
        await ctrl.updatePreferences(
          backend.prefs.copyWith(autoApplyConfig: false),
        );
      }
      if (action == 'other-session') {
        backend
          ..sid = 'other'
          ..emit();
      }
      await tester.pump(debounce);
      expect(backend.starts, isEmpty);
      expect(backend.stops, action == 'manual' ? 1 : 0);
      if (action == 'UAC' || action == 'disabled') {
        await ctrl.applyPendingConfig();
        expect(backend.starts, [2]);
      }
    });
  }

  configTest('TUN service can apply a verified update without a prompt', (
    tester,
  ) async {
    backend
      ..service = true
      ..prefs = const UserPreferences(proxyMode: ProxyMode.tun);
    await ctrl.initialize();
    backend
      ..saved = 2
      ..emit();
    await tester.pump(debounce);
    expect(backend.starts, [2]);
  });

  for (final outcome in ['failed', 'recovery_pending', 'cancelled', 'newer']) {
    configTest('wait for cleanup before one rollback: $outcome', (
      tester,
    ) async {
      backend.outcomes.add('starting');
      await ctrl.initialize();
      backend
        ..saved = 2
        ..emit();
      await tester.pump(debounce);
      expect(backend.starts, [2]);
      backend
        ..phase = 'failed'
        ..cleanup = true
        ..emit();
      await tester.pump();
      expect(backend.rollbacks, 0);
      if (outcome == 'cancelled') ctrl.stopForExit();
      if (outcome == 'newer') backend.saved = 3;
      backend
        ..cleanup = false
        ..phase = outcome == 'recovery_pending' ? outcome : 'failed'
        ..emit();
      await tester.pump();
      expect(backend.starts, outcome == 'failed' ? [2, 1] : [2]);
      expect(backend.rollbacks, outcome == 'failed' ? 1 : 0);
    });
  }

  configTest(
    'failed port and bypass change restores both once, even if retry fails',
    (tester) async {
      await ctrl.initialize();
      backend.outcomes.addAll(['failed', 'failed']);
      await ctrl.setLocalProxyPort(20000);
      await ctrl.toggleBypassLocalAddresses();
      await tester.pump(debounce);
      await tester.pump(const Duration(seconds: 8));
      expect(backend.stops, 1);
      expect(backend.starts, [1, 1]);
      expect(backend.rollbacks, 0);
      expect(backend.prefs.localProxyPort, defaultLocalProxyPort);
      expect(backend.prefs.bypassLocalAddresses, isTrue);
    },
  );

  configTest(
    'reverting a pending change and changing a UI preference never restart',
    (tester) async {
      await ctrl.initialize();
      await ctrl.setLocalProxyPort(20000);
      await ctrl.setLocalProxyPort(defaultLocalProxyPort);
      await ctrl.toggleHighContrast();
      await tester.pump(debounce);
      expect(backend.stops, 0);
    },
  );
}
