import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../bridge/client_backend.dart';
import '../models/client_models.dart';
import '../models/portal.dart';
import 'client_controller.dart';

class PortalState {
  const PortalState({
    this.data,
    this.update,
    this.synced,
    this.busy = false,
    this.message,
    this.expired = false,
  });
  final PortalOverview? data;
  final PortalUpdate? update;
  final DateTime? synced;
  final bool busy, expired;
  final String? message;
}

// Keep logout available even when another profile pauses periodic sync.
// Disposal also invalidates in-flight responses from a previous account.
final portalProvider = StateNotifierProvider<PortalController, PortalState>((
  ref,
) {
  final id = ref.watch(
    clientControllerProvider.select((ui) => ui.snapshot.portalProfileId),
  );
  final revision = clientControllerProvider.select(
    (ui) => ui.snapshot.portalProfile?.revision,
  );
  final poll = ref.watch(
    clientControllerProvider.select(
      (s) =>
          s.snapshot.activeProfileId == null ||
          s.snapshot.activeProfileId == id,
    ),
  );
  final controller = PortalController(
    ref.watch(clientBackendProvider),
    ref.watch(clientControllerProvider.notifier),
    id,
    ref.read(revision),
    poll: poll,
  );
  ref.listen(revision, (_, next) {
    if (next != null) controller.onRevision(next);
  });
  return controller;
});

class PortalController extends StateNotifier<PortalState>
    with WidgetsBindingObserver {
  PortalController(
    this._backend,
    this._client,
    this._id,
    this._revision, {
    bool poll = true,
  }) : super(
         _id == null
             ? const PortalState(expired: true, message: '当前未登录账号。')
             : const PortalState(),
       ) {
    if (_id == null) return;
    unawaited(refresh());
    if (!poll) return;
    _poll = true;
    WidgetsBinding.instance.addObserver(this);
    didChangeAppLifecycleState(
      WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed,
    );
  }
  final ClientBackend _backend;
  final ClientController _client;
  final String? _id;
  int? _revision;
  Timer? _timer;
  Timer? _afterRotation;
  Timer? _readiness;
  bool _poll = false, _visible = false, _reading = false;
  int _generation = 0;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final visible =
        state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    if (_visible == visible) return;
    _visible = visible;
    _readiness?.cancel();
    _timer?.cancel();
    if (!_visible) return;
    _timer = Timer.periodic(const Duration(minutes: 15), (_) {
      if (!this.state.expired) unawaited(refresh());
    });
    _scheduleReadiness();
  }

  void _scheduleReadiness() {
    _readiness?.cancel();
    if (!mounted || !_visible || state.expired || !_poll) return;
    _readiness = Timer(
      Duration(seconds: state.data?.provisioning == true ? 3 : 15),
      _readStatus,
    );
  }

  // Poll receipts without downloading the profile or the rules manifest.
  // A manual sync, rotation or logout always wins over an older poll.
  Future<void> _readStatus() async {
    final generation = _generation;
    final id = _id;
    if (!mounted || id == null || !_visible || state.expired) return;
    if (_reading || state.busy) {
      _scheduleReadiness();
      return;
    }
    _reading = true;
    try {
      final account = await _backend.portalReadiness(id);
      if (!mounted ||
          state.busy ||
          state.expired ||
          generation != _generation) {
        return;
      }
      final previous = state.data;
      if (account.downloadable && previous?.downloadable != true) {
        await refresh();
        return;
      }
      if (account.rulesReady &&
          account.routingRevision == previous?.routingRevision) {
        account.rulesManifest = previous?.rulesManifest;
      }
      state = PortalState(
        data: account,
        synced: state.synced,
        update: state.update,
        message: account.accountIssue,
      );
    } catch (e) {
      if (!mounted ||
          state.busy ||
          generation != _generation ||
          state.expired) {
        return;
      }
      if (_authError(e)) {
        state = PortalState(expired: true, message: e.toString());
      } else {
        state = PortalState(
          data: state.data,
          synced: state.synced,
          update: state.update,
          message: e is ClientError ? e.userMessage : '暂时无法刷新节点状态',
        );
      }
    } finally {
      _reading = false;
      if (mounted) _scheduleReadiness();
    }
  }

  void onRevision(int next) {
    if (!mounted || next == _revision) return;
    _revision = next;
    // A successful automatic save updates the visible revision. It must not
    // immediately trigger another download, even if the server keeps changing.
    if (state.busy) return;
    if (state.update == PortalUpdate.saved) {
      state = PortalState(data: state.data, synced: state.synced);
      return;
    }
    unawaited(refresh());
  }

  bool _authError(Object e) =>
      e is ClientError &&
      const {'portal_signed_out', 'portal_session_expired'}.contains(e.code);

  Future<T> _authenticated<T>(Future<T> Function(String) action) async {
    if (!mounted || _id == null || state.expired) throw StateError('请重新登录');
    try {
      return await action(_id);
    } catch (e) {
      if (mounted && _authError(e)) {
        state = PortalState(expired: true, message: e.toString());
      }
      rethrow;
    }
  }

  Stream<PortalActivity> activity() {
    if (!mounted || _id == null || state.expired) {
      return Stream.error(StateError('请重新登录'));
    }
    return _backend
        .portalActivity(_id)
        .takeWhile((_) => mounted && !state.expired)
        .handleError((Object e) {
          if (mounted && _authError(e)) {
            state = PortalState(expired: true, message: e.toString());
          }
          throw e;
        });
  }

  bool _rotating = false;
  Future<void> rotate(String password) async {
    if (_rotating) throw StateError('正在重置密钥，请稍候');
    _rotating = true;
    try {
      await _authenticated((id) => _backend.portalRotate(id, password));
      if (!mounted || state.expired) return;
      _afterRotation?.cancel();
      // Wait for agent receipts. Only retry reads, never the rotation.
      _afterRotation = Timer.periodic(const Duration(seconds: 15), (
        timer,
      ) async {
        if (!mounted || state.expired || timer.tick > 8) {
          timer.cancel();
          return;
        }
        if (state.busy || (_poll && !_visible)) return;
        await refresh();
        if (!mounted || state.expired || state.update != null) timer.cancel();
      });
      await refresh();
      if (mounted && state.update != null) _afterRotation?.cancel();
    } finally {
      _rotating = false;
    }
  }

  Future<List<PortalDevice>> devices() =>
      _authenticated(_backend.portalDevices);
  Future<void> revoke(String device) =>
      _authenticated((id) => _backend.portalRevokeDevice(id, device));
  Future<PortalHistory> traffic(int days) =>
      _authenticated((id) => _backend.portalTraffic(id, days));

  Future<Map<String, dynamic>> statistics(int days) =>
      _authenticated((id) => _backend.portalStatistics(id, days));
  Future<Map<String, dynamic>> link(
    String operation, {
    int days = 30,
    int? maxAccess,
    String? routing,
  }) => _authenticated(
    (id) =>
        _backend.portalLink(id, operation, days, maxAccess, routing: routing),
  );
  Future<void> rename(String display) async {
    await _authenticated((id) => _backend.portalProfile(id, display));
    if (mounted && !state.expired) await refresh();
  }

  Future<void> password(String old, String next) async {
    await _client.runPortalSignOut(
      () => _authenticated((id) => _backend.portalPassword(id, old, next)),
    );
    if (mounted) {
      state = const PortalState(expired: true, message: '密码已更新，所有设备均需重新登录');
    }
  }

  Future<String?> logout() async {
    if (!mounted || _id == null || state.busy) return null;
    _generation++;
    state = PortalState(busy: true, data: state.data);
    try {
      final revoked = await _client.runPortalSignOut(
        () => _backend.portalLogout(_id),
      );
      final message = revoked ? '已退出登录' : '本机已退出登录；服务器未能确认下线，建议稍后在设备列表中检查。';
      if (mounted) state = PortalState(expired: true, message: message);
      return message;
    } catch (e) {
      if (mounted) state = PortalState(data: state.data, message: e.toString());
      return e.toString();
    }
  }

  Future<void> refresh() async {
    final id = _id;
    final revision = _revision;
    if (!mounted || id == null || revision == null || state.busy) return;
    _generation++;
    state = PortalState(data: state.data, synced: state.synced, busy: true);
    PortalOverview? account;
    try {
      account = await _backend.portalOverview(id);
      if (!mounted || state.expired) return;
      final updated = DateTime.now();
      if (!account.downloadable) {
        state = PortalState(
          data: account,
          synced: updated,
          message: account.accountIssue ?? '当前没有可用节点，请联系管理员检查账号权限或节点状态',
        );
        return;
      }
      state = PortalState(data: account, synced: updated, busy: true);
      final result = await _backend.syncPortalConfig(id, revision);
      if (mounted && !state.expired) {
        if (revision != _revision && result != PortalUpdate.saved) {
          state = const PortalState();
          return await refresh();
        }
        state = PortalState(data: account, synced: updated, update: result);
      }
    } catch (e) {
      if (!mounted || state.expired) return;
      final expired = _authError(e);
      if (revision != _revision) {
        state = const PortalState();
        return await refresh();
      }
      state = PortalState(
        data: expired ? null : account ?? state.data,
        synced: expired ? null : state.synced,
        expired: expired,
        message: e is ClientError ? e.userMessage : '暂时无法同步账号信息，请稍后重试',
      );
    } finally {
      if (mounted) _scheduleReadiness();
    }
  }

  @override
  void dispose() {
    if (_poll) WidgetsBinding.instance.removeObserver(this);
    _readiness?.cancel();
    _timer?.cancel();
    _afterRotation?.cancel();
    super.dispose();
  }
}
