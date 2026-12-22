import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../bridge/client_backend.dart';
import '../bridge/mobile_client_backend.dart';
import '../models/client_models.dart';
import '../models/portal.dart';

enum NavPage { overview, nodes, profiles, logs, settings }

class ProgressBannerState {
  const ProgressBannerState({required this.label, this.progress});

  final String label;
  final double? progress;
}

typedef ModeRestore = ({
  String profileId,
  int revision,
  ProxyMode mode,
  LocalProxyRoutingMode routing,
});

bool _canStartSession(AppSnapshot snap) =>
    (snap.phase == ConnectionPhase.disconnected ||
        snap.phase == ConnectionPhase.failed) &&
    !snap.cleanupRequired &&
    snap.sessionId == null &&
    snap.operationId == null &&
    snap.recoveryItems.isEmpty;

bool _canStartMode(AppSnapshot snap, ModeRestore previous) =>
    _canStartSession(snap) &&
    snap.savedProfile?.id == previous.profileId &&
    snap.savedProfile?.revision == previous.revision;

class ClientUiState {
  const ClientUiState({
    required this.snapshot,
    this.initialized = false,
    this.page = NavPage.overview,
    this.searchQuery = '',
    this.protocolFilter = '全部',
    this.logLevelFilter,
    this.pauseLogScroll = false,
    this.mobileDrawerOpen = false,
    this.toastMessage,
    this.coreProgress,
    this.ruleStageProgress,
    this.updateProgress,
    this.checkingUpdate = false,
    this.downloadingUpdate = false,
    this.updateBannerDismissed = false,
    this.busyAction = false,
    this.signingOut = false,
    this.reconnectSeconds = 0,
    this.modeRestore,
  });

  final AppSnapshot snapshot;
  final bool initialized;
  final NavPage page;
  final String searchQuery;
  final String protocolFilter;
  final LogLevel? logLevelFilter;
  final bool pauseLogScroll;
  final bool mobileDrawerOpen;
  final String? toastMessage;
  final ProgressBannerState? coreProgress;
  final ProgressBannerState? ruleStageProgress;
  final ProgressBannerState? updateProgress;
  final bool checkingUpdate;
  final bool downloadingUpdate;
  final bool updateBannerDismissed;
  final bool busyAction;
  final bool signingOut;
  final int reconnectSeconds;
  bool get reconnectPending => reconnectSeconds > 0;
  final ModeRestore? modeRestore;

  ClientUiState copyWith({
    AppSnapshot? snapshot,
    bool? initialized,
    NavPage? page,
    String? searchQuery,
    String? protocolFilter,
    LogLevel? Function()? logLevelFilter,
    bool? pauseLogScroll,
    bool? mobileDrawerOpen,
    String? Function()? toastMessage,
    ProgressBannerState? Function()? coreProgress,
    ProgressBannerState? Function()? ruleStageProgress,
    ProgressBannerState? Function()? updateProgress,
    bool? checkingUpdate,
    bool? downloadingUpdate,
    bool? updateBannerDismissed,
    bool? busyAction,
    bool? signingOut,
    int? reconnectSeconds,
    ModeRestore? Function()? modeRestore,
  }) => ClientUiState(
    snapshot: snapshot ?? this.snapshot,
    initialized: initialized ?? this.initialized,
    page: page ?? this.page,
    searchQuery: searchQuery ?? this.searchQuery,
    protocolFilter: protocolFilter ?? this.protocolFilter,
    logLevelFilter: logLevelFilter != null
        ? logLevelFilter()
        : this.logLevelFilter,
    pauseLogScroll: pauseLogScroll ?? this.pauseLogScroll,
    mobileDrawerOpen: mobileDrawerOpen ?? this.mobileDrawerOpen,
    toastMessage: toastMessage != null ? toastMessage() : this.toastMessage,
    coreProgress: coreProgress != null ? coreProgress() : this.coreProgress,
    ruleStageProgress: ruleStageProgress != null
        ? ruleStageProgress()
        : this.ruleStageProgress,
    updateProgress: updateProgress != null
        ? updateProgress()
        : this.updateProgress,
    checkingUpdate: checkingUpdate ?? this.checkingUpdate,
    downloadingUpdate: downloadingUpdate ?? this.downloadingUpdate,
    updateBannerDismissed: updateBannerDismissed ?? this.updateBannerDismissed,
    busyAction: busyAction ?? this.busyAction,
    signingOut: signingOut ?? this.signingOut,
    reconnectSeconds: reconnectSeconds ?? this.reconnectSeconds,
    modeRestore: modeRestore == null ? this.modeRestore : modeRestore(),
  );
}

final clientBackendProvider = Provider<ClientBackend>((ref) {
  if (Platform.isWindows) return RustClientBackend();
  return MobileClientBackend(
    platformLabel: Platform.isMacOS ? 'macOS' : 'Android',
  );
});

final clientControllerProvider =
    StateNotifierProvider<ClientController, ClientUiState>((ref) {
      final backend = ref.watch(clientBackendProvider);
      return ClientController(backend);
    });

class ClientController extends StateNotifier<ClientUiState> {
  ClientController(this._backend)
    : super(ClientUiState(snapshot: AppSnapshot.empty()));

  final ClientBackend _backend;

  // The same command may be reached from a card, the sidebar and the tray.
  // Launch it once per target and share its completion across those surfaces.
  final _pendingCommands = <Record, Future<void>>{};

  Future<void> _once(Record key, Future<void> Function() command) {
    final pending = _pendingCommands[key];
    if (pending != null) return pending;
    final result = Completer<void>();
    _pendingCommands[key] = result.future;
    result.complete(
      Future<void>.sync(command).whenComplete(() {
        _pendingCommands.remove(key);
      }),
    );
    return result.future;
  }

  StreamSubscription<Map<String, dynamic>>? _eventSub;
  Timer? _streamRetry;
  int _failures = 0;
  List<LogEntry>? pausedLogs;
  List<LogEntry>? pausedStartupDiagnostics;
  Timer? _toastTimer;
  Timer? _reconnect;
  Timer? _cooldown;
  DateTime? _lastUpdateCheckAt;
  Future<void> Function(ProfileSummary)? onTunReconnect;
  bool _checkingRecovery = false;
  bool _exiting = false;
  bool get _stopping => _exiting || !mounted || state.signingOut;
  bool _switchingMode = false;
  ModeRestore? _pendingSwitch;

  static const Duration _configRetryDelay = Duration(milliseconds: 1200);

  Timer? _configTimer;
  Timer? _configRetryTimer;
  Completer<void>? _configWait;
  int _configEpoch = 0;
  bool _applyingConfig = false;
  Completer<void>? _startupSettled;

  void _cancelConfigApply() {
    _configTimer?.cancel();
    _configTimer = null;
    _configRetryTimer?.cancel();
    _configRetryTimer = null;
    _completeConfigWait();
    _configEpoch++;
    _settleStart();
  }

  void _completeConfigWait() {
    if (_configWait != null && !_configWait!.isCompleted) {
      _configWait!.complete();
    }
    _configWait = null;
  }

  void _settleStart() {
    _startupSettled?.complete();
    _startupSettled = null;
  }

  Future<bool> _waitConfigApply(int epoch, Duration delay) async {
    if (!mounted || _stopping || epoch != _configEpoch) return false;
    _configRetryTimer?.cancel();
    _completeConfigWait();
    final waiter = _configWait = Completer<void>();
    _configRetryTimer = Timer(delay, () {
      _configRetryTimer = null;
      _completeConfigWait();
    });
    await waiter.future;
    return mounted && !_stopping && epoch == _configEpoch;
  }

  bool _isRetryableError(ClientError? err) {
    if (err == null) return false;
    if (err.code == 'operation_cancelled' || err.code == 'elevation_denied') {
      return false;
    }
    return err.retryable ||
        const {
          'readiness_timeout',
          'ipc_disconnected',
          'busy',
          'kernel_exited',
          'port_conflict',
          'elevation_failed',
        }.contains(err.code);
  }

  Future<bool> _recoverTransientPending(int epoch) async {
    if (!mounted ||
        _stopping ||
        epoch != _configEpoch ||
        state.snapshot.phase != ConnectionPhase.recoveryPending ||
        state.snapshot.cleanupRequired ||
        state.snapshot.needsTunConsent) {
      return false;
    }
    if (!await _waitConfigApply(epoch, _configRetryDelay)) return false;
    if (state.snapshot.phase != ConnectionPhase.recoveryPending ||
        state.snapshot.cleanupRequired ||
        state.snapshot.needsTunConsent) {
      return state.snapshot.phase == ConnectionPhase.disconnected &&
          state.snapshot.recoveryItems.isEmpty &&
          !state.snapshot.cleanupRequired;
    }
    try {
      final recovered = await _backend.recheckRecovery();
      if (!mounted || _stopping || epoch != _configEpoch) return false;
      _acceptSnapshot(recovered);
    } catch (_) {
      if (!mounted || _stopping || epoch != _configEpoch) return false;
      try {
        _acceptSnapshot(await _backend.getSnapshot());
      } catch (_) {}
    }
    return mounted &&
        !_stopping &&
        epoch == _configEpoch &&
        state.snapshot.phase == ConnectionPhase.disconnected &&
        state.snapshot.recoveryItems.isEmpty &&
        !state.snapshot.cleanupRequired;
  }

  bool _canApply(AppSnapshot snap) {
    final saved = snap.savedProfile;
    return !_stopping &&
        !_switchingMode &&
        snap.hasPendingConfig &&
        snap.sessionId != null &&
        snap.operationId == null &&
        snap.recoveryItems.isEmpty &&
        !snap.cleanupRequired &&
        snap.core.verified &&
        saved != null &&
        !saved.requiresNodeSelection &&
        saved.canActivate &&
        saved.checkPassed &&
        saved.rulesReady &&
        snap.effectiveProxyMode == snap.preferences.proxyMode &&
        (snap.runningProfile == null ||
            (snap.runningProfile!.id == saved.id &&
                saved.lastGoodRevision == snap.runningProfile!.revision));
  }

  void _scheduleConfigApply() {
    _configTimer?.cancel();
    final snap = state.snapshot;
    if (_applyingConfig ||
        !_canApply(snap) ||
        !snap.preferences.autoApplyConfig ||
        snap.needsTunConsent) {
      return;
    }
    final sid = snap.sessionId;
    _configTimer = Timer(const Duration(milliseconds: 900), () {
      if (!mounted || state.snapshot.sessionId != sid) return;
      unawaited(applyPendingConfig(automatic: true));
    });
  }

  // connect() returns an operation ID before the helper has finished starting.
  // A failure is final only after the network cleanup snapshot has arrived.
  Future<({bool connected, ClientError? error})> _attemptStart(
    int epoch,
    ProfileSummary target,
  ) async {
    ClientError? thrown;
    try {
      await _submitStart(target);
    } on ClientError catch (e) {
      thrown = e;
      if (!mounted || epoch != _configEpoch) {
        return (connected: false, error: e);
      }
      _acceptSnapshot(await _backend.getSnapshot());
    } catch (_) {
      if (!mounted || epoch != _configEpoch) {
        return (connected: false, error: null);
      }
      _acceptSnapshot(await _backend.getSnapshot());
      if (state.snapshot.phase != ConnectionPhase.failed) rethrow;
    }
    if (!mounted || epoch != _configEpoch) {
      return (connected: false, error: thrown);
    }
    _acceptSnapshot(await _backend.getSnapshot());
    if (!mounted || epoch != _configEpoch) {
      return (connected: false, error: thrown);
    }
    if (state.snapshot.phase.isBusyStarting || state.snapshot.cleanupRequired) {
      final settled = _startupSettled = Completer<void>();
      // A stream reconnect can miss the final snapshot. Only poll while
      // waiting for this particular operation, never launch another start.
      while (!settled.isCompleted) {
        try {
          await settled.future.timeout(const Duration(seconds: 3));
        } on TimeoutException {
          if (mounted && epoch == _configEpoch) {
            _acceptSnapshot(await _backend.getSnapshot());
          }
        }
      }
    }
    if (!mounted || epoch != _configEpoch) {
      return (connected: false, error: thrown);
    }
    final snap = state.snapshot;
    return (
      connected: snap.phase == ConnectionPhase.connected,
      error: snap.lastError ?? thrown,
    );
  }

  Future<void> applyPendingConfig({bool automatic = false}) async {
    final before = state.snapshot;
    if (_applyingConfig || !_canApply(before)) {
      if (!automatic) showToast('当前配置暂不能安全重连，请检查配置和连接状态');
      return;
    }
    if (automatic &&
        (!before.preferences.autoApplyConfig || before.needsTunConsent)) {
      return;
    }
    final target = before.savedProfile!;
    final previous = before.activeProfile!;
    final mode = before.effectiveProxyMode;
    _configTimer?.cancel();
    _applyingConfig = true;
    final epoch = ++_configEpoch;
    bool current() => mounted && !_stopping && epoch == _configEpoch;
    bool ready(int revision) {
      if (!current()) return false;
      final snap = state.snapshot;
      return snap.sessionId == null &&
          snap.operationId == null &&
          !snap.cleanupRequired &&
          snap.recoveryItems.isEmpty &&
          snap.core.verified &&
          snap.savedProfile?.id == target.id &&
          snap.savedProfile?.revision == revision &&
          snap.savedProfile!.canActivate &&
          snap.effectiveProxyMode == mode &&
          (!automatic || !snap.needsTunConsent) &&
          (snap.phase == ConnectionPhase.disconnected ||
              snap.phase == ConnectionPhase.failed);
    }

    try {
      // Re-read persisted state before breaking a working connection.
      final live = await _backend.getSnapshot();
      if (!current()) return;
      _acceptSnapshot(live);
      if (!current() ||
          live.sessionId != before.sessionId ||
          state.snapshot.sessionId != before.sessionId ||
          state.snapshot.savedProfile?.revision != target.revision ||
          !_canApply(state.snapshot) ||
          !_canApply(live) ||
          live.savedProfile?.id != target.id ||
          live.savedProfile?.revision != target.revision ||
          live.effectiveProxyMode != mode ||
          live.preferences.ipRouting != before.preferences.ipRouting ||
          live.preferences.localProxyPort !=
              before.preferences.localProxyPort ||
          live.preferences.bypassLocalAddresses !=
              before.preferences.bypassLocalAddresses ||
          (automatic &&
              (!live.preferences.autoApplyConfig || live.needsTunConsent))) {
        return;
      }
      showToast('正在重新连接以应用配置…');
      final stopped = await _backend.disconnect(sessionId: live.sessionId);
      if (!current()) return;
      _acceptSnapshot(stopped);
      if (state.snapshot.phase == ConnectionPhase.recoveryPending &&
          mode == ProxyMode.tun &&
          !state.snapshot.needsTunConsent) {
        showToast('正在等待网络状态还原…');
        final cleared = await _recoverTransientPending(epoch);
        if (!current()) return;
        if (!cleared) {
          showToast('网络状态尚未完全还原，请在概览页点击检查恢复');
          return;
        }
      }
      if (!ready(target.revision) ||
          state.snapshot.phase != ConnectionPhase.disconnected) {
        return;
      }

      var attempt = await _attemptStart(epoch, target);
      if (!current()) return;
      if (attempt.connected) {
        final connected = state.snapshot;
        if (connected.activeProfile?.id == target.id &&
            connected.activeProfile?.revision == target.revision) {
          showToast('已重新连接，配置 v${target.revision} 已生效');
        }
        return;
      }
      if (attempt.error?.code == 'operation_cancelled' ||
          attempt.error?.code == 'elevation_denied') {
        return;
      }

      // If TUN cleanup briefly lagged into recovery_pending, verify once before deciding.
      var recoveredFromPending = false;
      if (state.snapshot.phase == ConnectionPhase.recoveryPending &&
          mode == ProxyMode.tun &&
          !state.snapshot.needsTunConsent) {
        showToast('重连中断，正在检查网络还原后重试…');
        recoveredFromPending = await _recoverTransientPending(epoch);
        if (!current()) return;
        if (!recoveredFromPending) {
          showToast('重连失败且网络尚未完全还原，请点击检查恢复');
          return;
        }
      }

      // Retry the new configuration once after a brief settle pause for transient
      // startup failures (e.g. TUN readiness timeout, Wintun busy, or IPC drop).
      final canAutoRetryTarget =
          !state.snapshot.needsTunConsent &&
          ready(target.revision) &&
          (recoveredFromPending || _isRetryableError(attempt.error));
      if (canAutoRetryTarget) {
        if (!recoveredFromPending) {
          showToast('重连失败，正在自动重试一次…');
          if (!await _waitConfigApply(epoch, _configRetryDelay)) return;
        }
        if (!state.snapshot.needsTunConsent && ready(target.revision)) {
          attempt = await _attemptStart(epoch, target);
          if (!current()) return;
          if (attempt.connected) {
            final connected = state.snapshot;
            if (connected.activeProfile?.id == target.id &&
                connected.activeProfile?.revision == target.revision) {
              showToast('自动重试重连成功，配置 v${target.revision} 已生效');
            }
            return;
          }
          if (attempt.error?.code == 'operation_cancelled' ||
              attempt.error?.code == 'elevation_denied') {
            return;
          }
          if (state.snapshot.phase == ConnectionPhase.recoveryPending &&
              mode == ProxyMode.tun &&
              !state.snapshot.needsTunConsent) {
            recoveredFromPending = await _recoverTransientPending(epoch);
            if (!current()) return;
          }
        }
      }

      final result = state.snapshot;
      if (result.phase == ConnectionPhase.recoveryPending) {
        if (mode == ProxyMode.tun) {
          showToast('重连失败且网络尚未完全还原，请点击检查恢复');
        }
        return;
      }
      if (result.phase == ConnectionPhase.disconnected &&
          attempt.error != null &&
          !_isRetryableError(attempt.error) &&
          !recoveredFromPending) {
        showToast('重连失败：${attempt.error!.userMessage}');
        return;
      }
      final failedForRollback =
          result.phase == ConnectionPhase.failed ||
          (result.phase == ConnectionPhase.disconnected &&
              (recoveredFromPending || _isRetryableError(attempt.error)));
      if (!failedForRollback ||
          !ready(target.revision) ||
          attempt.error?.code == 'operation_cancelled' ||
          attempt.error?.code == 'elevation_denied') {
        return;
      }

      // Roll back exactly once. A new save or a manual operation supersedes this attempt.
      if (previous.revision != target.revision) {
        if (result.savedProfile?.lastGoodRevision != previous.revision) return;
        await _backend.rollbackProfile(
          target.id,
          expectedRevision: target.revision,
          previousNode: live.activeNode,
        );
        if (!current()) return;
        _acceptSnapshot(await _backend.getSnapshot());
        if (!ready(previous.revision)) return;
      }
      final prefs = state.snapshot.preferences;
      final local = mode == ProxyMode.localProxy;
      if (prefs.ipRouting != live.preferences.ipRouting ||
          prefs.appRouting != live.preferences.appRouting ||
          (local &&
              (prefs.localProxyPort != live.preferences.localProxyPort ||
                  prefs.bypassLocalAddresses !=
                      live.preferences.bypassLocalAddresses))) {
        return;
      }
      if ((live.activeIpRouting != null &&
              live.activeIpRouting != prefs.ipRouting) ||
          (live.activeAppRouting != null &&
              live.activeAppRouting != prefs.appRouting) ||
          (local &&
              (live.effectiveLocalProxyPort != prefs.localProxyPort ||
                  live.activeBypassLocalAddresses != null &&
                      live.activeBypassLocalAddresses !=
                          prefs.bypassLocalAddresses))) {
        final saved = await _savePreferences(
          prefs.copyWith(
            ipRouting: live.activeIpRouting,
            appRouting: live.activeAppRouting,
            localProxyPort: local ? live.effectiveLocalProxyPort : null,
            bypassLocalAddresses: local
                ? live.activeBypassLocalAddresses
                : null,
          ),
        );
        if (!saved || !ready(previous.revision)) return;
      }
      if (state.snapshot.needsTunConsent) {
        showToast('启动失败，已恢复原配置。请确认管理员授权后重新连接');
        return;
      }
      showToast('启动失败，正在恢复原连接…');
      var restore = await _attemptStart(epoch, previous);
      if (!current()) return;
      if (!restore.connected &&
          restore.error?.code != 'operation_cancelled' &&
          restore.error?.code != 'elevation_denied') {
        var restoreRecovered = false;
        if (state.snapshot.phase == ConnectionPhase.recoveryPending &&
            mode == ProxyMode.tun &&
            !state.snapshot.needsTunConsent) {
          restoreRecovered = await _recoverTransientPending(epoch);
          if (!current()) return;
        }
        if (!state.snapshot.needsTunConsent &&
            ready(previous.revision) &&
            (restoreRecovered || _isRetryableError(restore.error))) {
          if (!restoreRecovered) {
            showToast('恢复连接失败，正在再试一次…');
            if (!await _waitConfigApply(epoch, _configRetryDelay)) return;
          }
          if (!state.snapshot.needsTunConsent && ready(previous.revision)) {
            restore = await _attemptStart(epoch, previous);
            if (!current()) return;
          }
        }
      }
      if (current()) {
        showToast(
          state.snapshot.phase == ConnectionPhase.connected &&
                  state.snapshot.activeProfile?.revision == previous.revision
              ? '新配置启动失败，已恢复原连接'
              : '恢复连接失败，已停止重试，请查看日志',
        );
      }
    } catch (e) {
      if (current()) showToast('应用配置失败：$e');
    } finally {
      _applyingConfig = false;
      _configRetryTimer?.cancel();
      _configRetryTimer = null;
      _completeConfigWait();
      _settleStart();
      if (current() &&
          state.snapshot.sessionId == before.sessionId &&
          (state.snapshot.savedProfile?.revision != target.revision ||
              state.snapshot.preferences.ipRouting !=
                  before.preferences.ipRouting ||
              state.snapshot.preferences.appRouting !=
                  before.preferences.appRouting ||
              state.snapshot.preferences.localProxyPort !=
                  before.preferences.localProxyPort ||
              state.snapshot.preferences.bypassLocalAddresses !=
                  before.preferences.bypassLocalAddresses)) {
        _scheduleConfigApply();
      }
    }
  }

  Future<List<NodeMeasurement>> probeNodes(
    String sessionId,
    List<String> members,
  ) => _backend.probeNodes(sessionId, members);

  void cancelReconnect() {
    _reconnect?.cancel();
    _reconnect = null;
    if (mounted && state.reconnectPending) {
      state = state.copyWith(reconnectSeconds: 0);
    }
  }

  // Track submissions until Rust has assigned the operation ID. Otherwise a
  // simultaneous quit could read an idle snapshot before the bridge dispatches.
  final _submittedStarts = <Future<String>>{};

  Future<void> _submitStart(ProfileSummary profile) async {
    if (_stopping) return;
    final request = _backend.connect(profile.id, profile.revision);
    _submittedStarts.add(request);
    try {
      await request;
    } finally {
      _submittedStarts.remove(request);
    }
  }

  bool get stoppingForExit => _stopping;
  int _exitAttempt = 0;

  void resumeAfterExitCancelled() {
    _exitAttempt++;
    _exiting = false;
  }

  /// Return a reason to keep the window open, or null after verified teardown.
  /// The timeout abandons this attempt, never a cleanup already running in Rust.
  Future<String?> prepareForExit({
    Duration timeout = const Duration(seconds: 15),
    void Function(String)? progress,
  }) async {
    stopForExit();
    final attempt = ++_exitAttempt;
    bool current() => mounted && _stopping && attempt == _exitAttempt;
    const superseded = '退出操作已取消';
    Future<String?> verify() async {
      if (_submittedStarts.isNotEmpty) {
        progress?.call('正在等待上次连接操作返回…');
        try {
          await Future.wait(_submittedStarts.toList());
        } catch (_) {
          // A rejected start may still have left a journal. Inspect it below.
        }
        if (!current()) return superseded;
      }
      progress?.call('正在检查当前连接…');
      var snap = await _backend.getSnapshot();
      if (!current()) return superseded;
      _acceptSnapshot(snap);
      // Cancel a pending start before waiting for the lifecycle lock. The
      // kernel may already be ready by then, so inspect the returned session.
      if (snap.phase.isBusyStarting && snap.operationId != null) {
        progress?.call('正在取消连接并还原网络…');
        snap = await _backend.cancelOperation(snap.operationId!);
        if (!current()) return superseded;
        _acceptSnapshot(snap);
      }
      if (snap.phase.isConnectedOrDegraded ||
          snap.phase == ConnectionPhase.disconnecting ||
          snap.cleanupRequired ||
          snap.sessionId != null) {
        progress?.call(
          snap.effectiveProxyMode == ProxyMode.localProxy
              ? '正在关闭代理并还原 Windows 系统代理…'
              : '正在关闭代理并还原网卡、路由和 DNS…',
        );
        // Rust serializes this with any disconnect that is already in progress.
        snap = await _backend.disconnect(sessionId: snap.sessionId);
        if (!current()) return superseded;
        _acceptSnapshot(snap);
      }
      progress?.call('正在确认网络已恢复正常…');
      // Never silently elevate to repair a TUN ledger during exit.
      if (snap.recoveryItems.every(
        (item) => item.category == 'system_proxy' || item.category == 'ledger',
      )) {
        snap = await _backend.recheckRecovery();
        if (!current()) return superseded;
        _acceptSnapshot(snap);
      }
      if (!snap.readyToExit) return snap.exitBlockReason;
      progress?.call('正在清理未完成的账号登录…');
      final portalRevoked = await _backend.cleanupUnusedPortalLogins();
      if (!current()) return superseded;
      if (!portalRevoked) {
        return '部分临时登录会话尚未获得服务器下线确认。请检查网络后重试；仍然退出只会结束本机程序。';
      }
      final after = await _backend.getSnapshot();
      if (!current()) return superseded;
      _acceptSnapshot(after);
      return state.snapshot.readyToExit ? null : state.snapshot.exitBlockReason;
    }

    try {
      return await verify().timeout(timeout);
    } on TimeoutException {
      return '等待网络清理超时，后台可能仍在恢复中。请稍候再试，强行退出可能导致网页打不开或代理残留。';
    } catch (_) {
      return '未能确认代理已完全关闭或系统代理已还原，请检查网络状态后重试。';
    } finally {
      if (current()) _exitAttempt++;
    }
  }

  void stopForExit() {
    _exiting = true;
    _cancelConfigApply();
    dismissModeRestore();
    cancelReconnect();
  }

  void _considerReconnect(AppSnapshot before, AppSnapshot after) {
    final profile = after.savedProfile;
    if (_stopping ||
        !after.preferences.autoReconnect ||
        after.phase != ConnectionPhase.failed ||
        after.lastError?.code != 'kernel_exited' ||
        after.recoveryItems.isNotEmpty ||
        after.sessionId != null ||
        after.operationId != null ||
        profile == null ||
        !profile.canActivate ||
        before.activeProfile?.id != profile.id ||
        before.activeProfile?.revision != profile.revision ||
        !after.core.verified) {
      cancelReconnect();
      return;
    }
    if (!before.phase.isConnectedOrDegraded ||
        _cooldown != null ||
        _reconnect != null) {
      return;
    }
    final mode = before.effectiveProxyMode;
    if (after.effectiveProxyMode != mode) return;
    const delaySeconds = 5;
    state = state.copyWith(reconnectSeconds: delaySeconds);
    _reconnect = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (timer.tick < delaySeconds) {
        state = state.copyWith(reconnectSeconds: delaySeconds - timer.tick);
        return;
      }
      cancelReconnect();
      if (!mounted || _stopping) return;
      final now = state.snapshot;
      if (now.phase != ConnectionPhase.failed ||
          now.lastError?.code != 'kernel_exited' ||
          now.savedProfile?.id != profile.id ||
          now.savedProfile?.revision != profile.revision ||
          now.recoveryItems.isNotEmpty ||
          now.sessionId != null ||
          now.operationId != null ||
          now.effectiveProxyMode != mode ||
          !now.core.verified ||
          !now.savedProfile!.canActivate ||
          !now.preferences.autoReconnect) {
        return;
      }
      _cooldown = Timer(const Duration(minutes: 5), () {
        _cooldown = null;
      });
      if (mode == ProxyMode.tun && !now.capabilities.tunServiceInstalled) {
        // Only a fresh user action may launch an elevated UAC process.
        unawaited(onTunReconnect?.call(profile));
      } else {
        unawaited(connectActive());
      }
    });
  }

  AppSnapshot get currentSnapshot => state.snapshot;
  ModeRestore? get modeRestore => state.modeRestore;

  // The portal provider is disposed as soon as Rust removes the account.
  // Keep teardown and the final snapshot refresh on the longer-lived controller.
  Future<T> runPortalSignOut<T>(Future<T> Function() action) async {
    if (_stopping) throw StateError('正在退出，请稍候');
    state = state.copyWith(signingOut: true);
    _cancelConfigApply();
    dismissModeRestore();
    cancelReconnect();
    try {
      return await action();
    } finally {
      try {
        _acceptSnapshot(await _backend.getSnapshot());
      } finally {
        if (mounted) state = state.copyWith(signingOut: false);
      }
    }
  }

  Future<void> initialize({String? dataDir}) async {
    try {
      final snap = await _backend.initApp(dataDir: dataDir);
      state = state.copyWith(snapshot: snap, initialized: true);
      _listenEvents();
      if (snap.preferences.autoCheckUpdates &&
          _supportsAppUpdateCheck(snap.capabilities)) {
        unawaited(checkAppUpdate(silent: true));
      }
    } catch (e) {
      state = state.copyWith(initialized: true);
      showToast(e.toString());
    }
  }

  bool _supportsAppUpdateCheck(PlatformCapabilities caps) =>
      caps.canInstallCore || caps.supportsTun || Platform.isAndroid;

  void onAppBackgrounded() {
    if (_stopping || !state.initialized) return;
    unawaited(_backend.setAppForeground(false));
  }

  void onAppResumed() {
    if (_stopping || !state.initialized) return;
    unawaited(_backend.setAppForeground(true));
    final snap = state.snapshot;
    if (!snap.preferences.autoCheckUpdates ||
        !_supportsAppUpdateCheck(snap.capabilities)) {
      return;
    }
    final last = _lastUpdateCheckAt;
    if (last != null &&
        DateTime.now().difference(last) < const Duration(minutes: 5)) {
      return;
    }
    unawaited(checkAppUpdate(silent: true));
  }

  // Commands and stream events can complete in either order.
  void _acceptSnapshot(AppSnapshot snap) {
    if (mounted && snap.seq >= state.snapshot.seq) {
      final before = state.snapshot;
      if (before.portalProfileId != null &&
          snap.portalProfileId == null &&
          !snap.profiles.any((p) => p.id == before.portalProfileId)) {
        pausedLogs = null;
        pausedStartupDiagnostics = null;
        _cooldown?.cancel();
        _cooldown = null;
        state = state.copyWith(
          page: NavPage.overview,
          mobileDrawerOpen: false,
          searchQuery: '',
          protocolFilter: '全部',
          pauseLogScroll: false,
          logLevelFilter: () => null,
          toastMessage: () => null,
        );
      }
      final justSwitched = _pendingSwitch != null;
      final previous = _pendingSwitch ?? state.modeRestore;
      if (previous != null &&
          !snap.phase.isBusyStarting &&
          !snap.cleanupRequired) {
        _pendingSwitch = null;
        final offer = !_stopping && _canStartMode(snap, previous);
        state = state.copyWith(
          snapshot: snap,
          modeRestore: () => offer ? previous : null,
        );
        if (offer && justSwitched && !_switchingMode) _tryRestoreFailedMode();
      } else {
        state = state.copyWith(snapshot: snap);
      }
      if (!snap.phase.isBusyStarting && !snap.cleanupRequired) _settleStart();
      if (before.sessionId != snap.sessionId || !snap.hasPendingConfig) {
        _configTimer?.cancel();
      } else if (before.savedProfile?.revision != snap.savedProfile?.revision ||
          before.phase != snap.phase) {
        _scheduleConfigApply();
      }
      if (!_applyingConfig) _considerReconnect(before, snap);
    }
  }

  void _retryEvents() {
    if (!mounted || _streamRetry != null) return;
    _failures++;
    if (_failures == 2) showToast('实时状态中断，正在重新同步');
    _streamRetry = Timer(
      Duration(seconds: 1 << (_failures - 1).clamp(0, 5)),
      () async {
        _streamRetry = null;
        if (!mounted) return;
        _listenEvents();
        try {
          _acceptSnapshot(await _backend.getSnapshot());
        } catch (_) {
          _retryEvents();
        }
      },
    );
  }

  void _listenEvents() {
    _eventSub?.cancel();
    try {
      _eventSub = _backend.subscribeEvents().listen(
        _onEvent,
        onError: (_) => _retryEvents(),
        onDone: _retryEvents,
        cancelOnError: true,
      );
    } catch (_) {
      _retryEvents();
    }
  }

  void _onEvent(Map<String, dynamic> event) {
    if (!mounted) return;
    try {
      final kind = event['kind'] as String?;
      final seq = (event['seq'] as num?)?.toInt();
      if (seq != null && seq <= state.snapshot.seq) return;
      _failures = 0;
      switch (kind) {
        case 'snapshot':
          final rawSnap = event['snapshot'];
          if (rawSnap is Map<String, dynamic>) {
            final next = AppSnapshot.fromJson(rawSnap);
            if (next.seq >= state.snapshot.seq) {
              _acceptSnapshot(next);
            }
          }
        case 'traffic_tick':
          final sid = event['session_id'] as String?;
          if (sid != null && sid == state.snapshot.sessionId) {
            final dl = (event['download_bps'] as num?)?.toInt();
            final ul = (event['upload_bps'] as num?)?.toInt();
            if (dl == null || ul == null || dl < 0 || ul < 0) return;
            final dlTotal = (event['downlink_total'] as num?)?.toInt();
            final ulTotal = (event['uplink_total'] as num?)?.toInt();
            final proxyDlTotal = (event['proxy_downlink_total'] as num?)
                ?.toInt();
            final proxyUlTotal = (event['proxy_uplink_total'] as num?)?.toInt();
            final connsIn = (event['connections_in'] as num?)?.toInt();
            final connsOut = (event['connections_out'] as num?)?.toInt();
            final memBytes = (event['memory_bytes'] as num?)?.toInt();
            final goroutines = (event['goroutines'] as num?)?.toInt();
            final elapsed =
                (event['elapsed_secs'] as num?)?.toInt() ??
                state.snapshot.elapsedSecs;
            final ts =
                (event['observed_at_ms'] as num?)?.toInt() ??
                DateTime.now().millisecondsSinceEpoch;
            final history = [
              for (final p in state.snapshot.trafficHistory)
                if (p.timestampMs < ts && ts - p.timestampMs < 60000) p,
            ];
            final earlier = event['earlier_traffic'];
            if (earlier is List) {
              for (final row in earlier.whereType<Map<String, dynamic>>()) {
                final time = row['timestamp_ms'];
                final down = row['download_bps'];
                final up = row['upload_bps'];
                if (time is! int ||
                    down is! int ||
                    up is! int ||
                    down < 0 ||
                    up < 0 ||
                    time >= ts ||
                    ts - time >= 60000 ||
                    (history.isNotEmpty && time <= history.last.timestampMs)) {
                  continue;
                }
                history.add(
                  TrafficPoint(
                    timestampMs: time,
                    downloadBps: down,
                    uploadBps: up,
                  ),
                );
              }
            }
            history.add(
              TrafficPoint(timestampMs: ts, downloadBps: dl, uploadBps: ul),
            );
            final trimmed = history.length > 60
                ? history.sublist(history.length - 60)
                : history;
            state = state.copyWith(
              snapshot: state.snapshot.copyWith(
                seq: seq,
                downloadBps: dl,
                uploadBps: ul,
                downlinkTotal: dlTotal,
                uplinkTotal: ulTotal,
                proxyDownlinkTotal: proxyDlTotal,
                proxyUplinkTotal: proxyUlTotal,
                connectionsIn: connsIn,
                connectionsOut: connsOut,
                memoryBytes: memBytes,
                goroutines: goroutines,
                elapsedSecs: elapsed,
                trafficHistory: trimmed,
              ),
            );
          }
        case 'log_appended':
          final rawEntry = event['entry'];
          if (rawEntry is Map<String, dynamic>) {
            final entry = LogEntry.fromJson(rawEntry);
            final nextLogs = [entry, ...state.snapshot.logs];
            final trimmed = nextLogs.length > 500
                ? nextLogs.sublist(0, 500)
                : nextLogs;
            state = state.copyWith(
              snapshot: state.snapshot.copyWith(seq: seq, logs: trimmed),
            );
          }
        case 'core_progress':
          final done = (event['bytes_done'] as num?)?.toDouble() ?? 0;
          final total = (event['bytes_total'] as num?)?.toDouble();
          final pct = (total != null && total > 0)
              ? (done / total).clamp(0.0, 1.0)
              : null;
          final mb = (done / (1024 * 1024)).toStringAsFixed(1);
          final totalMb = total != null
              ? (total / (1024 * 1024)).toStringAsFixed(1)
              : '?';
          state = state.copyWith(
            coreProgress: () => ProgressBannerState(
              label: '正在下载代理核心 $mb / $totalMb MB…',
              progress: pct,
            ),
          );
        case 'rule_stage_progress':
          final completed = (event['completed'] as num?)?.toInt() ?? 0;
          final total = (event['total'] as num?)?.toInt() ?? 0;
          final pct = total > 0 ? (completed / total).clamp(0.0, 1.0) : null;
          state = state.copyWith(
            ruleStageProgress: () => ProgressBannerState(
              label: '正在下载分流规则（$completed / $total），当前连接不受影响。',
              progress: pct,
            ),
          );
        case 'update_progress':
          final done = (event['bytes_done'] as num?)?.toDouble() ?? 0;
          final total = (event['bytes_total'] as num?)?.toDouble();
          final pct = (total != null && total > 0)
              ? (done / total).clamp(0.0, 1.0)
              : null;
          final mb = (done / (1024 * 1024)).toStringAsFixed(1);
          final totalMb = total != null
              ? (total / (1024 * 1024)).toStringAsFixed(1)
              : '?';
          state = state.copyWith(
            updateProgress: () => ProgressBannerState(
              label: '正在下载新版本安装包 $mb / $totalMb MB…',
              progress: pct,
            ),
          );
      }
    } catch (_) {
      _retryEvents();
    }
  }

  void setPage(NavPage page) {
    state = state.copyWith(page: page, mobileDrawerOpen: false);
  }

  void setSearchQuery(String query) {
    state = state.copyWith(searchQuery: query);
  }

  void setProtocolFilter(String filter) {
    state = state.copyWith(protocolFilter: filter);
  }

  void setLogLevelFilter(LogLevel? level) {
    state = state.copyWith(logLevelFilter: () => level);
  }

  void togglePauseLogScroll() {
    pausedLogs = state.pauseLogScroll ? null : state.snapshot.logs;
    pausedStartupDiagnostics = state.pauseLogScroll
        ? null
        : state.snapshot.startupDiagnostics;
    state = state.copyWith(pauseLogScroll: pausedLogs != null);
  }

  void setMobileDrawer(bool open) {
    state = state.copyWith(mobileDrawerOpen: open);
  }

  void showToast(String message) {
    if (!mounted) return;
    _toastTimer?.cancel();
    state = state.copyWith(toastMessage: () => message);
    _toastTimer = Timer(const Duration(milliseconds: 2800), () {
      if (mounted) {
        state = state.copyWith(toastMessage: () => null);
      }
    });
  }

  Future<void> updatePreferences(UserPreferences prefs) async {
    await _savePreferences(prefs);
  }

  Future<bool> _savePreferences(UserPreferences prefs) async {
    if (!prefs.autoReconnect ||
        prefs.proxyMode != state.snapshot.preferences.proxyMode) {
      cancelReconnect();
    }
    final previous = state.snapshot.preferences;
    final configChanged =
        prefs.autoApplyConfig != previous.autoApplyConfig ||
        prefs.ipRouting != previous.ipRouting ||
        prefs.appRouting != previous.appRouting ||
        prefs.mobile.requiresTunnelRestart(previous.mobile) ||
        prefs.localProxyPort != previous.localProxyPort ||
        prefs.bypassLocalAddresses != previous.bypassLocalAddresses;
    if (configChanged) _configTimer?.cancel();
    // Optimistically update UI immediately, then persist in Rust.
    state = state.copyWith(
      snapshot: state.snapshot.copyWith(preferences: prefs),
    );
    try {
      final saved = await _backend.updatePreferences(prefs);
      if (!mounted) return false;
      state = state.copyWith(
        snapshot: state.snapshot.copyWith(preferences: saved),
      );
      if (configChanged) _scheduleConfigApply();
      return true;
    } catch (e) {
      if (!mounted) return false;
      if (identical(state.snapshot.preferences, prefs)) {
        state = state.copyWith(
          snapshot: state.snapshot.copyWith(preferences: previous),
        );
      }
      showToast(e.toString());
      return false;
    }
  }

  Future<void> toggleHighContrast() => updatePreferences(
    state.snapshot.preferences.copyWith(
      highContrast: !state.snapshot.preferences.highContrast,
    ),
  );

  Future<void> toggleSidebarCollapsed() => updatePreferences(
    state.snapshot.preferences.copyWith(
      sidebarCollapsed: !state.snapshot.preferences.sidebarCollapsed,
    ),
  );

  Future<void> setSidebarWidth(double width) => updatePreferences(
    state.snapshot.preferences.copyWith(
      sidebarWidth: width.clamp(180.0, 480.0),
    ),
  );

  Future<void> toggleCloseToTray() => updatePreferences(
    state.snapshot.preferences.copyWith(
      closeToTray: !state.snapshot.preferences.closeToTray,
    ),
  );

  Future<void> markCloseNoticeShown() => updatePreferences(
    state.snapshot.preferences.copyWith(closeNoticeShown: true),
  );

  Future<bool> setProxyMode(
    ProxyMode mode, {
    LocalProxyRoutingMode? routing,
  }) async {
    final prefs = state.snapshot.preferences;
    if (prefs.proxyMode == mode &&
        (routing == null || prefs.localProxyRoutingMode == routing)) {
      return true;
    }
    if (!await _savePreferences(
      prefs.copyWith(proxyMode: mode, localProxyRoutingMode: routing),
    )) {
      return false;
    }
    dismissModeRestore();
    showToast('已设为${mode.label}，下次连接时生效');
    return true;
  }

  void dismissModeRestore() {
    _pendingSwitch = null;
    if (mounted && state.modeRestore != null) {
      state = state.copyWith(modeRestore: () => null);
    }
  }

  void _tryRestoreFailedMode() {
    final previous = state.modeRestore;
    final snap = state.snapshot;
    if (previous == null ||
        !snap.preferences.autoApplyConfig ||
        snap.phase != ConnectionPhase.failed ||
        snap.lastError?.code == 'operation_cancelled' ||
        snap.lastError?.code == 'elevation_denied' ||
        previous.mode == ProxyMode.tun &&
            !snap.capabilities.tunServiceInstalled) {
      return;
    }
    showToast('代理模式切换失败，正在恢复原来的连接…');
    unawaited(restorePreviousMode());
  }

  Future<void> restorePreviousMode() async {
    final previous = state.modeRestore;
    if (previous == null || _switchingMode || _stopping) return;
    if (!_canStartMode(state.snapshot, previous)) {
      dismissModeRestore();
      return;
    }
    _switchingMode = true;
    try {
      final saved = await _savePreferences(
        state.snapshot.preferences.copyWith(
          proxyMode: previous.mode,
          localProxyRoutingMode: previous.routing,
        ),
      );
      if (!mounted ||
          !saved ||
          _stopping ||
          !_canStartMode(state.snapshot, previous)) {
        return;
      }
      await connectActive();
    } finally {
      _switchingMode = false;
    }
  }

  Future<void> switchProxyModeAndReconnect(
    ProxyMode mode, {
    LocalProxyRoutingMode? routing,
  }) async {
    if (_switchingMode || _applyingConfig || _stopping) return;
    final before = state.snapshot;
    if (!before.phase.isConnectedOrDegraded) {
      if (!before.phase.isBusyStarting &&
          before.phase != ConnectionPhase.disconnecting) {
        await setProxyMode(mode, routing: routing);
      }
      return;
    }
    final profile = before.savedProfile;
    if (before.effectiveProxyMode == mode || profile == null) return;
    final previous = (
      profileId: profile.id,
      revision: profile.revision,
      mode: before.effectiveProxyMode,
      routing: before.effectiveRoutingMode,
    );
    _switchingMode = true;
    try {
      await disconnectActive();
      if (!mounted || _stopping || !_canStartMode(state.snapshot, previous)) {
        return;
      }
      final saved = await _savePreferences(
        state.snapshot.preferences.copyWith(
          proxyMode: mode,
          localProxyRoutingMode: routing,
        ),
      );
      if (!mounted || _stopping || !_canStartMode(state.snapshot, previous)) {
        return;
      }
      if (!saved || state.snapshot.preferences.proxyMode != mode) {
        state = state.copyWith(modeRestore: () => previous);
        return;
      }
      await connectActive(restoreOnFailure: previous);
    } finally {
      _switchingMode = false;
      if (mounted && !_stopping) _tryRestoreFailedMode();
    }
  }

  Future<void> setRoutingMode(LocalProxyRoutingMode mode) => _once((
    'routing',
    state.snapshot.sessionId,
    mode,
  ), () => _setRoutingMode(mode));

  Future<void> _setRoutingMode(LocalProxyRoutingMode mode) async {
    try {
      final snap = await _backend.setRoutingMode(mode);
      _acceptSnapshot(snap);
      final isMobileTun =
          !snap.capabilities.supportsLocalProxy && snap.capabilities.supportsTun;
      showToast(
        snap.phase == ConnectionPhase.connected
            ? (isMobileTun ? '已实时切换为${mode.label}' : '本地代理已切换为${mode.label}')
            : (isMobileTun
                  ? '已保存${mode.label}，下次连接时生效'
                  : '已保存${mode.label}，下次以本地代理启动时生效'),
      );
    } catch (e) {
      try {
        _acceptSnapshot(await _backend.getSnapshot());
      } catch (_) {}
      showToast(e.toString());
    }
  }

  Future<void> setSystemProxy(bool enabled) => _once((
    'systemProxy',
    state.snapshot.sessionId,
    enabled,
  ), () => _setSystemProxy(enabled));

  Future<void> _setSystemProxy(bool enabled) async {
    try {
      final snap = await _backend.setSystemProxy(enabled);
      _acceptSnapshot(snap);
      showToast(
        snap.phase == ConnectionPhase.connected
            ? (enabled ? '已开启 Windows 系统代理' : '已关闭 Windows 系统代理')
            : (enabled ? '启动本地代理时将自动设置系统代理' : '已关闭启动时自动设置系统代理'),
      );
    } catch (e) {
      try {
        _acceptSnapshot(await _backend.getSnapshot());
      } catch (_) {}
      showToast(e.toString());
    }
  }

  String get configApplyNotice {
    if (!_canApply(state.snapshot)) return '请检查配置后手动重连';
    if (state.snapshot.needsTunConsent) return '请在概览确认授权重连';
    return state.snapshot.preferences.autoApplyConfig ? '即将自动重连' : '重连后生效';
  }

  Future<bool> setIpRouting(IpRouting routing) async {
    final prefs = state.snapshot.preferences;
    if (routing == prefs.ipRouting) return true;
    if (!await _savePreferences(prefs.copyWith(ipRouting: routing))) {
      return false;
    }
    final pending = state.snapshot.hasPendingConfig;
    showToast(pending ? 'IP 分流已保存，$configApplyNotice' : 'IP 分流已保存');
    return true;
  }

  Future<bool> setAppRouting(AppRouting routing) async {
    final prefs = state.snapshot.preferences;
    if (routing == prefs.appRouting) return true;
    if (!await _savePreferences(prefs.copyWith(appRouting: routing))) {
      return false;
    }
    final pending = state.snapshot.hasPendingConfig;
    showToast(pending ? '软件分流已保存，$configApplyNotice' : '软件分流已保存');
    return true;
  }

  Future<List<WindowsAppEntry>> listWindowsApps() =>
      _backend.listWindowsApps();

  Future<bool> updateMobileSettings(
    MobileProxySettings mobile, {
    String? toastLabel,
  }) async {
    final prefs = state.snapshot.preferences;
    if (mobile == prefs.mobile) return true;
    final needsReconnect = prefs.mobile.requiresTunnelRestart(mobile);
    if (!await _savePreferences(prefs.copyWith(mobile: mobile))) {
      return false;
    }
    if (mobile.system.excludeFromRecents !=
        prefs.mobile.system.excludeFromRecents) {
      unawaited(_backend.setExcludeFromRecents(mobile.system.excludeFromRecents));
    }
    final label = toastLabel ?? '移动端设置';
    final pending = needsReconnect && state.snapshot.hasPendingConfig;
    showToast(pending ? '$label已保存，$configApplyNotice' : '$label已保存');
    return true;
  }

  Future<bool> addDomainToLocalWhitelist(String rawDomain) async {
    final domain = normalizeDomainEntry(rawDomain);
    if (domain == null) {
      showToast('域名格式无效：$rawDomain');
      return false;
    }
    final mobile = state.snapshot.preferences.mobile;
    if (mobile.localWhitelistDomains.contains(domain)) {
      showToast('「$domain」已在本地直连白名单中');
      return true;
    }
    return updateMobileSettings(
      mobile.copyWith(
        localWhitelistDomains: [...mobile.localWhitelistDomains, domain],
      ),
      toastLabel: '直连白名单（$domain）',
    );
  }

  Future<bool> addIpToLocalWhitelist(String rawIp) async {
    final cidr = normalizeIpCidr(rawIp);
    if (cidr == null) {
      showToast('IP 或网段无效：$rawIp');
      return false;
    }
    final mobile = state.snapshot.preferences.mobile;
    if (mobile.localWhitelistIps.contains(cidr)) {
      showToast('「$cidr」已在本地直连白名单中');
      return true;
    }
    return updateMobileSettings(
      mobile.copyWith(localWhitelistIps: [...mobile.localWhitelistIps, cidr]),
      toastLabel: '直连白名单（$cidr）',
    );
  }

  Future<bool> addPackageToCustomRule(
    String packageName,
    MobileRuleAction action, {
    String? appName,
    String? outboundTag,
  }) async {
    final pkg = packageName.trim();
    if (pkg.isEmpty) return false;
    final mobile = state.snapshot.preferences.mobile;
    final label = (appName != null && appName.isNotEmpty) ? appName : pkg;
    final rule = MobileCustomRule(
      id: 'app-${DateTime.now().millisecondsSinceEpoch}',
      name: '$label · ${action.label}',
      enabled: true,
      action: action,
      outboundTag: outboundTag,
      packages: [pkg],
    );
    return updateMobileSettings(
      mobile.copyWith(customRules: [rule, ...mobile.customRules]),
      toastLabel: '应用分流规则（$label → ${rule.actionLabel}）',
    );
  }

  Future<void> resetNetworkConnections() async {
    final ok = await _backend.resetNetworkConnections();
    showToast(ok ? '已重置网络并清理活跃连接' : '重置网络失败，请确认已连接');
  }

  Future<OutletIpInfo?> refreshOutletIp({bool silent = false}) async {
    final info = await _backend.refreshOutletIp();
    final snap = await _backend.getSnapshot();
    _acceptSnapshot(snap);
    if (!silent) {
      showToast(
        info != null ? '当前出口：${info.displayLabel}' : '未能获取出口 IP，请检查网络',
      );
    }
    return info;
  }

  Stream<List<LiveConnection>> watchLiveConnections() =>
      _backend.watchLiveConnections();

  Future<List<LiveConnection>> getLiveConnections() =>
      _backend.getLiveConnections();

  Future<bool> closeLiveConnection(String id) =>
      _backend.closeLiveConnection(id);

  Future<bool> closeAllLiveConnections() async {
    final ok = await _backend.closeAllLiveConnections();
    if (ok) showToast('已断开全部活跃连接');
    return ok;
  }

  Future<InstalledAppsResult> listInstalledApps() =>
      _backend.listInstalledApps();

  Future<AppIconBytes?> getAppIcon(String packageName) =>
      _backend.getAppIcon(packageName);

  Future<RouteDiagnosisResult> diagnoseRoute({
    String? domain,
    String? ip,
    String? packageName,
    String? wifiSsid,
    String? networkType,
    int? port,
  }) => _backend.diagnoseRoute(
    domain: domain,
    ip: ip,
    packageName: packageName,
    wifiSsid: wifiSsid,
    networkType: networkType,
    port: port,
  );

  Future<TrafficStatsSnapshot> getTrafficStats() => _backend.getTrafficStats();

  Future<void> clearTrafficStats() async {
    await _backend.clearTrafficStats();
    showToast('已清空本地流量统计');
  }

  Future<MobileSystemStatus> getMobileSystemStatus() =>
      _backend.getMobileSystemStatus();

  Future<bool> requestIgnoreBatteryOptimizations() =>
      _backend.requestIgnoreBatteryOptimizations();

  Future<bool> openAppSettings() => _backend.openAppSettings();

  Future<bool> setLocalProxyPort(int port) async {
    if (port < minLocalProxyPort || port > maxLocalProxyPort) {
      showToast('代理端口须在 $minLocalProxyPort–$maxLocalProxyPort 之间');
      return false;
    }
    if (state.snapshot.preferences.localProxyPort == port) {
      showToast('本地代理端口未变化');
      return true;
    }
    if (!await _savePreferences(
      state.snapshot.preferences.copyWith(localProxyPort: port),
    )) {
      return false;
    }
    final connectedLocal =
        state.snapshot.phase.isConnectedOrDegraded &&
        state.snapshot.effectiveProxyMode == ProxyMode.localProxy;
    showToast(
      connectedLocal ? '端口 $port 已保存，$configApplyNotice' : '本地代理端口已保存为 $port',
    );
    return true;
  }

  Future<void> toggleBypassLocalAddresses() async {
    final next = !state.snapshot.preferences.bypassLocalAddresses;
    if (!await _savePreferences(
      state.snapshot.preferences.copyWith(bypassLocalAddresses: next),
    )) {
      return;
    }
    final connectedLocal =
        state.snapshot.phase.isConnectedOrDegraded &&
        state.snapshot.effectiveProxyMode == ProxyMode.localProxy;
    if (connectedLocal) {
      showToast('局域网绕过设置已保存，$configApplyNotice');
    }
  }

  Future<void> downloadOfficialCore() async {
    if (state.busyAction) return;
    final ver = state.snapshot.core.targetVersion;
    final bundled = state.snapshot.core.bundled;
    state = state.copyWith(
      busyAction: true,
      coreProgress: () => ProgressBannerState(
        label: bundled
            ? '正在从内置包校验并安装代理核心（sing-box v$ver）…'
            : '正在下载代理核心（sing-box v$ver）…',
      ),
    );
    try {
      await _backend.prepareCoreOnline();
      final snap = await _backend.getSnapshot();
      _acceptSnapshot(snap);
      showToast('代理核心（sing-box v${snap.core.targetVersion}）安装成功');
    } catch (e) {
      showToast(e.toString());
    } finally {
      state = state.copyWith(busyAction: false, coreProgress: () => null);
    }
  }

  Future<void> importCoreZip(String zipPath) async {
    if (state.busyAction) return;
    state = state.copyWith(
      busyAction: true,
      coreProgress: () => const ProgressBannerState(label: '正在验证离线代理核心压缩包…'),
    );
    try {
      await _backend.prepareCoreOffline(zipPath);
      final snap = await _backend.getSnapshot();
      _acceptSnapshot(snap);
      showToast('离线代理核心验证通过并已安装');
    } catch (e) {
      showToast(e.toString());
    } finally {
      state = state.copyWith(busyAction: false, coreProgress: () => null);
    }
  }

  Future<void> connectActive({ModeRestore? restoreOnFailure}) => _once((
    'connect',
    state.snapshot.savedProfile?.id,
    state.snapshot.savedProfile?.revision,
  ), () => _connectActive(restoreOnFailure: restoreOnFailure));

  Future<void> _connectActive({ModeRestore? restoreOnFailure}) async {
    if (_stopping || !_canStartSession(state.snapshot)) return;
    _cancelConfigApply();
    dismissModeRestore();
    cancelReconnect();
    final profile = state.snapshot.activeProfile;
    if (profile == null) {
      showToast('请先添加并启用配置');
      return;
    }
    if (profile.requiresNodeSelection) {
      setPage(NavPage.nodes);
      showToast('首选节点已不在当前配置中，请重新选择节点');
      return;
    }
    try {
      _pendingSwitch = restoreOnFailure;
      await _submitStart(profile);
      final snap = await _backend.getSnapshot();
      _acceptSnapshot(snap);
    } catch (e) {
      if (!mounted) return;
      try {
        _acceptSnapshot(await _backend.getSnapshot());
      } catch (_) {
        if (_pendingSwitch != null) _retryEvents();
      }
      if (mounted) showToast(e.toString());
    }
  }

  Future<void> disconnectActive() => _once((
    'disconnect',
    state.snapshot.sessionId,
  ), () => _disconnectActive());

  Future<void> _disconnectActive() async {
    _cancelConfigApply();
    cancelReconnect();
    try {
      final snap = await _backend.disconnect(
        sessionId: state.snapshot.sessionId,
      );
      _acceptSnapshot(snap);
    } catch (e) {
      showToast(e.toString());
    }
  }

  Future<void> cancelCurrentOperation() => _once((
    'cancel',
    state.snapshot.operationId,
  ), () => _cancelCurrentOperation());

  Future<void> _cancelCurrentOperation() async {
    _cancelConfigApply();
    dismissModeRestore();
    cancelReconnect();
    final op = state.snapshot.operationId;
    if (op == null) return;
    try {
      final snap = await _backend.cancelOperation(op);
      _acceptSnapshot(snap);
      showToast(
        snap.phase == ConnectionPhase.recoveryPending
            ? '已取消启动，请核查网络恢复'
            : '已取消启动',
      );
    } catch (e) {
      showToast(e.toString());
    }
  }

  Future<void> resyncSession() =>
      _once(('resync', state.snapshot.sessionId), () => _resyncSession());

  Future<void> _resyncSession() async {
    try {
      final snap = await _backend.resyncSession();
      _acceptSnapshot(snap);
      showToast('已重新同步连接状态');
    } catch (e) {
      showToast(e.toString());
    }
  }

  Future<void> recheckRecovery() async {
    if (_checkingRecovery || _stopping) return;
    _checkingRecovery = true;
    try {
      final snap = await _backend.recheckRecovery();
      _acceptSnapshot(snap);
      showToast(
        snap.phase == ConnectionPhase.recoveryPending
            ? '仍检测到未还原的网络设置，请查看详情'
            : '检查通过，网络设置已恢复正常',
      );
    } catch (e) {
      showToast(e.toString());
    } finally {
      _checkingRecovery = false;
    }
  }

  Future<void> selectNode(String memberTag) => _once((
    'node',
    state.snapshot.activeProfileId,
    state.snapshot.sessionId,
    memberTag,
  ), () => _selectNode(memberTag));

  Future<void> _selectNode(String memberTag) async {
    final profile = state.snapshot.activeProfile;
    final group = state.snapshot.activeGroup ?? profile?.selectorTag ?? 'pick';
    try {
      final snap = await _backend.selectNode(
        sessionId: state.snapshot.sessionId,
        groupTag: group,
        memberTag: memberTag,
      );
      _acceptSnapshot(snap);
      showToast(
        snap.phase == ConnectionPhase.connected
            ? '已切换至节点：${profile?.nodeLabel(memberTag) ?? memberTag}'
            : '已记住首选节点，下次连接时自动使用',
      );
    } catch (e) {
      final snap = await _backend.getSnapshot();
      _acceptSnapshot(snap);
      showToast(e.toString());
    }
  }

  Future<ImportPreview> previewImportFile(
    String filePath, {
    String? suggestedName,
  }) => _backend.previewImportFile(filePath, suggestedName: suggestedName);

  Future<String> portalHealth(String base) => _backend.portalHealth(base);

  Future<PortalAnnouncementList> portalPublicAnnouncements(String base) =>
      _backend.portalPublicAnnouncements(base);

  Future<void> dismissPublicAnnouncement(String token) async {
    final trimmed = token.trim();
    if (trimmed.isEmpty) return;
    final current = state.snapshot.preferences.dismissedPublicAnnouncements;
    if (current.contains(trimmed)) return;
    final next = [...current, trimmed];
    final capped = next.length > 50 ? next.sublist(next.length - 50) : next;
    await updatePreferences(
      state.snapshot.preferences.copyWith(dismissedPublicAnnouncements: capped),
    );
  }

  Future<bool> setPortalBaseUrl(String baseUrl) => _savePreferences(
    state.snapshot.preferences.copyWith(portalBaseUrl: baseUrl),
  );

  Future<String> portalInvitation(String baseUrl) =>
      _backend.portalInvitation(baseUrl);

  Future<bool> portalRegister({
    required String baseUrl,
    required String userName,
    required String password,
    required String displayName,
    required String invite,
  }) => _backend.portalRegister(
    baseUrl: baseUrl,
    userName: userName,
    password: password,
    displayName: displayName,
    invite: invite,
  );

  Future<PortalLoginStep> previewPortalLogin({
    required String baseUrl,
    required String userName,
    required String password,
    String? profileId,
    String? server,
    String? routing,
  }) => _backend.previewPortalLogin(
    baseUrl: baseUrl,
    userName: userName,
    password: password,
    profileId: profileId,
    server: server,
    routing: routing,
  );

  Future<PortalLoginStep> resumePortalLogin(String waitingId, String? server) =>
      _backend.resumePortalLogin(waitingId, server);

  Future<void> discardPortalLogin(String candidateId) async {
    try {
      final revoked = await _backend.discardPortalLogin(candidateId);
      if (!revoked && mounted) {
        showToast('服务器未确认临时会话下线，将在退出前重试。');
      }
    } on ClientError catch (e) {
      if (mounted) showToast(e.userMessage);
    }
  }

  Future<ImportPreview> previewPortalScope(String profileId, String? server) =>
      _backend.previewPortalScope(profileId, server);

  Future<ImportPreview> previewPortalRouting(
    String profileId, {
    String? routing,
  }) => _backend.previewPortalRouting(profileId, routing: routing);

  Future<ImportPreview> previewImportUrl(
    String rawUrl, {
    required bool allowHttp,
    String? suggestedName,
  }) => _backend.previewImportUrl(
    rawUrl,
    allowHttp: allowHttp,
    suggestedName: suggestedName,
  );

  Future<ImportPreview> refreshProfilePreview(
    String profileId, {
    required bool allowHttp,
  }) => _backend.refreshProfilePreview(profileId, allowHttp: allowHttp);

  Future<StageResult> stageRules(
    String previewId, {
    required String consentRawSha256,
    required bool consentHttpRules,
  }) async {
    state = state.copyWith(
      ruleStageProgress: () =>
          const ProgressBannerState(label: '正在下载分流规则并检查配置是否可用…'),
    );
    try {
      return await _backend.stageRules(
        previewId,
        consentRawSha256: consentRawSha256,
        consentHttpRules: consentHttpRules,
      );
    } finally {
      state = state.copyWith(ruleStageProgress: () => null);
    }
  }

  Future<ProfileSummary> commitProfile(
    String stagedId, {
    required String profileName,
    int? expectedRevision,
    required bool activate,
  }) async {
    final summary = await _backend.commitProfile(
      stagedId,
      profileName: profileName,
      expectedRevision: expectedRevision,
      activate: activate,
    );
    final snap = await _backend.getSnapshot();
    _acceptSnapshot(snap);
    showToast(
      snap.hasPendingConfig && snap.activeProfileId == summary.id
          ? '已保存 v${summary.revision}，$configApplyNotice'
          : '已保存配置「${summary.name}」',
    );
    return summary;
  }

  Future<ProfileSummary> savePreviewOnly(
    String previewId, {
    required String profileName,
  }) async {
    final summary = await _backend.savePreviewOnly(
      previewId,
      profileName: profileName,
    );
    final snap = await _backend.getSnapshot();
    _acceptSnapshot(snap);
    showToast('已仅保存配置「${summary.name}」');
    return summary;
  }

  Future<void> activateProfile(
    String profileId, {
    required bool disconnectIfConnected,
  }) async {
    _cancelConfigApply();
    try {
      final snap = await _backend.activateProfile(
        profileId,
        disconnectIfConnected: disconnectIfConnected,
      );
      _acceptSnapshot(snap);
      showToast('已切换当前配置');
    } catch (e) {
      showToast(e.toString());
    }
  }

  Future<void> deactivateProfile(String id) async {
    _cancelConfigApply();
    try {
      _acceptSnapshot(await _backend.deactivateProfile(id));
      showToast('已停用当前配置（文件仍保留在本机）');
    } catch (e) {
      showToast(e.toString());
    }
  }

  Future<void> rollbackProfile(String profileId) async {
    _cancelConfigApply();
    try {
      final summary = await _backend.rollbackProfile(profileId);
      final snap = await _backend.getSnapshot();
      _acceptSnapshot(snap);
      showToast('已恢复到第 ${summary.revision} 版配置');
    } catch (e) {
      showToast(e.toString());
    }
  }

  Future<void> renameProfile(String profileId, String newName) async {
    try {
      await _backend.renameProfile(profileId, newName);
      final snap = await _backend.getSnapshot();
      _acceptSnapshot(snap);
      showToast('已重命名配置');
    } catch (e) {
      showToast(e.toString());
    }
  }

  Future<void> deleteProfile(String profileId) async {
    try {
      final snap = await _backend.deleteProfile(profileId);
      _acceptSnapshot(snap);
      showToast('已删除配置及本地缓存');
    } catch (e) {
      showToast(e.toString());
    }
  }

  Future<void> clearLogs() async {
    try {
      final snap = await _backend.clearLogs();
      if (!mounted) return;
      if (state.pauseLogScroll) togglePauseLogScroll();
      _acceptSnapshot(snap);
      showToast('已清空运行日志和故障记录');
    } catch (e) {
      if (!mounted) return;
      showToast(
        e is ClientError && e.code == 'storage'
            ? '故障记录文件被占用，未能删除，请稍后重试'
            : '清空日志失败，请重试',
      );
    }
  }

  Future<void> clearAllData({bool clearCore = false}) async {
    if (_stopping || state.busyAction || state.downloadingUpdate) return;
    state = state.copyWith(signingOut: true);
    _cancelConfigApply();
    dismissModeRestore();
    cancelReconnect();
    _cooldown?.cancel();
    _cooldown = null;
    pausedLogs = null;
    pausedStartupDiagnostics = null;
    String? toast;
    try {
      final result = await _backend.clearAllData(clearCore: clearCore);
      if (!mounted) return;
      _acceptSnapshot(result.snapshot);
      state = state.copyWith(
        page: NavPage.overview,
        mobileDrawerOpen: false,
        searchQuery: '',
        protocolFilter: '全部',
        logLevelFilter: () => null,
        pauseLogScroll: false,
        updateBannerDismissed: false,
        coreProgress: () => null,
        ruleStageProgress: () => null,
        updateProgress: () => null,
        modeRestore: () => null,
        reconnectSeconds: 0,
      );
      toast = result.hadPortalSession && !result.portalRevoked
          ? '已清除全部本机数据，但未能通知服务器下线，建议稍后在登录设备中检查'
          : clearCore
          ? '已清除全部本机数据（含代理核心），设置已恢复默认'
          : '已清除全部本机数据，设置已恢复默认';
    } catch (e) {
      try {
        _acceptSnapshot(await _backend.getSnapshot());
      } catch (_) {}
      toast = e is ClientError ? e.userMessage : '清除数据失败：$e';
    } finally {
      if (mounted) {
        state = state.copyWith(signingOut: false);
        if (toast != null) showToast(toast);
      }
    }
  }

  Future<String> exportSanitizedLogs() => _backend.exportSanitizedLogs();

  void dismissUpdateBanner() {
    if (mounted && !state.updateBannerDismissed) {
      state = state.copyWith(updateBannerDismissed: true);
    }
  }

  Future<void> toggleAutoCheckUpdates() => updatePreferences(
    state.snapshot.preferences.copyWith(
      autoCheckUpdates: !state.snapshot.preferences.autoCheckUpdates,
    ),
  );

  Future<AppUpdateInfo?> checkAppUpdate({bool silent = false}) async {
    if (state.checkingUpdate || state.downloadingUpdate) return null;
    _lastUpdateCheckAt = DateTime.now();
    final previousTag = state.snapshot.appUpdate.releaseTag;
    state = state.copyWith(checkingUpdate: true);
    try {
      final info = await _backend.checkAppUpdate();
      if (!mounted) return info;
      final shouldRevealBanner =
          info.hasUpdate && (!silent || info.releaseTag != previousTag);
      state = state.copyWith(
        snapshot: state.snapshot.copyWith(appUpdate: info),
        updateBannerDismissed: shouldRevealBanner
            ? false
            : state.updateBannerDismissed,
      );
      if (!silent) {
        if (info.isDownloaded) {
          showToast('新版本 v${info.latestVersion ?? ''} 安装包已就绪');
        } else if (info.hasUpdate) {
          showToast('发现新版本 v${info.latestVersion ?? ''}');
        } else {
          showToast(info.message ?? '当前已是最新版本');
        }
      }
      return info;
    } catch (e) {
      if (!mounted) return null;
      try {
        _acceptSnapshot(await _backend.getSnapshot());
      } catch (_) {}
      if (!silent) {
        showToast(e.toString());
      }
      return null;
    } finally {
      if (mounted) {
        state = state.copyWith(checkingUpdate: false);
      }
    }
  }

  Future<AppUpdateInfo?> downloadAppUpdate() async {
    if (state.downloadingUpdate || state.checkingUpdate) return null;
    state = state.copyWith(
      downloadingUpdate: true,
      updateProgress: () => const ProgressBannerState(label: '正在下载新版本安装包…'),
    );
    try {
      final info = await _backend.downloadAppUpdate();
      if (!mounted) return info;
      state = state.copyWith(
        snapshot: state.snapshot.copyWith(appUpdate: info),
        updateBannerDismissed: false,
      );
      showToast('新版本安装包下载完成，点击即可安装');
      return info;
    } catch (e) {
      if (mounted) showToast(e.toString());
      return null;
    } finally {
      if (mounted) {
        state = state.copyWith(
          downloadingUpdate: false,
          updateProgress: () => null,
        );
      }
    }
  }

  Future<bool> launchAppUpdateInstaller() async {
    try {
      await _backend.launchAppUpdateInstaller();
      if (mounted) {
        showToast(
          Platform.isAndroid
              ? '已拉起系统安装程序，请按提示完成更新'
              : '已打开安装向导，请按提示完成更新',
        );
      }
      return true;
    } catch (e) {
      if (mounted) showToast(e.toString());
      return false;
    }
  }

  Future<void> openReleasePage() async {
    try {
      await _backend.openReleasePage();
    } catch (e) {
      if (mounted) showToast(e.toString());
    }
  }

  @override
  void dispose() {
    _cancelConfigApply();
    _streamRetry?.cancel();
    _eventSub?.cancel();
    _toastTimer?.cancel();
    _reconnect?.cancel();
    _cooldown?.cancel();
    super.dispose();
  }
}
