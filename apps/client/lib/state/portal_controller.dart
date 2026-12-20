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
    this.announcements = const [],
    this.unreadAnnouncements = 0,
    this.announcementsSupported = false,
  });
  final PortalOverview? data;
  final PortalUpdate? update;
  final DateTime? synced;
  final bool busy, expired;
  final String? message;
  final List<PortalAnnouncement> announcements;
  final int unreadAnnouncements;
  final bool announcementsSupported;

  List<PortalAnnouncement> get effectiveAnnouncements {
    if (announcements.isNotEmpty) return announcements;
    if (!announcementsSupported && (data?.announcement.isNotEmpty ?? false)) {
      return [PortalAnnouncement.legacy(data!.announcement)];
    }
    return const [];
  }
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
  final connected = clientControllerProvider.select(
    (s) =>
        s.snapshot.phase == ConnectionPhase.connected &&
        s.snapshot.activeProfileId == id,
  );
  final controller = PortalController(
    ref.watch(clientBackendProvider),
    ref.watch(clientControllerProvider.notifier),
    id,
    ref.read(revision),
    poll: poll,
    connected: ref.read(connected),
  );
  ref.listen(revision, (_, next) {
    if (next != null) controller.onRevision(next);
  });
  ref.listen(connected, (_, next) {
    controller.onConnectionChanged(next);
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
    bool connected = false,
  }) : _connected = connected,
       super(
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
  bool _poll = false, _visible = false, _connected = false, _reading = false;
  int _generation = 0;

  bool get _fastReadiness {
    final data = state.data;
    if (data == null) return false;
    if (data.provisioning) return true;
    final pct = data.usagePercent;
    return pct != null && pct >= 90 && data.blocked != 'quota';
  }

  void onConnectionChanged(bool connected) {
    if (!mounted || _connected == connected) return;
    _connected = connected;
    _scheduleReadiness();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final visible =
        state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    if (_visible == visible) return;
    _visible = visible;
    _timer?.cancel();
    if (_visible) {
      _timer = Timer.periodic(const Duration(minutes: 15), (_) {
        if (!this.state.expired) unawaited(refresh());
      });
    }
    _scheduleReadiness();
  }

  void _scheduleReadiness() {
    _readiness?.cancel();
    if (!mounted || !(_visible || _connected) || state.expired || !_poll) {
      return;
    }
    _readiness = Timer(
      Duration(seconds: _fastReadiness ? 3 : 15),
      _readStatus,
    );
  }

  Future<PortalAnnouncementList?> _fetchAnnouncements(String id) async {
    try {
      return await _backend.portalAnnouncements(id);
    } catch (e) {
      if (_authError(e)) rethrow;
      return null;
    }
  }

  // Poll receipts without downloading the profile or the rules manifest.
  // A manual sync, rotation or logout always wins over an older poll.
  Future<void> _readStatus() async {
    final generation = _generation;
    final id = _id;
    if (!mounted || id == null || !(_visible || _connected) || state.expired) {
      return;
    }
    if (_reading || state.busy) {
      _scheduleReadiness();
      return;
    }
    _reading = true;
    try {
      final account = await _backend.portalReadiness(id);
      final annList = await _fetchAnnouncements(id);
      if (!mounted ||
          state.busy ||
          state.expired ||
          generation != _generation) {
        return;
      }
      final previous = state.data;
      if (account.downloadable &&
          (previous == null ||
              !previous.downloadable ||
              account.dnsWhitelistRevision != previous.dnsWhitelistRevision ||
              account.nodeNamesChanged(previous))) {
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
        announcements: annList?.items ?? state.announcements,
        unreadAnnouncements: annList?.unreadCount ?? state.unreadAnnouncements,
        announcementsSupported:
            annList?.supported ?? state.announcementsSupported,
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
          announcements: state.announcements,
          unreadAnnouncements: state.unreadAnnouncements,
          announcementsSupported: state.announcementsSupported,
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
      state = PortalState(
        data: state.data,
        synced: state.synced,
        announcements: state.announcements,
        unreadAnnouncements: state.unreadAnnouncements,
        announcementsSupported: state.announcementsSupported,
      );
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

  Future<DnsWhitelist> dnsWhitelist(String owner, {DnsWhitelist? update}) =>
      _authenticated((id) async {
        void checkOwner() {
          if (!mounted || id != owner ||
              _client.currentSnapshot.portalProfileId != owner ||
              _client.stoppingForExit) {
            throw StateError('账号已变化，请重新打开白名单');
          }
        }

        checkOwner();
        final result = await _backend.portalDnsWhitelist(id, update: update);
        checkOwner();
        return result;
      });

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

  Future<void> markAnnouncementsRead({
    List<String> ids = const [],
    bool all = false,
  }) async {
    if (!all && ids.isEmpty) return;
    final unread = await _authenticated(
      (id) => _backend.portalMarkAnnouncementsRead(id, ids: ids, all: all),
    );
    if (!mounted || state.expired) return;
    final now = DateTime.now();
    final idSet = ids.toSet();
    final updated = state.announcements
        .map(
          (item) => all || idSet.contains(item.id)
              ? item.copyWith(read: true, readAt: item.readAt ?? now)
              : item,
        )
        .toList(growable: false);
    state = PortalState(
      data: state.data,
      synced: state.synced,
      update: state.update,
      busy: state.busy,
      message: state.message,
      announcements: updated,
      unreadAnnouncements: unread,
      announcementsSupported: state.announcementsSupported,
    );
  }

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
    state = PortalState(
      busy: true,
      data: state.data,
      announcements: state.announcements,
      unreadAnnouncements: state.unreadAnnouncements,
      announcementsSupported: state.announcementsSupported,
    );
    try {
      final revoked = await _client.runPortalSignOut(
        () => _backend.portalLogout(_id),
      );
      final message = revoked ? '已退出登录' : '本机已退出登录；服务器未能确认下线，建议稍后在设备列表中检查。';
      if (mounted) state = PortalState(expired: true, message: message);
      return message;
    } catch (e) {
      if (mounted) {
        state = PortalState(
          data: state.data,
          message: e.toString(),
          announcements: state.announcements,
          unreadAnnouncements: state.unreadAnnouncements,
          announcementsSupported: state.announcementsSupported,
        );
      }
      return e.toString();
    }
  }

  Future<void> refresh() async {
    final id = _id;
    final revision = _revision;
    if (!mounted || id == null || revision == null || state.busy) return;
    _generation++;
    state = PortalState(
      data: state.data,
      synced: state.synced,
      busy: true,
      announcements: state.announcements,
      unreadAnnouncements: state.unreadAnnouncements,
      announcementsSupported: state.announcementsSupported,
    );
    PortalOverview? account;
    PortalAnnouncementList? annList;
    try {
      account = await _backend.portalOverview(id);
      annList = await _fetchAnnouncements(id);
      if (!mounted || state.expired) return;
      final updated = DateTime.now();
      final nextAnn = annList?.items ?? state.announcements;
      final nextUnread = annList?.unreadCount ?? state.unreadAnnouncements;
      final nextSupported = annList?.supported ?? state.announcementsSupported;
      if (!account.downloadable) {
        state = PortalState(
          data: account,
          synced: updated,
          message: account.accountIssue ?? '当前没有可用节点，请联系管理员检查账号权限或节点状态',
          announcements: nextAnn,
          unreadAnnouncements: nextUnread,
          announcementsSupported: nextSupported,
        );
        return;
      }
      state = PortalState(
        data: account,
        synced: updated,
        busy: true,
        announcements: nextAnn,
        unreadAnnouncements: nextUnread,
        announcementsSupported: nextSupported,
      );
      final result = await _backend.syncPortalConfig(id, revision);
      if (mounted && !state.expired) {
        if (revision != _revision && result != PortalUpdate.saved) {
          state = const PortalState();
          return await refresh();
        }
        state = PortalState(
          data: account,
          synced: updated,
          update: result,
          announcements: nextAnn,
          unreadAnnouncements: nextUnread,
          announcementsSupported: nextSupported,
        );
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
        announcements: expired
            ? const []
            : (annList?.items ?? state.announcements),
        unreadAnnouncements: expired
            ? 0
            : (annList?.unreadCount ?? state.unreadAnnouncements),
        announcementsSupported: expired
            ? false
            : (annList?.supported ?? state.announcementsSupported),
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
