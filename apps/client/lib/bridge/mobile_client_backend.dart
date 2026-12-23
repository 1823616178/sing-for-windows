import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/client_models.dart';
import '../models/portal.dart';
import 'android_vpn_bridge.dart';
import 'client_backend.dart';
import 'mobile_config_materializer.dart';
import 'mobile_portal_client.dart';
import 'mobile_traffic_stats.dart';
import 'mobile_updater.dart';

const _keepSnapshotValue = Object();
const _fallbackMobileAppVersion = '1.0.1';
const _maxLogs = 500;
const _maxDiagnostics = 20;
const _maxRuleBytes = 32 * 1024 * 1024;
const _ignoredOutboundTypes = <String>{
  'direct',
  'block',
  'dns',
  'selector',
  'urltest',
  'fallback',
  'shadowtls',
};

/// Mobile backend backed by the official sing-box libbox Android service,
/// pure-Dart SBM portal client, and GitHub Releases APK updater.
class MobileClientBackend extends RustClientBackend {
  MobileClientBackend({
    required this.platformLabel,
    AndroidVpnBridge? vpnBridge,
    Directory? storageDirectory,
    MobilePortalClient? portalClient,
    MobileUpdater? updater,
    bool allowLoopbackForTests = false,
  }) : vpnBridge = vpnBridge ?? AndroidVpnBridge(),
       _storageDirectoryOverride = storageDirectory,
       _portalClient =
           portalClient ?? MobilePortalClient(platformLabel: platformLabel),
       _updater = updater ?? MobileUpdater(),
       _allowLoopbackForTests = allowLoopbackForTests {
    _snapshot = _initialSnapshot();
  }

  final String platformLabel;
  final AndroidVpnBridge vpnBridge;
  final Directory? _storageDirectoryOverride;
  final MobilePortalClient _portalClient;
  final MobileUpdater _updater;
  final bool _allowLoopbackForTests;

  late AppSnapshot _snapshot;
  Directory? _dataDirectory;
  bool _initialized = false;
  Future<AppSnapshot>? _initialization;

  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final _connectionsEvents = StreamController<List<LiveConnection>>.broadcast();
  StreamSubscription<Map<String, dynamic>>? _nativeEventSub;
  Timer? _heartbeatTimer;

  String? _activeSessionId;
  DateTime? _connectedAt;
  ProfileSummary? _runningProfile;
  IpRouting? _activeIpRouting;
  MobileProxySettings? _activeMobileSettings;
  Map<String, dynamic>? _lastMaterializedConfig;
  int? _activeLocalMixedPort;
  String? _activeGroup;
  String? _activeNode;
  MobileClashApiClient? _clashApi;
  MobileTrafficStatsStore? _statsStore;
  int _connectionWatchers = 0;
  List<LiveConnection> _latestConnections = const [];
  int _sessionProxyDownTotal = 0;
  int _sessionProxyUpTotal = 0;
  Object? _outletProbe;
  List<String> _supportedAbis = const ['arm64-v8a'];
  int _lastNativeLogSeq = 0;
  int _localLogSeq = 1000000;
  final List<LogEntry> _logs = [];
  final List<LogEntry> _startupDiagnostics = [];
  final List<TrafficPoint> _trafficHistory = [];

  int _previewCounter = 0;
  final _profiles = <String, _MobileProfileRecord>{};
  final _sessions = <String, MobilePortalSession>{};
  final _previews = <String, _PendingMobilePreview>{};
  final _staged = <String, _PendingMobileStaged>{};
  final _pendingRevocations = <MobilePortalSession>[];
  _WaitingPortalLogin? _waitingLogin;
  ({String ownerId, int revision, Map<String, PortalNodeCatalogEntry> catalog})?
  _portalCatalogCache;

  bool get _isAndroid => platformLabel.toLowerCase() == 'android';

  ClientError _unsupportedError([String? operation]) => ClientError(
    code: 'unsupported_platform',
    stage: operation ?? 'launch',
    retryable: false,
    userMessage: operation == null
        ? '$platformLabel 暂不支持此代理服务操作。'
        : '$platformLabel 暂不支持$operation。',
  );

  Future<T> _unsupported<T>([String? operation]) async =>
      throw _unsupportedError(operation);

  AppSnapshot _initialSnapshot() {
    final android = _isAndroid;
    return AppSnapshot(
      seq: 0,
      phase: ConnectionPhase.disconnected,
      reachability: ReachabilityState.unchecked,
      core: CoreInfo(
        targetVersion: '1.14.10',
        targetArch: platformLabel,
        installed: false,
        verified: false,
        bundled: android,
        exeSha256: '',
        zipSha256: '',
        sourceUrl: '',
        downloadSizeBytes: 0,
        buildTags: const ['official-libbox'],
      ),
      profiles: const [],
      controlApiHealthy: false,
      elapsedSecs: 0,
      trafficHistory: const [],
      logs: const [],
      startupDiagnostics: const [],
      recoveryItems: const [],
      appVersion: _fallbackMobileAppVersion,
      appUpdate: const AppUpdateInfo.idle(
        currentVersion: _fallbackMobileAppVersion,
      ),
      preferences: const UserPreferences(
        closeToTray: false,
        autoSetSystemProxy: false,
        proxyMode: ProxyMode.tun,
      ),
      capabilities: PlatformCapabilities(
        supportsTun: android,
        supportsLocalProxy: false,
        supportsLiveSelect: android,
        supportsTraffic: android,
        canInstallCore: false,
        supportsTray: false,
        tunServiceInstalled: android,
      ),
    );
  }

  Directory get _profilesDirectory =>
      Directory(p.join(_dataDirectory!.path, 'profiles'));

  Directory get _rulesDirectory =>
      Directory(p.join(_dataDirectory!.path, 'rules'));

  Directory get _sessionsDirectory =>
      Directory(p.join(_dataDirectory!.path, 'sessions'));

  Directory get _runtimeDirectory =>
      Directory(p.join(_dataDirectory!.path, 'runtime'));

  Directory get _updatesDirectory =>
      Directory(p.join(_dataDirectory!.path, 'updates'));

  File get _preferencesFile =>
      File(p.join(_dataDirectory!.path, 'preferences.json'));

  File get _indexFile => File(p.join(_dataDirectory!.path, 'profiles.json'));

  File get _diagnosticsFile =>
      File(p.join(_dataDirectory!.path, 'diagnostics.json'));

  Future<Directory> _resolveDataDirectory(String? dataDir) async {
    if (dataDir != null && dataDir.trim().isNotEmpty) {
      return Directory(dataDir);
    }
    if (_storageDirectoryOverride != null) return _storageDirectoryOverride;
    try {
      return await getApplicationSupportDirectory();
    } catch (_) {
      final suffix = platformLabel.toLowerCase().replaceAll(
        RegExp(r'[^a-z0-9]+'),
        '-',
      );
      return Directory(
        p.join(Directory.systemTemp.path, 'chengliu-mobile-$suffix'),
      );
    }
  }

  @override
  Future<AppSnapshot> initApp({String? dataDir}) async {
    if (_initialized) return getSnapshot();
    final pending = _initialization;
    if (pending != null) return pending;
    final future = _initialize(dataDir);
    _initialization = future;
    try {
      return await future;
    } finally {
      _initialization = null;
    }
  }

  Future<AppSnapshot> _initialize(String? dataDir) async {
    _dataDirectory = await _resolveDataDirectory(dataDir);
    await _dataDirectory!.create(recursive: true);
    await _profilesDirectory.create(recursive: true);
    await _rulesDirectory.create(recursive: true);
    await _sessionsDirectory.create(recursive: true);
    await _runtimeDirectory.create(recursive: true);
    await _loadPreferences();
    await _loadDiagnostics();
    await _loadProfilesAndSessions();
    _statsStore = MobileTrafficStatsStore(
      File(p.join(_dataDirectory!.path, 'traffic_stats.json')),
    );
    await _statsStore!.load(
      retentionDays: _snapshot.preferences.mobile.system.statsRetentionDays,
    );
    if (_isAndroid &&
        vpnBridge.isSupported &&
        _snapshot.preferences.mobile.system.excludeFromRecents) {
      unawaited(vpnBridge.setExcludeFromRecents(true));
    }
    _initialized = true;
    await _refreshNativeState();
    _attachNativeEvents();
    return _snapshot;
  }

  void _attachNativeEvents() {
    if (!_isAndroid || !vpnBridge.isSupported) return;
    _nativeEventSub?.cancel();
    _nativeEventSub = vpnBridge.events().listen(
      _handleNativeEvent,
      onError: (_) {},
    );
  }

  void _ensureHeartbeat(bool active) {
    if (!active) {
      _heartbeatTimer?.cancel();
      _heartbeatTimer = null;
      return;
    }
    _heartbeatTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (_snapshot.phase == ConnectionPhase.connected && _connectedAt != null) {
        final elapsed = DateTime.now().difference(_connectedAt!).inSeconds;
        if (elapsed != _snapshot.elapsedSecs) {
          _snapshot = _replaceSnapshot(elapsedSecs: elapsed);
          _emitSnapshotEvent();
        }
      }
    });
  }

  void _handleNativeEvent(Map<String, dynamic> event) {
    final kind = event['kind']?.toString();
    switch (kind) {
      case 'traffic':
        if (_snapshot.phase != ConnectionPhase.connected ||
            _activeSessionId == null) {
          return;
        }
        final available = event['trafficAvailable'] == true;
        if (!available) return;
        final down = (event['downloadBps'] as num?)?.toInt() ?? 0;
        final up = (event['uploadBps'] as num?)?.toInt() ?? 0;
        final downTotal = (event['downlinkTotal'] as num?)?.toInt() ?? 0;
        final upTotal = (event['uplinkTotal'] as num?)?.toInt() ?? 0;
        final connsIn = (event['connectionsIn'] as num?)?.toInt() ?? 0;
        final connsOut = (event['connectionsOut'] as num?)?.toInt() ?? 0;
        final memBytes = (event['memoryBytes'] as num?)?.toInt() ?? 0;
        final goroutines = (event['goroutines'] as num?)?.toInt() ?? 0;
        final ts =
            (event['timestampMs'] as num?)?.toInt() ??
            DateTime.now().millisecondsSinceEpoch;
        final elapsed = _connectedAt == null
            ? _snapshot.elapsedSecs
            : DateTime.now().difference(_connectedAt!).inSeconds;
        final sysPrefs = _snapshot.preferences.mobile.system;
        _statsStore?.recordTrafficSample(
          timestampMs: ts,
          downloadBps: down,
          uploadBps: up,
          downlinkTotal: downTotal,
          uplinkTotal: upTotal,
          enabled: sysPrefs.enableTrafficStats,
          retentionDays: sysPrefs.statsRetentionDays,
        );
        _trafficHistory.removeWhere((p) => ts - p.timestampMs >= 60000);
        _trafficHistory.add(
          TrafficPoint(timestampMs: ts, downloadBps: down, uploadBps: up),
        );
        if (_trafficHistory.length > 60) {
          _trafficHistory.removeRange(0, _trafficHistory.length - 60);
        }
        final proxyDown = _sessionProxyDownTotal > 0
            ? _sessionProxyDownTotal
            : null;
        final proxyUp = _sessionProxyUpTotal > 0 ? _sessionProxyUpTotal : null;
        _snapshot = _replaceSnapshot(
          downloadBps: down,
          uploadBps: up,
          downlinkTotal: downTotal,
          uplinkTotal: upTotal,
          proxyDownlinkTotal: proxyDown,
          proxyUplinkTotal: proxyUp,
          connectionsIn: connsIn,
          connectionsOut: connsOut,
          memoryBytes: memBytes > 0 ? memBytes : _snapshot.memoryBytes,
          goroutines: goroutines > 0 ? goroutines : _snapshot.goroutines,
          elapsedSecs: elapsed,
          trafficHistory: List<TrafficPoint>.unmodifiable(_trafficHistory),
        );
        _events.add({
          'kind': 'traffic_tick',
          'seq': _snapshot.seq,
          'session_id': _activeSessionId,
          'download_bps': down,
          'upload_bps': up,
          'downlink_total': downTotal,
          'uplink_total': upTotal,
          'proxy_downlink_total': ?proxyDown,
          'proxy_uplink_total': ?proxyUp,
          'connections_in': connsIn,
          'connections_out': connsOut,
          if (memBytes > 0) 'memory_bytes': memBytes,
          if (goroutines > 0) 'goroutines': goroutines,
          'elapsed_secs': elapsed,
          'observed_at_ms': ts,
        });
      case 'connections':
        final rawItems = event['items'];
        if (rawItems is! List) return;
        final parsed = rawItems
            .whereType<Map>()
            .map(LiveConnection.fromMap)
            .toList(growable: false);
        _latestConnections = parsed;
        final ts =
            (event['timestampMs'] as num?)?.toInt() ??
            DateTime.now().millisecondsSinceEpoch;
        final sysPrefs = _snapshot.preferences.mobile.system;
        final deltas = _statsStore?.recordConnections(
          connections: parsed,
          timestampMs: ts,
          enabled: sysPrefs.enableTrafficStats,
          desensitize: sysPrefs.desensitizeStats,
          retentionDays: sysPrefs.statsRetentionDays,
        );
        if (deltas != null) {
          _sessionProxyUpTotal += deltas.proxyUpDelta;
          _sessionProxyDownTotal += deltas.proxyDownDelta;
        }
        if (!_connectionsEvents.isClosed) {
          _connectionsEvents.add(parsed);
        }
      case 'clash_mode':
        if (_snapshot.phase != ConnectionPhase.connected) return;
        final rawMode = event['mode']?.toString();
        if (rawMode != null && rawMode.isNotEmpty) {
          final mode = LocalProxyRoutingMode.fromWire(rawMode);
          if (_snapshot.activeRoutingMode != mode) {
            _applyRoutingMode(mode);
            _emitSnapshotEvent();
          }
        }
      case 'log':
        final rawEntries = event['entries'];
        if (rawEntries is! List) return;
        for (final item in rawEntries.whereType<Map>()) {
          final native = AndroidNativeLogEntry.fromMap(item);
          if (native.seq <= _lastNativeLogSeq) continue;
          _lastNativeLogSeq = native.seq;
          _appendLogEntry(
            LogEntry(
              seq: native.seq,
              timestampMs: native.timestampMs,
              level: LogLevel.fromWire(native.level),
              message: native.message,
            ),
          );
        }
      case 'logs_cleared':
        _logs.clear();
        _snapshot = _replaceSnapshot(logs: const []);
        _emitSnapshotEvent();
      case 'group':
        final groupTag = event['groupTag']?.toString();
        final selected = event['selected']?.toString();
        if (groupTag != null &&
            groupTag.isNotEmpty &&
            selected != null &&
            selected.isNotEmpty) {
          _activeGroup = groupTag;
          _activeNode = selected;
          _snapshot = _replaceSnapshot(
            activeGroup: groupTag,
            activeNode: selected,
            profiles: _activeSummaries(),
          );
          _emitSnapshotEvent();
        }
      case 'state':
        final state = event['state']?.toString() ?? '';
        final message = event['message']?.toString() ?? '';
        if (state == 'stopped' && _snapshot.phase.isConnectedOrDegraded) {
          final revoked = message.contains('撤销');
          _clearLiveSessionState();
          _snapshot = _replaceSnapshot(
            phase: ConnectionPhase.disconnected,
            reachability: ReachabilityState.unchecked,
            sessionId: null,
            runningProfile: null,
            activeIpRouting: null,
            activeMobileSettings: null,
            connectedSinceMs: null,
            elapsedSecs: 0,
            downloadBps: null,
            uploadBps: null,
            downlinkTotal: null,
            uplinkTotal: null,
            proxyDownlinkTotal: null,
            proxyUplinkTotal: null,
            connectionsIn: null,
            connectionsOut: null,
            memoryBytes: null,
            goroutines: null,
            outletIp: null,
            outletCountryCode: null,
            trafficHistory: const [],
            lastError: revoked
                ? ClientError(
                    code: 'vpn_permission_required',
                    stage: 'launch',
                    retryable: true,
                    userMessage: message,
                  )
                : null,
          );
          _emitSnapshotEvent();
        }
    }
  }

  void _appendLogEntry(LogEntry entry) {
    _logs.insert(0, entry);
    if (_logs.length > _maxLogs) {
      _logs.removeRange(_maxLogs, _logs.length);
    }
    _snapshot = _replaceSnapshot(logs: List<LogEntry>.unmodifiable(_logs));
    _events.add({
      'kind': 'log_appended',
      'seq': _snapshot.seq,
      'entry': {
        'seq': entry.seq,
        'timestamp_ms': entry.timestampMs,
        'level': entry.level.name,
        'message': entry.message,
      },
    });
  }

  void _pushLog(LogLevel level, String message) {
    final trimmed = message.trim();
    if (trimmed.isEmpty) return;
    _localLogSeq++;
    _appendLogEntry(
      LogEntry(
        seq: _localLogSeq,
        timestampMs: DateTime.now().millisecondsSinceEpoch,
        level: level,
        message: trimmed,
      ),
    );
  }

  Future<void> _recordStartupDiagnostic(String message) async {
    final trimmed = message.trim();
    if (trimmed.isEmpty) return;
    _localLogSeq++;
    final entry = LogEntry(
      seq: _localLogSeq,
      timestampMs: DateTime.now().millisecondsSinceEpoch,
      level: LogLevel.error,
      message: trimmed,
    );
    _startupDiagnostics.insert(0, entry);
    if (_startupDiagnostics.length > _maxDiagnostics) {
      _startupDiagnostics.removeRange(
        _maxDiagnostics,
        _startupDiagnostics.length,
      );
    }
    _snapshot = _replaceSnapshot(
      startupDiagnostics: List<LogEntry>.unmodifiable(_startupDiagnostics),
    );
    await _persistDiagnostics();
  }

  void _emitSnapshotEvent() {
    if (_events.isClosed) return;
    _events.add({
      'kind': 'snapshot',
      'seq': _snapshot.seq,
      'snapshot': _snapshotToJson(_snapshot),
    });
  }

  Future<void> _loadPreferences() async {
    try {
      if (!_preferencesFile.existsSync()) return;
      final decoded = jsonDecode(await _preferencesFile.readAsString());
      if (decoded is Map<String, dynamic>) {
        _snapshot = _replaceSnapshot(
          preferences: UserPreferences.fromJson(decoded),
          bumpSequence: false,
        );
      }
    } catch (_) {}
  }

  Future<void> _loadDiagnostics() async {
    try {
      if (!_diagnosticsFile.existsSync()) return;
      final decoded = jsonDecode(await _diagnosticsFile.readAsString());
      if (decoded is! List) return;
      _startupDiagnostics.clear();
      for (final item in decoded.whereType<Map<String, dynamic>>()) {
        _startupDiagnostics.add(LogEntry.fromJson(item));
      }
      _snapshot = _replaceSnapshot(
        startupDiagnostics: List<LogEntry>.unmodifiable(_startupDiagnostics),
        bumpSequence: false,
      );
    } catch (_) {}
  }

  Future<void> _persistDiagnostics() async {
    try {
      final json = [
        for (final entry in _startupDiagnostics)
          {
            'seq': entry.seq,
            'timestamp_ms': entry.timestampMs,
            'level': entry.level.name,
            'message': entry.message,
          },
      ];
      await _diagnosticsFile.writeAsString(jsonEncode(json), flush: true);
    } catch (_) {}
  }

  Future<void> _loadProfilesAndSessions() async {
    if (!_indexFile.existsSync()) return;
    try {
      final decoded = jsonDecode(await _indexFile.readAsString());
      if (decoded is! Map<String, dynamic>) return;
      final activeId = decoded['active_profile_id'] as String?;
      final items = decoded['profiles'];
      if (items is! List) return;
      for (final item in items) {
        if (item is! Map<String, dynamic>) continue;
        final summaryJson = item['summary'];
        if (summaryJson is! Map<String, dynamic>) continue;
        final summary = ProfileSummary.fromJson(summaryJson);
        final relativePath = item['config_path'] as String?;
        final configPath = relativePath == null
            ? p.join(_profilesDirectory.path, '${summary.id}.json')
            : p.isAbsolute(relativePath)
            ? relativePath
            : p.join(_dataDirectory!.path, relativePath);
        final configFile = File(configPath);
        if (!configFile.existsSync()) continue;

        final prevRelative = item['previous_config_path'] as String?;
        final prevFile = prevRelative == null
            ? null
            : File(
                p.isAbsolute(prevRelative)
                    ? prevRelative
                    : p.join(_dataDirectory!.path, prevRelative),
              );

        final rulePaths = <String, String>{};
        final rawRulePaths = item['rule_local_paths'];
        if (rawRulePaths is Map) {
          rawRulePaths.forEach((k, v) {
            if (v is String && v.isNotEmpty) {
              rulePaths[k.toString()] = p.isAbsolute(v)
                  ? v
                  : p.join(_dataDirectory!.path, v);
            }
          });
        }
        final prevRulePaths = <String, String>{};
        final rawPrevRulePaths = item['previous_rule_local_paths'];
        if (rawPrevRulePaths is Map) {
          rawPrevRulePaths.forEach((k, v) {
            if (v is String && v.isNotEmpty) {
              prevRulePaths[k.toString()] = p.isAbsolute(v)
                  ? v
                  : p.join(_dataDirectory!.path, v);
            }
          });
        }
        final portalNodes = <String, PortalNodeCatalogEntry>{};
        final rawPortalNodes = item['portal_nodes'];
        if (rawPortalNodes is Map) {
          rawPortalNodes.forEach((k, v) {
            if (v is Map) {
              portalNodes[k.toString()] = PortalNodeCatalogEntry.fromJson(
                Map<String, dynamic>.from(v),
              );
            }
          });
        }
        final prevPortalNodes = <String, PortalNodeCatalogEntry>{};
        final rawPrevPortalNodes = item['previous_portal_nodes'];
        if (rawPrevPortalNodes is Map) {
          rawPrevPortalNodes.forEach((k, v) {
            if (v is Map) {
              prevPortalNodes[k.toString()] = PortalNodeCatalogEntry.fromJson(
                Map<String, dynamic>.from(v),
              );
            }
          });
        }

        _profiles[summary.id] = _MobileProfileRecord(
          id: summary.id,
          configFile: configFile,
          summary: summary,
          sourceUrl: item['source_url'] as String?,
          ruleLocalPaths: rulePaths,
          portalNodes: portalNodes,
          preferredNode:
              (item['preferred_node'] as String?) ?? summary.preferredNode,
          preferredProfileId: item['preferred_profile_id'] as String?,
          previousConfigFile: prevFile != null && prevFile.existsSync()
              ? prevFile
              : null,
          previousRevision: (item['previous_revision'] as num?)?.toInt(),
          previousRuleLocalPaths: prevRulePaths,
          previousPortalNodes: prevPortalNodes,
        );
      }

      // Restore portal sessions (single-account login invariant).
      String? portalOwner;
      final portalCandidates = _profiles.values
          .where((r) => r.summary.sourceKind == 'sbm_portal')
          .toList()
        ..sort((a, b) {
          final aActive = a.id == activeId ? 1 : 0;
          final bActive = b.id == activeId ? 1 : 0;
          if (aActive != bActive) return bActive.compareTo(aActive);
          return b.summary.updatedAtMs.compareTo(a.summary.updatedAtMs);
        });
      for (final record in portalCandidates) {
        final session = await _readSessionFile(record.id);
        if (session == null) continue;
        if (portalOwner == null && session.valid) {
          portalOwner = record.id;
          _sessions[record.id] = session;
        } else {
          final cleared = session.copyWith(accessToken: '', expiresTs: 0);
          _sessions[record.id] = cleared;
          await _writeSessionFile(record.id, cleared);
        }
      }

      _setActiveProfile(activeId, persist: false);
      _snapshot = _replaceSnapshot(
        activeProfileId: activeId,
        portalProfileId: portalOwner,
        profiles: _activeSummaries(),
        bumpSequence: false,
      );
    } catch (_) {
      _profiles.clear();
      _sessions.clear();
    }
  }

  File _sessionFile(String profileId) =>
      File(p.join(_sessionsDirectory.path, '$profileId.json'));

  Future<MobilePortalSession?> _readSessionFile(String profileId) async {
    try {
      final file = _sessionFile(profileId);
      if (!file.existsSync()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map<String, dynamic>) {
        return MobilePortalSession.fromJson(decoded);
      }
    } catch (_) {}
    return null;
  }

  Future<void> _writeSessionFile(
    String profileId,
    MobilePortalSession session,
  ) async {
    final file = _sessionFile(profileId);
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonEncode(session.toJson()), flush: true);
  }

  Future<void> _deleteSessionFile(String profileId) async {
    try {
      final file = _sessionFile(profileId);
      if (file.existsSync()) await file.delete();
    } catch (_) {}
  }

  Future<void> _persistPreferences() async {
    await _preferencesFile.writeAsString(
      const JsonEncoder.withIndent(
        '  ',
      ).convert(_snapshot.preferences.toJson()),
      flush: true,
    );
  }

  Future<void> _persistProfiles() async {
    String rel(String fullPath) =>
        p.relative(fullPath, from: _dataDirectory!.path);
    final json = <String, dynamic>{
      'active_profile_id': _snapshot.activeProfileId,
      'profiles': [
        for (final record in _profiles.values)
          {
            'config_path': rel(record.configFile.path),
            'source_url': record.sourceUrl,
            'preferred_node': record.preferredNode,
            'preferred_profile_id': record.preferredProfileId,
            'rule_local_paths': {
              for (final e in record.ruleLocalPaths.entries)
                e.key: rel(e.value),
            },
            'portal_nodes': {
              for (final e in record.portalNodes.entries)
                e.key: e.value.toJson(),
            },
            if (record.previousConfigFile != null)
              'previous_config_path': rel(record.previousConfigFile!.path),
            if (record.previousRevision != null)
              'previous_revision': record.previousRevision,
            if (record.previousRuleLocalPaths.isNotEmpty)
              'previous_rule_local_paths': {
                for (final e in record.previousRuleLocalPaths.entries)
                  e.key: rel(e.value),
              },
            if (record.previousPortalNodes.isNotEmpty)
              'previous_portal_nodes': {
                for (final e in record.previousPortalNodes.entries)
                  e.key: e.value.toJson(),
              },
            'summary': _profileToJson(record.summary),
          },
      ],
    };
    await _indexFile.writeAsString(
      const JsonEncoder.withIndent('  ').convert(json),
      flush: true,
    );
  }

  @override
  Future<AppSnapshot> getSnapshot() async {
    if (!_initialized) await initApp();
    await _refreshNativeState();
    return _snapshot;
  }

  @override
  Stream<Map<String, dynamic>> subscribeEvents() async* {
    if (!_initialized) await initApp();
    yield <String, dynamic>{
      'kind': 'snapshot',
      'seq': _snapshot.seq,
      'snapshot': _snapshotToJson(_snapshot),
    };
    yield* _events.stream;
  }

  Future<void> _refreshNativeState() async {
    if (!_isAndroid || !vpnBridge.isSupported) return;
    final status = await vpnBridge.status();
    _applyNativeStatus(status);
  }

  void _applyNativeStatus(AndroidVpnStatus status) {
    if (status.supportedAbis.isNotEmpty) {
      _supportedAbis = status.supportedAbis;
    }
    final resolvedVersion = status.appVersion.trim().isNotEmpty
        ? status.appVersion.trim()
        : _snapshot.appVersion;

    // Import any buffered native logs not yet seen.
    if (status.logs.isNotEmpty) {
      final fresh = status.logs
          .where((l) => l.seq > _lastNativeLogSeq)
          .toList()
        ..sort((a, b) => a.seq.compareTo(b.seq));
      for (final native in fresh) {
        _lastNativeLogSeq = native.seq;
        _logs.insert(
          0,
          LogEntry(
            seq: native.seq,
            timestampMs: native.timestampMs,
            level: LogLevel.fromWire(native.level),
            message: native.message,
          ),
        );
      }
      if (_logs.length > _maxLogs) {
        _logs.removeRange(_maxLogs, _logs.length);
      }
    }

    final core = CoreInfo(
      targetVersion: status.runtimeVersion.isEmpty
          ? '1.14.10'
          : status.runtimeVersion,
      targetArch: platformLabel,
      installed: status.runtimeAvailable,
      verified: status.runtimeAvailable,
      bundled: true,
      exeSha256: '',
      zipSha256: '',
      sourceUrl: '',
      downloadSizeBytes: 0,
      buildTags: const ['official-libbox'],
    );

    if (status.state == 'running' && _snapshot.activeProfileId != null) {
      _activeSessionId ??= 'android-${DateTime.now().millisecondsSinceEpoch}';
      _connectedAt ??= status.startedAtMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(status.startedAtMs)
          : DateTime.now();
      final profile = _profiles[_snapshot.activeProfileId!];
      _runningProfile ??= profile?.summary;
      if (status.activeGroup.isNotEmpty) _activeGroup = status.activeGroup;
      if (status.activeNode.isNotEmpty) _activeNode = status.activeNode;
      _ensureHeartbeat(true);
      final liveMode = status.clashMode.isNotEmpty
          ? LocalProxyRoutingMode.fromWire(status.clashMode)
          : _snapshot.preferences.localProxyRoutingMode;
      _snapshot = _replaceSnapshot(
        phase: ConnectionPhase.connected,
        core: core,
        appVersion: resolvedVersion,
        sessionId: _activeSessionId,
        runningProfile: _visibleRunningProfile(),
        activeGroup: _activeGroup ?? profile?.summary.selectorTag,
        activeNode: _activeNode ?? profile?.summary.preferredNode,
        activeRoutingMode: liveMode,
        downlinkTotal: status.downlinkTotal > 0
            ? status.downlinkTotal
            : _snapshot.downlinkTotal,
        uplinkTotal: status.uplinkTotal > 0
            ? status.uplinkTotal
            : _snapshot.uplinkTotal,
        connectionsIn: status.trafficAvailable
            ? status.connectionsIn
            : _snapshot.connectionsIn,
        connectionsOut: status.trafficAvailable
            ? status.connectionsOut
            : _snapshot.connectionsOut,
        memoryBytes: status.memoryBytes > 0
            ? status.memoryBytes
            : _snapshot.memoryBytes,
        goroutines: status.goroutines > 0
            ? status.goroutines
            : _snapshot.goroutines,
        connectedSinceMs: _connectedAt!.millisecondsSinceEpoch,
        elapsedSecs: DateTime.now().difference(_connectedAt!).inSeconds,
        logs: List<LogEntry>.unmodifiable(_logs),
        lastError: null,
      );
      return;
    }

    if (status.state == 'starting') {
      _snapshot = _replaceSnapshot(
        phase: ConnectionPhase.starting,
        core: core,
        appVersion: resolvedVersion,
        logs: List<LogEntry>.unmodifiable(_logs),
        lastError: null,
      );
      return;
    }

    const failedStates = <String>{
      'core_unavailable',
      'config_unavailable',
      'config_invalid',
      'permission_required',
      'start_failed',
    };
    if (failedStates.contains(status.state) &&
        (_snapshot.phase.isBusyStarting ||
            _snapshot.phase == ConnectionPhase.failed)) {
      final error = _statusError(status);
      _clearLiveSessionState();
      _snapshot = _replaceSnapshot(
        phase: ConnectionPhase.failed,
        core: core,
        appVersion: resolvedVersion,
        sessionId: null,
        runningProfile: null,
        activeIpRouting: null,
        connectedSinceMs: null,
        elapsedSecs: 0,
        downloadBps: null,
        uploadBps: null,
        trafficHistory: const [],
        logs: List<LogEntry>.unmodifiable(_logs),
        lastError: error,
      );
      return;
    }

    if (status.state == 'stopped' && _snapshot.phase.isConnectedOrDegraded) {
      _clearLiveSessionState();
      _snapshot = _replaceSnapshot(
        phase: ConnectionPhase.disconnected,
        core: core,
        appVersion: resolvedVersion,
        sessionId: null,
        runningProfile: null,
        activeIpRouting: null,
        connectedSinceMs: null,
        elapsedSecs: 0,
        downloadBps: null,
        uploadBps: null,
        trafficHistory: const [],
        logs: List<LogEntry>.unmodifiable(_logs),
        lastError: null,
      );
    } else if (_snapshot.core.installed != core.installed ||
        _snapshot.core.targetVersion != core.targetVersion ||
        _snapshot.appVersion != resolvedVersion) {
      _snapshot = _replaceSnapshot(
        core: core,
        appVersion: resolvedVersion,
        appUpdate: _snapshot.appUpdate.status == UpdateCheckStatus.idle
            ? AppUpdateInfo.idle(currentVersion: resolvedVersion)
            : _snapshot.appUpdate,
        logs: List<LogEntry>.unmodifiable(_logs),
      );
    }
  }

  /// Mirrors Rust `snapshot.rs`: `runningProfile` is only exposed when the
  /// saved revision diverges from the running revision so `hasPendingConfig`
  /// accurately reflects pending changes.
  ProfileSummary? _visibleRunningProfile() {
    final running = _runningProfile;
    if (running == null) return null;
    final saved = _snapshot.activeProfileId == null
        ? null
        : _profiles[_snapshot.activeProfileId!]?.summary;
    if (saved != null &&
        saved.id == running.id &&
        saved.revision == running.revision) {
      return null;
    }
    return running;
  }

  void _clearLiveSessionState() {
    _ensureHeartbeat(false);
    _outletProbe = null;
    _activeSessionId = null;
    _connectedAt = null;
    _runningProfile = null;
    _activeIpRouting = null;
    _activeMobileSettings = null;
    _activeLocalMixedPort = null;
    _activeGroup = null;
    _activeNode = null;
    _clashApi = null;
    _latestConnections = const [];
    _sessionProxyDownTotal = 0;
    _sessionProxyUpTotal = 0;
    _statsStore?.resetSessionCounters();
    unawaited(_statsStore?.save());
    _trafficHistory.clear();
  }

  ClientError _statusError(AndroidVpnStatus status) {
    final code = switch (status.state) {
      'core_unavailable' => 'core_unavailable',
      'config_unavailable' => 'config_unavailable',
      'config_invalid' => 'config_invalid',
      'permission_required' => 'vpn_permission_required',
      _ => 'vpn_start_failed',
    };
    return ClientError(
      code: code,
      stage: 'launch',
      retryable:
          code == 'vpn_permission_required' || code == 'vpn_start_failed',
      userMessage: status.message.isEmpty
          ? 'Android VPN 服务启动失败'
          : status.message,
    );
  }

  @override
  Future<UserPreferences> updatePreferences(UserPreferences prefs) async {
    if (!_initialized) await initApp();
    final previous = _snapshot.preferences;
    _snapshot = _replaceSnapshot(preferences: prefs);
    await _persistPreferences();
    if (prefs.mobile.system.statsRetentionDays !=
        previous.mobile.system.statsRetentionDays) {
      _statsStore?.prune(
        retentionDays: prefs.mobile.system.statsRetentionDays,
      );
      unawaited(_statsStore?.save());
    }
    if (_isAndroid &&
        vpnBridge.isSupported &&
        (prefs.mobile.system.autoConnectAtBoot !=
                previous.mobile.system.autoConnectAtBoot ||
            !listEquals(
              prefs.mobile.system.allowedAutomationPackages,
              previous.mobile.system.allowedAutomationPackages,
            ))) {
      unawaited(
        vpnBridge.updateAutomationConfig(
          autoConnectAtBoot: prefs.mobile.system.autoConnectAtBoot,
          allowedAutomationPackages:
              prefs.mobile.system.allowedAutomationPackages,
        ),
      );
    }
    _emitSnapshotEvent();
    return prefs;
  }

  @override
  Future<AppSnapshot> setSystemProxy(bool enabled) async {
    if (enabled) throw _unsupported('系统代理');
    return getSnapshot();
  }

  void _applyRoutingMode(LocalProxyRoutingMode mode) {
    final changed = _snapshot.effectiveRoutingMode != mode;
    if (changed) _outletProbe = null;
    _snapshot = _replaceSnapshot(
      preferences: _snapshot.preferences.copyWith(localProxyRoutingMode: mode),
      activeRoutingMode: mode,
      reachability: changed ? ReachabilityState.unchecked : null,
      outletIp: changed ? null : _snapshot.outletIp,
      outletCountryCode: changed ? null : _snapshot.outletCountryCode,
    );
    if (changed &&
        Platform.isAndroid &&
        _snapshot.phase == ConnectionPhase.connected) {
      unawaited(refreshOutletIp());
    }
  }

  @override
  Future<AppSnapshot> setRoutingMode(LocalProxyRoutingMode mode) async {
    if (!_initialized) await initApp();
    if (_snapshot.phase == ConnectionPhase.connected &&
        _isAndroid &&
        vpnBridge.isSupported) {
      final nativeRes = await vpnBridge.setClashMode(mode.wire);
      if (!nativeRes.ok) {
        final apiOk = await _clashApi?.setMode(mode.wire) ?? false;
        if (!apiOk) {
          throw ClientError(
            code: 'control_api_lost',
            stage: 'control_api',
            retryable: true,
            userMessage: nativeRes.message ?? '切换分流模式失败，请稍后重试',
          );
        }
      }
      _pushLog(LogLevel.info, '已实时切换分流模式为：${mode.label}');
    }
    _applyRoutingMode(mode);
    await _persistPreferences();
    _emitSnapshotEvent();
    return _snapshot;
  }

  @override
  Future<AppSnapshot> deactivateProfile(String id) async {
    if (_snapshot.activeProfileId == id &&
        _snapshot.phase.isConnectedOrDegraded) {
      await disconnect(sessionId: _snapshot.sessionId);
    }
    if (_snapshot.activeProfileId == id) {
      _setActiveProfile(null);
      _snapshot = _replaceSnapshot(
        activeProfileId: null,
        profiles: _activeSummaries(),
      );
      await _persistProfiles();
      _emitSnapshotEvent();
    }
    return _snapshot;
  }

  @override
  Future<String> connect(String profileId, int expectedRevision) async {
    if (!_isAndroid || !vpnBridge.isSupported) {
      return _unsupported('Android TUN');
    }
    if (!_initialized) await initApp();
    final record = _profiles[profileId];
    if (record == null) {
      throw const ClientError(
        code: 'profile_missing',
        stage: 'profile',
        retryable: false,
        userMessage: '未找到要连接的配置，请重新导入。',
      );
    }
    if (record.summary.revision != expectedRevision) {
      throw const ClientError(
        code: 'revision_conflict',
        stage: 'profile',
        retryable: true,
        userMessage: '配置已更新，请刷新后重试。',
      );
    }

    // Enforce SBM account block (quota / expired / disabled) before starting.
    if (record.summary.sourceKind == 'sbm_portal') {
      await _checkPortalQuotaBeforeConnect(profileId);
    }

    _setActiveProfile(profileId);
    _snapshot = _replaceSnapshot(
      activeProfileId: profileId,
      profiles: _activeSummaries(),
    );
    await _persistProfiles();

    var status = await vpnBridge.status();
    _applyNativeStatus(status);
    if (!status.runtimeAvailable && !status.coreAvailable) {
      const error = ClientError(
        code: 'core_unavailable',
        stage: 'launch',
        retryable: false,
        userMessage: 'Android sing-box libbox 未随应用正确加载。',
      );
      await _recordStartupDiagnostic(error.userMessage);
      _snapshot = _replaceSnapshot(
        phase: ConnectionPhase.failed,
        lastError: error,
      );
      _emitSnapshotEvent();
      throw error;
    }
    if (!status.vpnPermission) {
      _snapshot = _replaceSnapshot(
        phase: ConnectionPhase.awaitingElevation,
        lastError: null,
      );
      _emitSnapshotEvent();
      final granted = await vpnBridge.requestPermission();
      if (!granted) {
        const error = ClientError(
          code: 'vpn_permission_required',
          stage: 'launch',
          retryable: true,
          userMessage: '未授权 Android VPN，本次连接未启动。再次点击连接即可重试。',
        );
        _snapshot = _replaceSnapshot(
          phase: ConnectionPhase.disconnected,
          lastError: error,
        );
        _emitSnapshotEvent();
        throw error;
      }
      status = await vpnBridge.status();
      if (!status.vpnPermission) {
        const error = ClientError(
          code: 'vpn_permission_required',
          stage: 'launch',
          retryable: true,
          userMessage: '未完成 Android VPN 授权。再次点击连接即可重试。',
        );
        _snapshot = _replaceSnapshot(
          phase: ConnectionPhase.disconnected,
          lastError: error,
        );
        _emitSnapshotEvent();
        throw error;
      }
    }
    if (!status.notificationPermission) {
      // Request notification permission gracefully so the ongoing VPN status bar is visible.
      unawaited(vpnBridge.requestNotificationPermission());
    }

    // Materialize isolated runtime config (Android TUN + Per-App + local rules +
    // local whitelist + diversion presets/custom rules + Clash mode + Clash API).
    final rawConfig =
        jsonDecode(await record.configFile.readAsString())
            as Map<String, dynamic>;
    final clashPort = await allocateLoopbackPort();
    final clashSecret = generateClashApiSecret();
    final cacheDbPath = p.join(
      _runtimeDirectory.path,
      'cache-${record.id}-v${record.summary.revision}.db',
    );
    final mobilePrefs = _snapshot.preferences.mobile;
    final routingMode = _snapshot.preferences.localProxyRoutingMode;
    final materialized = materializeAndroidRuntimeConfig(
      rawConfig,
      cacheDbPath: cacheDbPath,
      clashApiPort: clashPort,
      clashApiSecret: clashSecret,
      ruleLocalPaths: record.ruleLocalPaths,
      preferredNode: record.preferredNode ?? record.summary.preferredNode,
      ipRouting: _snapshot.preferences.ipRouting,
      routingMode: routingMode,
      mobileSettings: mobilePrefs,
      physicalIpv6Available: status.physicalIpv6Available,
    );
    if (mobilePrefs.tun.ipStrategy.enablesIpv6 &&
        mobilePrefs.tun.ipStrategy != MobileIpStrategy.ipv6Only &&
        !status.physicalIpv6Available) {
      _pushLog(LogLevel.info, '当前物理网络未检测到可用 IPv6 默认路由，TUN 已自动降级为仅 IPv4 模式');
    }
    if (materialized.effectiveTunStack != mobilePrefs.tun.stack.wire) {
      _pushLog(LogLevel.info, '分应用白名单模式下已自动使用 gVisor 协议栈以保障 TCP 正常握手');
    }
    final runtimeConfigFile = File(
      p.join(_runtimeDirectory.path, 'active-config.json'),
    );
    await runtimeConfigFile.parent.create(recursive: true);
    await runtimeConfigFile.writeAsString(materialized.jsonText, flush: true);

    _snapshot = _replaceSnapshot(
      phase: ConnectionPhase.starting,
      lastError: null,
    );
    _emitSnapshotEvent();
    _pushLog(
      LogLevel.info,
      '正在启动配置「${record.summary.name}」(v${record.summary.revision} · ${routingMode.label} · ${materialized.effectiveTunStack})…',
    );

    await vpnBridge.start(
      configPath: runtimeConfigFile.path,
      profileName: record.summary.name,
      activeNode: materialized.effectiveDefaultNode,
      routingMode: routingMode.wire,
      allowBypass: mobilePrefs.tun.allowBypass,
      excludeSelf: materialized.effectiveTunStack == MobileTunStack.gvisor.wire,
      wakeLock: mobilePrefs.system.wakeLock,
      showNotificationSpeed: mobilePrefs.system.showNotificationSpeed,
      autoConnectAtBoot: mobilePrefs.system.autoConnectAtBoot,
      allowedAutomationPackages: mobilePrefs.system.allowedAutomationPackages,
    );
    AndroidVpnStatus finalStatus = status;
    for (var i = 0; i < 100; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      finalStatus = await vpnBridge.status();
      if (finalStatus.state == 'running') break;
      if (const {
        'core_unavailable',
        'config_unavailable',
        'config_invalid',
        'permission_required',
        'start_failed',
      }.contains(finalStatus.state)) {
        break;
      }
    }
    if (finalStatus.state != 'running') {
      final error = _statusError(finalStatus);
      _clearLiveSessionState();
      await _recordStartupDiagnostic(
        '启动「${record.summary.name}」失败：${error.userMessage}',
      );
      _pushLog(LogLevel.error, error.userMessage);
      _snapshot = _replaceSnapshot(
        phase: ConnectionPhase.failed,
        sessionId: null,
        runningProfile: null,
        activeIpRouting: null,
        connectedSinceMs: null,
        elapsedSecs: 0,
        lastError: error,
      );
      _emitSnapshotEvent();
      throw error;
    }

    _activeSessionId = 'android-${DateTime.now().millisecondsSinceEpoch}';
    _connectedAt = DateTime.now();
    _runningProfile = record.summary;
    _activeIpRouting = _snapshot.preferences.ipRouting;
    _activeMobileSettings = mobilePrefs;
    _lastMaterializedConfig = materialized.config;
    _activeLocalMixedPort = materialized.localMixedPort;
    _activeGroup = finalStatus.activeGroup.isNotEmpty
        ? finalStatus.activeGroup
        : materialized.selectorTag;
    _activeNode = finalStatus.activeNode.isNotEmpty
        ? finalStatus.activeNode
        : materialized.effectiveDefaultNode;
    _clashApi = MobileClashApiClient(port: clashPort, secret: clashSecret);
    _sessionProxyDownTotal = 0;
    _sessionProxyUpTotal = 0;
    _statsStore?.resetSessionCounters();
    _trafficHistory.clear();
    _ensureHeartbeat(true);

    _snapshot = _replaceSnapshot(
      phase: ConnectionPhase.connected,
      reachability: ReachabilityState.unchecked,
      sessionId: _activeSessionId,
      runningProfile: _visibleRunningProfile(),
      activeGroup: _activeGroup,
      activeNode: _activeNode,
      activeRoutingMode: routingMode,
      activeIpRouting: _activeIpRouting,
      activeMobileSettings: _activeMobileSettings,
      downlinkTotal: 0,
      uplinkTotal: 0,
      proxyDownlinkTotal: null,
      proxyUplinkTotal: null,
      connectionsIn: 0,
      connectionsOut: 0,
      memoryBytes: null,
      goroutines: null,
      outletIp: null,
      outletCountryCode: null,
      connectedSinceMs: _connectedAt!.millisecondsSinceEpoch,
      elapsedSecs: 0,
      profiles: _activeSummaries(),
      lastError: null,
    );
    _emitSnapshotEvent();
    if (_connectionWatchers > 0) {
      unawaited(vpnBridge.setConnectionsWatching(true));
    }
    if (Platform.isAndroid) {
      unawaited(refreshOutletIp());
    }
    return _activeSessionId!;
  }

  Future<void> _checkPortalQuotaBeforeConnect(String profileId) async {
    final session = _sessions[profileId];
    if (session == null || !session.valid) return;
    if (session.blockMessage != null) {
      // Confirm with server within a short timeout if restored.
      try {
        final ov = await _portalClient
            .readOverview(session, includeRules: false)
            .timeout(const Duration(seconds: 3));
        if (ov.confirmedRestored) {
          final updated = session.copyWith(accountBlock: null);
          _sessions[profileId] = updated;
          await _writeSessionFile(profileId, updated);
          return;
        }
        if (ov.accountBlock != null) {
          final updated = session.copyWith(accountBlock: ov.accountBlock);
          _sessions[profileId] = updated;
          await _writeSessionFile(profileId, updated);
        }
      } catch (_) {}
      throw ClientError(
        code: 'account_blocked',
        stage: 'launch',
        retryable: false,
        userMessage: _sessions[profileId]!.blockMessage!,
      );
    }
    try {
      final ov = await _portalClient
          .readOverview(session, includeRules: false)
          .timeout(const Duration(seconds: 3));
      if (ov.accountBlock != null) {
        final updated = session.copyWith(accountBlock: ov.accountBlock);
        _sessions[profileId] = updated;
        await _writeSessionFile(profileId, updated);
        throw ClientError(
          code: 'account_blocked',
          stage: 'launch',
          retryable: false,
          userMessage: updated.blockMessage!,
        );
      }
    } on ClientError catch (e) {
      if (e.code == 'account_blocked') rethrow;
    } catch (_) {}
  }

  @override
  Future<AppSnapshot> disconnect({String? sessionId}) async {
    if (_isAndroid && vpnBridge.isSupported) {
      await vpnBridge.stop();
    }
    final wasConnected = _snapshot.phase.isConnectedOrDegraded;
    await _statsStore?.save();
    _clearLiveSessionState();
    if (wasConnected) {
      _pushLog(LogLevel.info, '已断开 Android VPN 代理连接');
    }
    _snapshot = _replaceSnapshot(
      phase: ConnectionPhase.disconnected,
      reachability: ReachabilityState.unchecked,
      sessionId: null,
      runningProfile: null,
      activeIpRouting: null,
      activeMobileSettings: null,
      connectedSinceMs: null,
      elapsedSecs: 0,
      downloadBps: null,
      uploadBps: null,
      downlinkTotal: null,
      uplinkTotal: null,
      proxyDownlinkTotal: null,
      proxyUplinkTotal: null,
      connectionsIn: null,
      connectionsOut: null,
      memoryBytes: null,
      goroutines: null,
      outletIp: null,
      outletCountryCode: null,
      trafficHistory: const [],
      profiles: _activeSummaries(),
      lastError: null,
    );
    _emitSnapshotEvent();
    return _snapshot;
  }

  @override
  Future<ImportPreview> previewImportFile(
    String filePath, {
    String? suggestedName,
  }) async {
    if (!_initialized) await initApp();
    final file = File(filePath);
    if (!file.existsSync()) {
      throw const ClientError(
        code: 'file_missing',
        stage: 'profile',
        retryable: false,
        userMessage: '找不到要导入的配置文件。',
      );
    }
    final name = suggestedName?.trim().isNotEmpty == true
        ? suggestedName!.trim()
        : p.basenameWithoutExtension(file.path);
    return _previewBytes(
      await file.readAsBytes(),
      suggestedName: name.isEmpty ? '本地配置' : name,
      sourceKind: 'local_file',
      sourceUrl: null,
    );
  }

  @override
  Future<ImportPreview> previewImportUrl(
    String rawUrl, {
    required bool allowHttp,
    String? suggestedName,
  }) async {
    if (!_initialized) await initApp();
    final fetched = await _fetchRemoteBytes(
      rawUrl,
      allowHttp: allowHttp,
      maxBytes: 10 * 1024 * 1024,
      rejectHtml: true,
      acceptHeader: 'application/json',
    );
    final uri = fetched.finalUri;
    final fallback = uri.pathSegments.isEmpty
        ? uri.host
        : uri.pathSegments.last.replaceFirst(RegExp(r'\.[^.]+$'), '');
    return _previewBytes(
      fetched.bytes,
      suggestedName: suggestedName?.trim().isNotEmpty == true
          ? suggestedName!.trim()
          : (fallback.isEmpty ? '订阅配置' : fallback),
      sourceKind: 'remote_url',
      sourceUrl: uri.toString(),
    );
  }

  Future<({Uri finalUri, List<int> bytes})> _fetchRemoteBytes(
    String rawUrl, {
    required bool allowHttp,
    required int maxBytes,
    required bool rejectHtml,
    String? acceptHeader,
    String? trustedOrigin,
  }) async {
    final parsedUri = Uri.tryParse(rawUrl.trim());
    if (parsedUri == null ||
        (parsedUri.scheme != 'http' && parsedUri.scheme != 'https')) {
      throw const ClientError(
        code: 'invalid_url',
        stage: 'profile',
        retryable: false,
        userMessage: '配置订阅地址必须使用 http 或 https。',
      );
    }
    if (parsedUri.scheme == 'http' && !allowHttp) {
      throw const ClientError(
        code: 'http_consent_required',
        stage: 'profile',
        retryable: false,
        userMessage: '该订阅使用明文 HTTP，请确认后再导入。',
      );
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      var uri = parsedUri;
      late HttpClientResponse response;
      var redirectCount = 0;
      while (true) {
        final originMatchesTrusted =
            trustedOrigin != null && _uriOrigin(uri) == trustedOrigin;
        final resolvedAddress = await validateRemoteImportUri(
          uri,
          allowLoopbackForTests: _allowLoopbackForTests || originMatchesTrusted,
        );
        client.findProxy = (_) => 'DIRECT';
        client.connectionFactory = (requestUri, proxyHost, proxyPort) {
          if (proxyHost != null || proxyPort != null) {
            throw const SocketException('proxy connections are disabled');
          }
          return Socket.startConnect(resolvedAddress, requestUri.port);
        };
        final request = await client.getUrl(uri);
        request.followRedirects = false;
        request.maxRedirects = 0;
        if (acceptHeader != null) {
          request.headers.set(HttpHeaders.acceptHeader, acceptHeader);
        }
        response = await request.close();
        if (!response.isRedirect) break;

        if (redirectCount >= 3) {
          throw const ClientError(
            code: 'url_redirect_limit_exceeded',
            stage: 'profile',
            retryable: false,
            userMessage: '配置订阅跳转次数超过 3 次，已拒绝访问。',
          );
        }
        final location = response.headers.value(HttpHeaders.locationHeader);
        if (location == null || location.trim().isEmpty) {
          throw const ClientError(
            code: 'invalid_url',
            stage: 'profile',
            retryable: false,
            userMessage: '配置订阅跳转缺少目标地址。',
          );
        }
        await response.drain<void>();
        final parsedLocation = Uri.tryParse(location.trim());
        if (parsedLocation == null) {
          throw const ClientError(
            code: 'invalid_url',
            stage: 'profile',
            retryable: false,
            userMessage: '配置订阅跳转地址格式无效。',
          );
        }
        final nextUri = parsedLocation.isAbsolute
            ? parsedLocation
            : uri.resolve(location.trim());
        if (uri.scheme == 'https' && nextUri.scheme == 'http') {
          throw const ClientError(
            code: 'url_https_downgrade',
            stage: 'profile',
            retryable: false,
            userMessage: '已阻止从 HTTPS 降级跳转到明文 HTTP。',
          );
        }
        uri = nextUri;
        redirectCount++;
      }

      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw ClientError(
          code: 'download_failed',
          stage: 'profile',
          retryable: true,
          userMessage: '配置订阅返回 HTTP ${response.statusCode}。',
        );
      }
      final contentType = response.headers.value(HttpHeaders.contentTypeHeader);
      if (rejectHtml &&
          contentType?.toLowerCase().contains('text/html') == true) {
        throw const ClientError(
          code: 'input_html_response',
          stage: 'profile',
          retryable: false,
          userMessage: '配置订阅返回了网页或登录页，而不是配置文件。',
        );
      }
      if (response.contentLength > maxBytes) {
        throw const ClientError(
          code: 'download_too_large',
          stage: 'profile',
          retryable: false,
          userMessage: '下载内容超过安全大小上限，已拒绝导入。',
        );
      }
      final bytes = await response.fold<List<int>>(<int>[], (all, chunk) {
        all.addAll(chunk);
        if (all.length > maxBytes) {
          throw const FormatException('payload too large');
        }
        return all;
      });
      return (finalUri: uri, bytes: bytes);
    } on ClientError {
      rethrow;
    } on FormatException {
      throw const ClientError(
        code: 'download_too_large',
        stage: 'profile',
        retryable: false,
        userMessage: '下载内容超过安全大小上限，已拒绝导入。',
      );
    } catch (error) {
      throw ClientError(
        code: 'download_failed',
        stage: 'profile',
        retryable: true,
        userMessage: '下载失败：$error',
      );
    } finally {
      client.close(force: true);
    }
  }

  String _uriOrigin(Uri uri) {
    final defaultPort = uri.scheme == 'https' ? 443 : 80;
    final hostPart = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
    return uri.hasPort && uri.port != defaultPort
        ? '${uri.scheme}://$hostPart:${uri.port}'
        : '${uri.scheme}://$hostPart';
  }

  Future<ImportPreview> _previewBytes(
    List<int> bytes, {
    required String suggestedName,
    required String sourceKind,
    required String? sourceUrl,
    String? profileIdOverride,
    MobilePortalSession? portalSession,
    Map<String, PortalNodeCatalogEntry> portalNodes = const {},
  }) async {
    if (bytes.isEmpty) {
      throw const ClientError(
        code: 'config_empty',
        stage: 'profile',
        retryable: false,
        userMessage: '配置文件为空。',
      );
    }
    final rawSha = sha256.convert(bytes).toString();
    final dynamic decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } catch (error) {
      throw ClientError(
        code: 'config_invalid_json',
        stage: 'profile',
        retryable: false,
        userMessage: 'Android 版本目前只支持 sing-box JSON 配置：$error',
      );
    }
    if (decoded is! Map<String, dynamic>) {
      throw const ClientError(
        code: 'config_invalid',
        stage: 'profile',
        retryable: false,
        userMessage: '配置根节点必须是 JSON 对象。',
      );
    }
    final config = deepCopyJsonMap(decoded);
    final addedTun = _ensureTunInbound(config);
    final prefix = sourceKind == 'sbm_portal' ? 'portal' : 'local';
    final id = profileIdOverride ?? '$prefix-${rawSha.substring(0, 16)}';
    final summary = _buildSummary(
      config,
      id: id,
      name: suggestedName,
      sourceKind: sourceKind,
      sourceUrl: sourceUrl,
      rawSha256: rawSha,
      revision: _profiles[id]?.summary.revision ?? 1,
      active: _snapshot.activeProfileId == id,
      addedTun: addedTun,
      portalNodes: portalNodes,
    );
    final previewId =
        'preview-${DateTime.now().millisecondsSinceEpoch}-${++_previewCounter}';
    final preview = ImportPreview(
      previewId: previewId,
      suggestedName: suggestedName,
      sourceKind: sourceKind,
      sourceIsHttp: sourceUrl?.startsWith('http://') == true,
      rawSha256: rawSha,
      summary: summary,
      risks: summary.warnings,
      canStageRules: summary.canActivate,
    );
    _previews[previewId] = _PendingMobilePreview(
      preview: preview,
      config: config,
      sourceUrl: sourceUrl,
      portalSession: portalSession,
      portalNodes: portalNodes,
    );
    return preview;
  }

  bool _ensureTunInbound(Map<String, dynamic> config) {
    final rawInbounds = config['inbounds'];
    final inbounds = rawInbounds is List
        ? rawInbounds
              .whereType<Map>()
              .map((entry) => Map<String, dynamic>.from(entry))
              .toList()
        : <Map<String, dynamic>>[];
    if (inbounds.any((inbound) => inbound['type'] == 'tun')) {
      config['inbounds'] = inbounds;
      return false;
    }
    inbounds.add(<String, dynamic>{
      'type': 'tun',
      'tag': 'chengliu-tun',
      'interface_name': 'chengliu',
      'address': ['172.19.0.1/30'],
      'auto_route': true,
      'strict_route': false,
      'stack': 'gvisor',
    });
    config['inbounds'] = inbounds;
    return true;
  }

  ProfileSummary _buildSummary(
    Map<String, dynamic> config, {
    required String id,
    required String name,
    required String sourceKind,
    required String? sourceUrl,
    required String rawSha256,
    required int revision,
    required bool active,
    required bool addedTun,
    Map<String, PortalNodeCatalogEntry> portalNodes = const {},
    Map<String, ({String sha256, int sizeBytes})> stagedRuleMeta = const {},
    String? preferredNodeOverride,
    bool requiresNodeSelection = false,
  }) {
    final inbounds = _maps(config['inbounds']);
    final outbounds = _maps(config['outbounds']);
    final tun = inbounds.where((item) => item['type'] == 'tun').firstOrNull;
    final route = _asMap(config['route']);
    final dns = _asMap(config['dns']);
    final ruleSets = _maps(route['rule_set']);
    final httpClients = _maps(config['http_clients']);
    final selector = outbounds
        .where(
          (item) => item['type'] == 'selector' || item['type'] == 'urltest',
        )
        .firstOrNull;
    final selectorTag = selector?['tag'] as String?;
    final nodes = outbounds
        .where((item) {
          final type = item['type']?.toString() ?? '';
          return type.isNotEmpty && !_ignoredOutboundTypes.contains(type);
        })
        .map((item) => item['tag']?.toString() ?? '')
        .where((tag) => tag.isNotEmpty)
        .toList(growable: false);
    final selectorMembers = (selector?['outbounds'] as List?)
        ?.map((item) => item.toString())
        .toList(growable: false);
    final defaultNode =
        selector?['default']?.toString() ??
        selectorMembers?.firstOrNull ??
        nodes.firstOrNull;
    final selectedNode = requiresNodeSelection
        ? null
        : (preferredNodeOverride != null &&
                  nodes.contains(preferredNodeOverride)
              ? preferredNodeOverride
              : (defaultNode ?? nodes.firstOrNull));

    final liveConnected =
        active &&
        _snapshot.phase.isConnectedOrDegraded &&
        _runningProfile?.id == id;
    final nodeSummaries = [
      for (final item in outbounds)
        if (nodes.contains(item['tag']?.toString()))
          () {
            final tag = item['tag'].toString();
            final portalInfo = portalNodes[tag];
            return NodeSummary(
              portalProfileId: portalInfo?.profileId,
              portalDisplayName: portalInfo?.displayName,
              tag: tag,
              protocol: item['type']?.toString() ?? '',
              transportSummary: _transportSummary(item),
              isDefault: tag == defaultNode,
              isSelected: tag == selectedNode,
              isActive: liveConnected && tag == (_activeNode ?? selectedNode),
            );
          }(),
    ];

    final issues = <ValidationIssue>[];
    if (outbounds.isEmpty) {
      issues.add(
        const ValidationIssue(
          fieldPath: 'outbounds',
          blocking: true,
          message: '配置缺少 outbounds，无法建立代理连接。',
        ),
      );
    } else if (nodes.isEmpty) {
      issues.add(
        const ValidationIssue(
          fieldPath: 'outbounds',
          blocking: true,
          message: '配置没有可用的代理节点。',
        ),
      );
    }

    final warnings = <String>[];
    if (addedTun) warnings.add('配置未包含 TUN 入站，已添加 Android 安全默认值。');
    if (tun?['strict_route'] != true) {
      warnings.add('配置未开启 strict_route，Android 可能存在少量系统流量绕过。');
    }

    final ruleSources = [
      for (final item in ruleSets)
        () {
          final tag = item['tag']?.toString() ?? '';
          final isRemote = item['type']?.toString() == 'remote';
          final staged = stagedRuleMeta[tag];
          return RuleSourceSummary(
            tag: tag,
            format: item['format']?.toString() ?? 'binary',
            isRemote: isRemote,
            isHttp: item['url']?.toString().startsWith('http://') == true,
            host: Uri.tryParse(item['url']?.toString() ?? '')?.host,
            urlRedacted: item['url']?.toString(),
            httpClient: item['http_client']?.toString(),
            canStageEquivalently: isRemote,
            sha256: staged?.sha256,
            sizeBytes: staged?.sizeBytes,
            status: !isRemote
                ? 'staged'
                : (staged != null ? 'staged' : 'pending'),
          );
        }(),
    ];
    final blocking = issues
        .where((issue) => issue.blocking)
        .toList(growable: false);
    final existing = _profiles[id];
    final sourceUri = sourceUrl == null ? null : Uri.tryParse(sourceUrl);
    final sourceHost = sourceUri == null || sourceUri.host.isEmpty
        ? null
        : (sourceUri.hasPort &&
                  sourceUri.port != (sourceUri.scheme == 'https' ? 443 : 80)
              ? '${sourceUri.host}:${sourceUri.port}'
              : sourceUri.host);

    return ProfileSummary(
      id: id,
      name: name,
      sourceKind: sourceKind,
      sourceHost: sourceHost,
      sourceIsHttp: sourceUrl?.startsWith('http://') == true,
      revision: revision,
      lastGoodRevision: existing?.previousRevision,
      hasRollback:
          existing?.previousConfigFile != null &&
          existing?.previousRevision != null &&
          existing!.previousRevision != revision,
      isActive: active,
      rawSha256: rawSha256,
      rulesReady: true,
      checkPassed: blocking.isEmpty,
      canActivate: blocking.isEmpty,
      hasHttpRules: ruleSources.any((rule) => rule.isHttp),
      nodeCount: nodeSummaries.length,
      ruleSetCount: ruleSets.length,
      routeRuleCount: _listLength(route['rules']),
      dnsServerCount: _listLength(dns['servers']),
      httpClientCount: httpClients.length,
      tunInterfaceName: tun?['interface_name']?.toString(),
      autoRoute: tun?['auto_route'] == true,
      strictRoute: tun?['strict_route'] == true,
      selectorTag: selectorTag,
      interruptExistConnections:
          selector?['interrupt_exist_connections'] == true,
      defaultNode: defaultNode,
      preferredNode: selectedNode,
      requiresNodeSelection:
          requiresNodeSelection || (selector != null && selectedNode == null),
      nodes: nodeSummaries,
      ruleSources: ruleSources,
      strippedFields: const [],
      warnings: warnings,
      blockingIssues: blocking,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
  }

  List<Map<String, dynamic>> _maps(dynamic value) => value is List
      ? value
            .whereType<Map>()
            .map((item) => Map<String, dynamic>.from(item))
            .toList()
      : <Map<String, dynamic>>[];

  Map<String, dynamic> _asMap(dynamic value) =>
      value is Map ? Map<String, dynamic>.from(value) : <String, dynamic>{};

  int _listLength(dynamic value) => value is List ? value.length : 0;

  String _transportSummary(Map<String, dynamic> item) {
    final transport = _asMap(item['transport']);
    final type = transport['type']?.toString();
    if (type == null || type.isEmpty) return item['type']?.toString() ?? '';
    return '${item['type']} · $type';
  }

  @override
  Future<StageResult> stageRules(
    String previewId, {
    required String consentRawSha256,
    required bool consentHttpRules,
  }) async {
    final pending = _previews[previewId];
    if (pending == null) {
      throw const ClientError(
        code: 'preview_expired',
        stage: 'profile',
        retryable: true,
        userMessage: '配置预览已过期，请重新导入。',
      );
    }
    if (pending.preview.rawSha256 != consentRawSha256) {
      throw const ClientError(
        code: 'raw_hash_mismatch',
        stage: 'profile',
        retryable: false,
        userMessage: '配置内容已变化，请重新预览。',
      );
    }
    if (pending.preview.summary.hasHttpRules && !consentHttpRules) {
      throw const ClientError(
        code: 'http_rules_consent_required',
        stage: 'profile',
        retryable: false,
        userMessage: '配置包含 HTTP 分流规则，需要明确同意后才能继续。',
      );
    }

    // Download & cache remote rule sets into app sandbox.
    final route = _asMap(pending.config['route']);
    final remoteRules = _maps(
      route['rule_set'],
    ).where((r) => r['type'] == 'remote' && r['url'] is String).toList();
    final ruleLocalPaths = <String, String>{};
    final stagedRuleMeta = <String, ({String sha256, int sizeBytes})>{};
    final trustedOrigin = pending.portalSession?.origin;

    for (var i = 0; i < remoteRules.length; i++) {
      final rule = remoteRules[i];
      final tag = rule['tag']?.toString() ?? 'rule-$i';
      final url = rule['url']!.toString();
      final format = rule['format']?.toString() ?? 'binary';
      final ext = format == 'source' ? 'json' : 'srs';
      _events.add({
        'kind': 'rule_stage_progress',
        'seq': _snapshot.seq + 1,
        'completed': i,
        'total': remoteRules.length,
        'current_tag': tag,
      });
      final fetched = await _fetchRemoteBytes(
        url,
        allowHttp: consentHttpRules,
        maxBytes: _maxRuleBytes,
        rejectHtml: true,
        trustedOrigin: trustedOrigin,
      );
      final digest = sha256.convert(fetched.bytes).toString();
      final localFile = File(p.join(_rulesDirectory.path, '$digest.$ext'));
      if (!localFile.existsSync()) {
        await localFile.parent.create(recursive: true);
        await localFile.writeAsBytes(fetched.bytes, flush: true);
      }
      ruleLocalPaths[tag] = localFile.path;
      stagedRuleMeta[tag] = (sha256: digest, sizeBytes: fetched.bytes.length);
    }
    if (remoteRules.isNotEmpty) {
      _events.add({
        'kind': 'rule_stage_progress',
        'seq': _snapshot.seq + 1,
        'completed': remoteRules.length,
        'total': remoteRules.length,
        'current_tag': '',
      });
    }

    // Validate materialized config with libbox.checkConfig on Android.
    var checkPassed = pending.preview.summary.checkPassed;
    var checkMessage = '配置校验通过，可直接用于 Android TUN 连接。';
    if (_isAndroid && vpnBridge.isSupported && _snapshot.core.verified) {
      final materialized = materializeAndroidRuntimeConfig(
        pending.config,
        cacheDbPath: p.join(_runtimeDirectory.path, 'check-cache.db'),
        clashApiPort: 19099,
        clashApiSecret: '00000000000000000000000000000000',
        ruleLocalPaths: ruleLocalPaths,
      );
      final check = await vpnBridge.checkConfig(materialized.jsonText);
      if (!check.ok) {
        throw ClientError(
          code: 'config_invalid',
          stage: 'check',
          retryable: false,
          userMessage: check.message ?? 'sing-box 配置校验未通过',
        );
      }
      checkPassed = true;
    }

    final stagedId = 'stg-$previewId';
    _previews.remove(previewId);
    _staged[stagedId] = _PendingMobileStaged(
      preview: pending.preview,
      config: pending.config,
      sourceUrl: pending.sourceUrl,
      portalSession: pending.portalSession,
      portalNodes: pending.portalNodes,
      ruleLocalPaths: ruleLocalPaths,
      stagedRuleMeta: stagedRuleMeta,
      kernelCheckPassed: checkPassed,
    );
    return StageResult(
      stagedId: stagedId,
      previewId: previewId,
      rawSha256: pending.preview.rawSha256,
      stagedCount: remoteRules.length,
      totalCount: pending.preview.summary.ruleSetCount,
      changedRules: const [],
      kernelCheckPassed: checkPassed,
      kernelCheckMessage: checkMessage,
      diffSummary: pending.preview.summary.warnings,
    );
  }

  @override
  Future<ProfileSummary> commitProfile(
    String stagedId, {
    required String profileName,
    int? expectedRevision,
    required bool activate,
  }) async {
    final staged = _staged[stagedId];
    if (staged == null) {
      // Compatibility fallback if caller passes previewId directly.
      final pending = _previews[stagedId];
      if (pending != null) {
        final result = await stageRules(
          stagedId,
          consentRawSha256: pending.preview.rawSha256,
          consentHttpRules: true,
        );
        return commitProfile(
          result.stagedId,
          profileName: profileName,
          expectedRevision: expectedRevision,
          activate: activate,
        );
      }
      throw const ClientError(
        code: 'preview_expired',
        stage: 'profile',
        retryable: true,
        userMessage: '配置预览已过期，请重新导入。',
      );
    }

    final id = staged.preview.summary.id;
    final existing = _profiles[id];
    if (expectedRevision != null &&
        (existing == null || existing.summary.revision != expectedRevision)) {
      throw const ClientError(
        code: 'revision_conflict',
        stage: 'profile',
        retryable: true,
        userMessage: '配置版本已变化，请刷新后重试。',
      );
    }
    if (staged.portalSession != null) {
      if (!staged.portalSession!.valid) {
        throw const ClientError(
          code: 'portal_session_expired',
          stage: 'import',
          retryable: false,
          userMessage: '登录已过期，请重新登录',
        );
      }
      final currentPortalId = _snapshot.portalProfileId;
      if (currentPortalId != null &&
          currentPortalId != id &&
          (_sessions[currentPortalId]?.valid ?? false)) {
        throw const ClientError(
          code: 'validation_failed',
          stage: 'import',
          retryable: false,
          userMessage: '本机同时只能登录一个账号，请先退出当前账号',
        );
      }
    }

    final revision = existing == null ? 1 : existing.summary.revision + 1;
    final name = profileName.trim().isEmpty
        ? staged.preview.suggestedName
        : profileName.trim();
    final activeId = activate ? id : _snapshot.activeProfileId;

    // Remap preferred node by portal profile_id if available.
    String? preferredNode = existing?.preferredNode;
    String? preferredProfileId = existing?.preferredProfileId;
    var requiresNodeSelection = false;
    if (preferredProfileId != null && staged.portalNodes.isNotEmpty) {
      final matched = staged.portalNodes.entries
          .where((e) => e.value.profileId == preferredProfileId)
          .firstOrNull;
      if (matched != null) {
        preferredNode = matched.key;
      } else {
        preferredNode = null;
        requiresNodeSelection = true;
      }
    }

    final profileDir = Directory(p.join(_profilesDirectory.path, id));
    await profileDir.create(recursive: true);
    final newConfigFile = File(p.join(profileDir.path, 'rev-$revision.json'));
    await newConfigFile.writeAsString(
      const JsonEncoder.withIndent('  ').convert(staged.config),
      flush: true,
    );

    // Clean up older revision file beyond previous good revision.
    final prevConfig = existing?.configFile;
    final prevRev = existing?.summary.revision;
    if (existing?.previousConfigFile != null &&
        existing!.previousConfigFile!.path != prevConfig?.path) {
      try {
        if (existing.previousConfigFile!.existsSync()) {
          await existing.previousConfigFile!.delete();
        }
      } catch (_) {}
    }

    final summary = _buildSummary(
      staged.config,
      id: id,
      name: name,
      sourceKind: staged.preview.sourceKind,
      sourceUrl: staged.sourceUrl,
      rawSha256: staged.preview.rawSha256,
      revision: revision,
      active: activeId == id,
      addedTun: false,
      portalNodes: staged.portalNodes,
      stagedRuleMeta: staged.stagedRuleMeta,
      preferredNodeOverride: preferredNode,
      requiresNodeSelection: requiresNodeSelection,
    );
    final finalSummary = _copyProfile(
      summary,
      lastGoodRevision: prevRev,
      hasRollback: prevConfig != null && prevRev != null && prevRev != revision,
      checkPassed: staged.kernelCheckPassed && summary.canActivate,
    );

    _profiles[id] = _MobileProfileRecord(
      id: id,
      configFile: newConfigFile,
      summary: finalSummary,
      sourceUrl: staged.sourceUrl,
      ruleLocalPaths: staged.ruleLocalPaths,
      portalNodes: staged.portalNodes,
      preferredNode: finalSummary.preferredNode,
      preferredProfileId:
          finalSummary.preferredNode != null
              ? staged.portalNodes[finalSummary.preferredNode!]?.profileId ??
                  preferredProfileId
              : preferredProfileId,
      previousConfigFile: prevConfig,
      previousRevision: prevRev,
      previousRuleLocalPaths: existing?.ruleLocalPaths ?? const {},
      previousPortalNodes: existing?.portalNodes ?? const {},
    );

    String? portalProfileId = _snapshot.portalProfileId;
    if (staged.portalSession != null) {
      _sessions[id] = staged.portalSession!;
      await _writeSessionFile(id, staged.portalSession!);
      portalProfileId = id;
    }

    _setActiveProfile(activeId, persist: false);
    _staged.remove(stagedId);
    _snapshot = _replaceSnapshot(
      profiles: _activeSummaries(),
      activeProfileId: activeId,
      portalProfileId: portalProfileId,
      runningProfile: _visibleRunningProfile(),
    );
    await _persistProfiles();
    _emitSnapshotEvent();
    return _profiles[id]!.summary;
  }

  @override
  Future<ProfileSummary> savePreviewOnly(
    String previewId, {
    required String profileName,
  }) => commitProfile(previewId, profileName: profileName, activate: false);

  @override
  Future<ImportPreview> refreshProfilePreview(
    String profileId, {
    required bool allowHttp,
  }) async {
    if (!_initialized) await initApp();
    final record = _profiles[profileId];
    if (record == null) {
      throw const ClientError(
        code: 'profile_missing',
        stage: 'profile',
        retryable: false,
        userMessage: '未找到要刷新的配置。',
      );
    }

    if (record.summary.sourceKind == 'sbm_portal') {
      final session = await _requirePortalSession(profileId);
      final overviewRes = await _portalClient.readOverview(
        session,
        includeRules: false,
        onUnauthorized: () => _forgetPortalToken(profileId, session),
      );
      final issue = overviewRes.overview.accountIssue;
      if (issue != null) {
        throw ClientError(
          code: 'validation_failed',
          stage: 'import',
          retryable: false,
          userMessage: issue,
        );
      }
      final catalog = overviewRes.buildCatalog();
      final downloaded = await _portalClient.downloadConfig(
        session,
        onUnauthorized: () => _forgetPortalToken(profileId, session),
      );
      return _previewBytes(
        downloaded.bytes,
        suggestedName: record.summary.name,
        sourceKind: 'sbm_portal',
        sourceUrl: session.origin,
        profileIdOverride: profileId,
        portalSession: session,
        portalNodes: catalog,
      );
    }

    if (record.summary.sourceKind == 'remote_url' &&
        record.sourceUrl != null &&
        record.sourceUrl!.isNotEmpty) {
      final fetched = await _fetchRemoteBytes(
        record.sourceUrl!,
        allowHttp: allowHttp,
        maxBytes: 10 * 1024 * 1024,
        rejectHtml: true,
        acceptHeader: 'application/json',
      );
      return _previewBytes(
        fetched.bytes,
        suggestedName: record.summary.name,
        sourceKind: 'remote_url',
        sourceUrl: fetched.finalUri.toString(),
        profileIdOverride: profileId,
      );
    }

    return _previewBytes(
      await record.configFile.readAsBytes(),
      suggestedName: record.summary.name,
      sourceKind: record.summary.sourceKind,
      sourceUrl: record.sourceUrl,
      profileIdOverride: profileId,
    );
  }

  @override
  Future<ProfileSummary> renameProfile(String profileId, String newName) async {
    final record = _profiles[profileId];
    if (record == null) throw _profileMissing();
    final name = newName.trim();
    if (name.isEmpty) {
      throw const ClientError(
        code: 'invalid_name',
        stage: 'profile',
        retryable: false,
        userMessage: '配置名称不能为空。',
      );
    }
    record.summary = _copyProfile(record.summary, name: name);
    _snapshot = _replaceSnapshot(profiles: _activeSummaries());
    await _persistProfiles();
    _emitSnapshotEvent();
    return record.summary;
  }

  @override
  Future<AppSnapshot> activateProfile(
    String profileId, {
    required bool disconnectIfConnected,
  }) async {
    if (!_profiles.containsKey(profileId)) throw _profileMissing();
    if (disconnectIfConnected && _snapshot.phase.isConnectedOrDegraded) {
      await disconnect(sessionId: _snapshot.sessionId);
    }
    _setActiveProfile(profileId);
    _snapshot = _replaceSnapshot(
      activeProfileId: profileId,
      profiles: _activeSummaries(),
    );
    await _persistProfiles();
    _emitSnapshotEvent();
    return _snapshot;
  }

  @override
  Future<ProfileSummary> rollbackProfile(
    String profileId, {
    int? expectedRevision,
    String? previousNode,
  }) async {
    final record = _profiles[profileId];
    if (record == null) throw _profileMissing();
    if (expectedRevision != null &&
        record.summary.revision != expectedRevision) {
      throw const ClientError(
        code: 'revision_conflict',
        stage: 'profile',
        retryable: true,
        userMessage: '配置版本已变化，请刷新后重试。',
      );
    }
    final prevFile = record.previousConfigFile;
    final prevRev = record.previousRevision;
    if (prevFile == null || prevRev == null || !prevFile.existsSync()) {
      throw const ClientError(
        code: 'rollback_unavailable',
        stage: 'profile',
        retryable: false,
        userMessage: '没有可恢复的历史版本。',
      );
    }
    final rawBytes = await prevFile.readAsBytes();
    final decoded = jsonDecode(utf8.decode(rawBytes)) as Map<String, dynamic>;
    final rawSha = sha256.convert(rawBytes).toString();
    final restoredPreferred = previousNode ?? record.preferredNode;
    final restoredSummary = _buildSummary(
      decoded,
      id: record.id,
      name: record.summary.name,
      sourceKind: record.summary.sourceKind,
      sourceUrl: record.sourceUrl,
      rawSha256: rawSha,
      revision: prevRev,
      active: record.summary.isActive,
      addedTun: false,
      portalNodes: record.previousPortalNodes,
      preferredNodeOverride: restoredPreferred,
    );
    final oldCurrentFile = record.configFile;
    final oldCurrentRev = record.summary.revision;
    final oldRulePaths = record.ruleLocalPaths;
    final oldPortalNodes = record.portalNodes;

    record.configFile = prevFile;
    record.ruleLocalPaths = record.previousRuleLocalPaths;
    record.portalNodes = record.previousPortalNodes;
    record.preferredNode = restoredSummary.preferredNode;
    record.previousConfigFile = oldCurrentFile;
    record.previousRevision = oldCurrentRev;
    record.previousRuleLocalPaths = oldRulePaths;
    record.previousPortalNodes = oldPortalNodes;
    record.summary = _copyProfile(
      restoredSummary,
      lastGoodRevision: oldCurrentRev,
      hasRollback: true,
    );

    _snapshot = _replaceSnapshot(
      profiles: _activeSummaries(),
      runningProfile: _visibleRunningProfile(),
    );
    await _persistProfiles();
    _emitSnapshotEvent();
    return record.summary;
  }

  @override
  Future<AppSnapshot> deleteProfile(String profileId) async {
    final record = _profiles[profileId];
    if (record == null) throw _profileMissing();
    if (_snapshot.activeProfileId == profileId &&
        _snapshot.phase.isConnectedOrDegraded) {
      await disconnect(sessionId: _snapshot.sessionId);
    }
    _profiles.remove(profileId);
    _sessions.remove(profileId);
    await _deleteSessionFile(profileId);
    try {
      final dir = Directory(p.join(_profilesDirectory.path, profileId));
      if (dir.existsSync()) await dir.delete(recursive: true);
      if (record.configFile.existsSync()) await record.configFile.delete();
    } catch (_) {}
    final activeId = _snapshot.activeProfileId == profileId
        ? null
        : _snapshot.activeProfileId;
    final portalId = _snapshot.portalProfileId == profileId
        ? null
        : _snapshot.portalProfileId;
    _setActiveProfile(activeId, persist: false);
    _snapshot = _replaceSnapshot(
      activeProfileId: activeId,
      portalProfileId: portalId,
      profiles: _activeSummaries(),
    );
    await _persistProfiles();
    _emitSnapshotEvent();
    return _snapshot;
  }

  @override
  Future<AppSnapshot> selectNode({
    String? sessionId,
    required String groupTag,
    required String memberTag,
  }) async {
    final id = _snapshot.activeProfileId;
    final record = id == null ? null : _profiles[id];
    if (record == null) throw _profileMissing();
    final config = deepCopyJsonMap(
      jsonDecode(await record.configFile.readAsString())
          as Map<String, dynamic>,
    );
    final outbounds = _maps(config['outbounds']);
    final selector =
        outbounds.where((item) => item['tag'] == groupTag).firstOrNull ??
        outbounds.where((item) => item['type'] == 'selector').firstOrNull;
    if (selector == null || selector['type'] != 'selector') {
      throw const ClientError(
        code: 'node_group_missing',
        stage: 'profile',
        retryable: false,
        userMessage: '配置中没有可切换的节点组。',
      );
    }
    final actualGroup = selector['tag']?.toString() ?? groupTag;
    final members = (selector['outbounds'] as List?)?.map(
      (item) => item.toString(),
    );
    if (members == null || !members.contains(memberTag)) {
      throw const ClientError(
        code: 'node_missing',
        stage: 'profile',
        retryable: false,
        userMessage: '所选节点不在当前节点组中。',
      );
    }

    // Live switch in libbox when connected!
    if (_snapshot.phase == ConnectionPhase.connected &&
        _isAndroid &&
        vpnBridge.isSupported) {
      final res = await vpnBridge.selectOutbound(
        groupTag: actualGroup,
        outboundTag: memberTag,
      );
      if (!res.ok) {
        final fallbackOk =
            await _clashApi?.selectMember(actualGroup, memberTag) ?? false;
        if (!fallbackOk) {
          throw ClientError(
            code: 'control_api_lost',
            stage: 'control_api',
            retryable: true,
            userMessage: res.message ?? '切换节点失败，请稍后重试',
          );
        }
      }
      _activeGroup = actualGroup;
      _activeNode = memberTag;
      _pushLog(LogLevel.info, '已实时切换至节点：${record.summary.nodeLabel(memberTag)}');
      if (Platform.isAndroid) {
        unawaited(refreshOutletIp());
      }
    }

    // Persist preference without bumping config revision (no reconnect needed).
    selector['default'] = memberTag;
    await record.configFile.writeAsString(
      const JsonEncoder.withIndent('  ').convert(config),
      flush: true,
    );
    record.preferredNode = memberTag;
    record.preferredProfileId = record.portalNodes[memberTag]?.profileId;
    final updated = _buildSummary(
      config,
      id: record.id,
      name: record.summary.name,
      sourceKind: record.summary.sourceKind,
      sourceUrl: record.sourceUrl,
      rawSha256: record.summary.rawSha256,
      revision: record.summary.revision,
      active: record.summary.isActive,
      addedTun: false,
      portalNodes: record.portalNodes,
      preferredNodeOverride: memberTag,
    );
    record.summary = _copyProfile(
      updated,
      lastGoodRevision: record.previousRevision,
      hasRollback: record.summary.hasRollback,
    );
    if (_runningProfile?.id == record.id &&
        _runningProfile?.revision == record.summary.revision) {
      _runningProfile = record.summary;
    }

    _snapshot = _replaceSnapshot(
      profiles: _activeSummaries(),
      activeGroup: _activeGroup ?? actualGroup,
      activeNode: _snapshot.phase == ConnectionPhase.connected
          ? memberTag
          : _snapshot.activeNode,
      preferredNode: memberTag,
      runningProfile: _visibleRunningProfile(),
    );
    await _persistProfiles();
    _emitSnapshotEvent();
    return _snapshot;
  }

  @override
  Future<List<NodeMeasurement>> probeNodes(
    String sessionId,
    List<String> members,
  ) async {
    final api = _clashApi;
    if (api == null ||
        _snapshot.phase != ConnectionPhase.connected ||
        _activeSessionId != sessionId) {
      throw const ClientError(
        code: 'control_api_lost',
        stage: 'control_api',
        retryable: true,
        userMessage: '当前连接暂不支持测速，请确认已连接后重试',
      );
    }
    return api.probeNodes(members);
  }

  @override
  Future<AppSnapshot> clearLogs() async {
    if (_isAndroid && vpnBridge.isSupported) {
      await vpnBridge.clearLogs();
    }
    _logs.clear();
    _startupDiagnostics.clear();
    try {
      if (_diagnosticsFile.existsSync()) await _diagnosticsFile.delete();
    } catch (_) {}
    _snapshot = _replaceSnapshot(
      logs: const [],
      startupDiagnostics: const [],
    );
    _emitSnapshotEvent();
    return _snapshot;
  }

  @override
  Future<ClearAllDataResult> clearAllData({bool clearCore = false}) async {
    await disconnect(sessionId: _snapshot.sessionId);
    var hadPortal = false;
    var portalRevoked = true;
    final portalId = _snapshot.portalProfileId;
    if (portalId != null) {
      final session = _sessions[portalId];
      if (session != null && session.accessToken.isNotEmpty) {
        hadPortal = true;
        portalRevoked = await _portalClient.logoutRemote(session);
      }
    }
    await cleanupUnusedPortalLogins();

    _profiles.clear();
    _sessions.clear();
    _previews.clear();
    _staged.clear();
    _waitingLogin = null;
    _portalCatalogCache = null;
    _logs.clear();
    _startupDiagnostics.clear();
    _trafficHistory.clear();
    _lastMaterializedConfig = null;
    await _statsStore?.clear();

    for (final dir in [
      _profilesDirectory,
      _rulesDirectory,
      _sessionsDirectory,
      _runtimeDirectory,
      _updatesDirectory,
    ]) {
      try {
        if (dir.existsSync()) await dir.delete(recursive: true);
        await dir.create(recursive: true);
      } catch (_) {}
    }
    for (final file in [_indexFile, _preferencesFile, _diagnosticsFile]) {
      try {
        if (file.existsSync()) await file.delete();
      } catch (_) {}
    }

    _snapshot = _replaceSnapshot(
      phase: ConnectionPhase.disconnected,
      activeProfileId: null,
      portalProfileId: null,
      runningProfile: null,
      profiles: const [],
      sessionId: null,
      activeGroup: null,
      activeNode: null,
      preferredNode: null,
      activeIpRouting: null,
      logs: const [],
      startupDiagnostics: const [],
      lastError: null,
      preferences: const UserPreferences(
        closeToTray: false,
        autoSetSystemProxy: false,
        proxyMode: ProxyMode.tun,
      ),
    );
    _emitSnapshotEvent();
    return ClearAllDataResult(
      snapshot: _snapshot,
      hadPortalSession: hadPortal,
      portalRevoked: portalRevoked,
    );
  }

  @override
  Future<AppSnapshot> cancelOperation(String operationId) =>
      disconnect(sessionId: _snapshot.sessionId);

  @override
  Future<AppSnapshot> resyncSession() => getSnapshot();

  @override
  Future<AppSnapshot> recheckRecovery() => getSnapshot();

  @override
  Future<void> setAppForeground(bool foreground) async {
    if (_isAndroid && vpnBridge.isSupported) {
      await vpnBridge.setAppInForeground(foreground);
    }
    if (foreground && _initialized) {
      await _refreshNativeState();
      _emitSnapshotEvent();
    }
  }

  @override
  Future<bool> resetNetworkConnections() async {
    if (_snapshot.phase != ConnectionPhase.connected) return false;
    if (_isAndroid && vpnBridge.isSupported) {
      final res = await vpnBridge.resetNetwork();
      if (res.ok) return true;
    }
    return await _clashApi?.closeAllConnections() ?? false;
  }

  @override
  Stream<List<LiveConnection>> watchLiveConnections() {
    late StreamController<List<LiveConnection>> controller;
    StreamSubscription<List<LiveConnection>>? sub;
    Timer? pollTimer;

    controller = StreamController<List<LiveConnection>>(
      onListen: () {
        _connectionWatchers++;
        if (_latestConnections.isNotEmpty) {
          controller.add(_latestConnections);
        }
        if (_isAndroid && vpnBridge.isSupported && _connectionWatchers == 1) {
          unawaited(vpnBridge.setConnectionsWatching(true));
        }
        sub = _connectionsEvents.stream.listen(controller.add);
        // Fetch initial snapshot immediately & fallback-poll Clash API if native stream is idle.
        unawaited(() async {
          final snap = await getLiveConnections();
          if (!controller.isClosed && snap.isNotEmpty) {
            controller.add(snap);
          }
        }());
        pollTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
          if (controller.isClosed ||
              _snapshot.phase != ConnectionPhase.connected) {
            return;
          }
          if (_latestConnections.isEmpty && _clashApi != null) {
            final conns = await _clashApi!.getConnections();
            if (!controller.isClosed && conns.isNotEmpty) {
              _latestConnections = conns;
              controller.add(conns);
            }
          }
        });
      },
      onCancel: () async {
        pollTimer?.cancel();
        await sub?.cancel();
        _connectionWatchers = (_connectionWatchers - 1).clamp(0, 1000);
        if (_isAndroid && vpnBridge.isSupported && _connectionWatchers == 0) {
          unawaited(vpnBridge.setConnectionsWatching(false));
        }
      },
    );
    return controller.stream;
  }

  @override
  Future<List<LiveConnection>> getLiveConnections() async {
    if (_snapshot.phase != ConnectionPhase.connected) return const [];
    if (_isAndroid && vpnBridge.isSupported) {
      final native = await vpnBridge.getConnectionsSnapshot();
      if (native.isNotEmpty) {
        _latestConnections = native;
        return native;
      }
    }
    final api = _clashApi;
    if (api != null) {
      final conns = await api.getConnections();
      if (conns.isNotEmpty) {
        _latestConnections = conns;
      }
      return conns;
    }
    return _latestConnections;
  }

  @override
  Future<bool> closeLiveConnection(String id) async {
    if (_snapshot.phase != ConnectionPhase.connected) return false;
    if (_isAndroid && vpnBridge.isSupported) {
      final ok = await vpnBridge.closeConnection(id);
      if (ok) return true;
    }
    return await _clashApi?.closeConnection(id) ?? false;
  }

  @override
  Future<bool> closeAllLiveConnections() async {
    if (_snapshot.phase != ConnectionPhase.connected) return false;
    if (_isAndroid && vpnBridge.isSupported) {
      final ok = await vpnBridge.closeAllConnections();
      if (ok) return true;
    }
    return await _clashApi?.closeAllConnections() ?? false;
  }

  @override
  Future<InstalledAppsResult> listInstalledApps() async {
    if (!_isAndroid || !vpnBridge.isSupported) {
      return const InstalledAppsResult(apps: [], permissionRestricted: false);
    }
    return vpnBridge.listInstalledApps();
  }

  @override
  Future<List<WindowsAppEntry>> listWindowsApps() async => const [];

  @override
  Future<AppIconBytes?> getAppIcon(String packageName) async {
    if (!_isAndroid || !vpnBridge.isSupported) return null;
    return vpnBridge.getAppIcon(packageName);
  }

  @override
  Future<RouteDiagnosisResult> diagnoseRoute({
    String? domain,
    String? ip,
    String? packageName,
    String? wifiSsid,
    String? networkType,
    int? port,
  }) async {
    if (!_initialized) await initApp();
    var config = _lastMaterializedConfig;
    if (config == null) {
      final id = _snapshot.activeProfileId;
      final record = id == null ? null : _profiles[id];
      if (record == null) {
        return const RouteDiagnosisResult(
          inputSummary: '未选择配置',
          clashMode: 'rule',
          matchedRule: '无可用配置',
          matchedDetail: '请先导入或启用一份配置后再进行分流诊断',
          outbound: '—',
          isFinalFallback: true,
        );
      }
      final rawConfig =
          jsonDecode(await record.configFile.readAsString())
              as Map<String, dynamic>;
      config = materializeAndroidRuntimeConfig(
        rawConfig,
        cacheDbPath: p.join(_runtimeDirectory.path, 'diag-cache.db'),
        clashApiPort: 19090,
        clashApiSecret: 'diag',
        ruleLocalPaths: record.ruleLocalPaths,
        preferredNode: record.preferredNode ?? record.summary.preferredNode,
        ipRouting: _snapshot.preferences.ipRouting,
        routingMode: _snapshot.effectiveRoutingMode,
        mobileSettings: _snapshot.preferences.mobile,
      ).config;
    }
    return diagnoseMaterializedRoute(
      config,
      domain: domain,
      ip: ip,
      packageName: packageName,
      wifiSsid: wifiSsid,
      networkType: networkType,
      port: port,
      clashMode: _snapshot.effectiveRoutingMode.wire,
    );
  }

  @override
  Future<OutletIpInfo?> refreshOutletIp() async {
    if (_snapshot.phase != ConnectionPhase.connected || _outletProbe != null) {
      return null;
    }
    final api = _clashApi;
    if (api == null) return null;
    final probe = _outletProbe = Object();
    final sessionAtStart = _activeSessionId;
    bool isCurrent() =>
        identical(_outletProbe, probe) &&
        _activeSessionId == sessionAtStart &&
        _snapshot.phase == ConnectionPhase.connected;
    try {
      OutletIpInfo? info;
      if (_isAndroid && vpnBridge.isSupported) {
        info = await vpnBridge.probeOutletIp();
        if (!isCurrent()) return null;
      }
      info ??= await api.probeOutletIp(proxyPort: _activeLocalMixedPort);
      if (!isCurrent()) return null;
      if (info != null) {
        _snapshot = _replaceSnapshot(
          reachability: ReachabilityState.available,
          outletIp: info.ip,
          outletCountryCode: info.countryCode,
        );
      } else {
        // Fallback: probe active node delay through Clash API to verify reachability.
        final delay = _activeNode != null
            ? await api.probeDelay(_activeNode!)
            : null;
        if (!isCurrent()) return null;
        _snapshot = _replaceSnapshot(
          reachability: delay != null
              ? ReachabilityState.available
              : ReachabilityState.unreachable,
        );
      }
      _emitSnapshotEvent();
      return info;
    } finally {
      if (identical(_outletProbe, probe)) _outletProbe = null;
    }
  }

  @override
  Future<TrafficStatsSnapshot> getTrafficStats() async {
    if (!_initialized) await initApp();
    final sys = _snapshot.preferences.mobile.system;
    return _statsStore?.snapshot(
          enabled: sys.enableTrafficStats,
          retentionDays: sys.statsRetentionDays,
        ) ??
        TrafficStatsSnapshot(
          enabled: sys.enableTrafficStats,
          retentionDays: sys.statsRetentionDays,
        );
  }

  @override
  Future<void> clearTrafficStats() async {
    if (!_initialized) await initApp();
    await _statsStore?.clear();
  }

  @override
  Future<MobileSystemStatus> getMobileSystemStatus() async {
    if (!_isAndroid || !vpnBridge.isSupported) {
      return const MobileSystemStatus();
    }
    return vpnBridge.getSystemStatus();
  }

  @override
  Future<bool> setExcludeFromRecents(bool exclude) async {
    if (!_isAndroid || !vpnBridge.isSupported) return false;
    return vpnBridge.setExcludeFromRecents(exclude);
  }

  @override
  Future<bool> requestIgnoreBatteryOptimizations() async {
    if (!_isAndroid || !vpnBridge.isSupported) return false;
    return vpnBridge.requestIgnoreBatteryOptimizations();
  }

  @override
  Future<bool> openAppSettings() async {
    if (!_isAndroid || !vpnBridge.isSupported) return false;
    return vpnBridge.openAppSettings();
  }

  @override
  Future<CoreInfo> inspectCore() async {
    await getSnapshot();
    return _snapshot.core;
  }

  @override
  Future<CoreInfo> prepareCoreOnline() => _unsupported('在线安装代理核心');

  @override
  Future<CoreInfo> prepareCoreOffline(String zipPath) =>
      _unsupported('离线安装代理核心');

  @override
  Future<AppUpdateInfo> checkAppUpdate() async {
    if (!_initialized) await initApp();
    final info = await _updater.checkUpdate(
      currentVersion: _snapshot.appVersion,
      updatesDir: _updatesDirectory,
      supportedAbis: _supportedAbis,
    );
    _snapshot = _replaceSnapshot(appUpdate: info);
    _emitSnapshotEvent();
    return info;
  }

  @override
  Future<AppUpdateInfo> downloadAppUpdate() async {
    if (!_initialized) await initApp();
    final info = await _updater.downloadUpdate(
      info: _snapshot.appUpdate,
      updatesDir: _updatesDirectory,
      onProgress: (done, total) {
        if (_events.isClosed) return;
        _events.add({
          'kind': 'update_progress',
          'seq': _snapshot.seq + 1,
          'bytes_done': done,
          'bytes_total': total,
        });
      },
    );
    _snapshot = _replaceSnapshot(appUpdate: info);
    _emitSnapshotEvent();
    return info;
  }

  @override
  Future<String> launchAppUpdateInstaller() async {
    final path = _snapshot.appUpdate.downloadedPath;
    if (path == null || path.isEmpty) {
      throw const ClientError(
        code: 'update_launch_failed',
        stage: 'update',
        retryable: false,
        userMessage: '未找到已下载的安装包，请先下载更新',
      );
    }
    if (!_isAndroid || !vpnBridge.isSupported) {
      return _unsupported('应用更新安装');
    }
    final res = await vpnBridge.installApk(path);
    if (!res.launched) {
      throw ClientError(
        code: res.needsPermission
            ? 'install_permission_required'
            : 'update_launch_failed',
        stage: 'update',
        retryable: res.needsPermission,
        userMessage: res.message ?? '无法启动系统安装程序',
      );
    }
    return path;
  }

  @override
  Future<String> openReleasePage() async {
    final url = _snapshot.appUpdate.releasePageUrl.isNotEmpty
        ? _snapshot.appUpdate.releasePageUrl
        : defaultReleasePageUrl;
    if (_isAndroid && vpnBridge.isSupported) {
      await vpnBridge.openUrl(url);
    }
    return url;
  }

  @override
  Future<String> exportSanitizedLogs() async {
    final buffer = StringBuffer()
      ..writeln('=== 澄流 $platformLabel 诊断日志 ===')
      ..writeln('版本：v${_snapshot.appVersion}')
      ..writeln('代理核心：libbox v${_snapshot.core.targetVersion}')
      ..writeln('连接状态：${_snapshot.phase.label}')
      ..writeln('导出时间：${DateTime.now().toIso8601String()}')
      ..writeln();
    if (_startupDiagnostics.isNotEmpty) {
      buffer.writeln('--- 最近启动故障记录 (${_startupDiagnostics.length}) ---');
      for (final entry in _startupDiagnostics) {
        buffer.writeln(entry.details);
      }
      buffer.writeln();
    }
    buffer.writeln('--- 最近运行日志 (${_logs.length}) ---');
    for (final entry in _logs) {
      buffer.writeln(
        '${entry.formattedDate} ${entry.formattedTime} [${entry.level.code}] ${entry.message}',
      );
    }
    return buffer.toString();
  }

  // ---------------------------------------------------------------------------
  // SBM Portal Account Flows (100% parity with Windows Rust backend)
  // ---------------------------------------------------------------------------

  Future<MobilePortalSession> _requirePortalSession(String profileId) async {
    if (!_initialized) await initApp();
    if (_snapshot.portalProfileId != profileId) {
      throw const ClientError(
        code: 'portal_signed_out',
        stage: 'import',
        retryable: false,
        userMessage: '当前账号已退出登录，重新登录后可继续同步',
      );
    }
    final current = _sessions[profileId];
    if (current == null || current.accessToken.isEmpty) {
      throw const ClientError(
        code: 'portal_signed_out',
        stage: 'import',
        retryable: false,
        userMessage: '当前账号已退出登录，重新登录后可继续同步',
      );
    }
    final refreshed = await _portalClient.refreshSessionIfNeeded(
      current,
      onUnauthorized: () => _forgetPortalToken(profileId, current),
    );
    if (refreshed.accessToken != current.accessToken ||
        refreshed.expiresTs != current.expiresTs) {
      _sessions[profileId] = refreshed;
      await _writeSessionFile(profileId, refreshed);
    }
    return refreshed;
  }

  void _forgetPortalToken(String profileId, MobilePortalSession stale) {
    final current = _sessions[profileId];
    if (current == null || current.accessToken != stale.accessToken) return;
    final cleared = current.copyWith(accessToken: '', expiresTs: 0);
    _sessions[profileId] = cleared;
    unawaited(_writeSessionFile(profileId, cleared));
    if (_snapshot.portalProfileId == profileId) {
      _snapshot = _replaceSnapshot(portalProfileId: null);
      _emitSnapshotEvent();
    }
  }

  Future<void> _applyPortalBlockDecision(
    String profileId,
    MobilePortalSession session,
    String? accountBlock,
    bool confirmedRestored,
  ) async {
    final current = _sessions[profileId];
    if (current == null || current.accessToken != session.accessToken) return;
    String? nextBlock = current.accountBlock;
    if (accountBlock != null) {
      nextBlock = accountBlock;
    } else if (confirmedRestored) {
      nextBlock = null;
    }
    if (nextBlock != current.accountBlock) {
      final updated = current.copyWith(accountBlock: nextBlock);
      _sessions[profileId] = updated;
      await _writeSessionFile(profileId, updated);
    }
    if (nextBlock != null &&
        _snapshot.phase.isConnectedOrDegraded &&
        _snapshot.activeProfileId == profileId) {
      _pushLog(LogLevel.warn, '服务器已限制该账号（$nextBlock），正在断开连接');
      await disconnect(sessionId: _snapshot.sessionId);
    }
  }

  @override
  Future<String> portalHealth(String base) => _portalClient.portalHealth(base);

  @override
  Future<PortalAnnouncementList> portalPublicAnnouncements(String baseUrl) =>
      _portalClient.portalPublicAnnouncements(baseUrl);

  @override
  Future<PortalAnnouncementList> portalAnnouncements(String profileId) async {
    final session = await _requirePortalSession(profileId);
    return _portalClient.portalAnnouncements(
      session,
      onUnauthorized: () => _forgetPortalToken(profileId, session),
    );
  }

  @override
  Future<int> portalMarkAnnouncementsRead(
    String profileId, {
    List<String> ids = const [],
    bool all = false,
  }) async {
    final session = await _requirePortalSession(profileId);
    return _portalClient.portalMarkAnnouncementsRead(
      session,
      ids: ids,
      all: all,
      onUnauthorized: () => _forgetPortalToken(profileId, session),
    );
  }

  @override
  Future<String> portalInvitation(String baseUrl) =>
      _portalClient.portalInvitation(baseUrl);

  @override
  Future<bool> portalRegister({
    required String baseUrl,
    required String userName,
    required String password,
    required String displayName,
    required String invite,
  }) => _portalClient.portalRegister(
    baseUrl: baseUrl,
    userName: userName,
    password: password,
    displayName: displayName,
    invite: invite,
  );

  @override
  Future<PortalLoginStep> previewPortalLogin({
    required String baseUrl,
    required String userName,
    required String password,
    String? profileId,
    String? server,
    String? routing,
  }) async {
    if (!_initialized) await initApp();
    final origin = normalizePortalOrigin(baseUrl);
    final trimmedName = userName.trim();
    if (trimmedName.isEmpty || password.isEmpty) {
      throw const ClientError(
        code: 'validation_failed',
        stage: 'import',
        retryable: false,
        userMessage: '请输入用户名和密码',
      );
    }
    final currentPortalId = _snapshot.portalProfileId;
    if (currentPortalId != null &&
        currentPortalId != profileId &&
        (_sessions[currentPortalId]?.valid ?? false)) {
      throw const ClientError(
        code: 'validation_failed',
        stage: 'import',
        retryable: false,
        userMessage: '本机同时只能登录一个账号，请先退出当前账号',
      );
    }

    var effectiveServer = server;
    var effectiveRouting = normalizePortalRouting(routing);
    late final String title;
    if (profileId != null) {
      final existing = _profiles[profileId];
      if (existing == null || existing.summary.sourceKind != 'sbm_portal') {
        throw const ClientError(
          code: 'validation_failed',
          stage: 'import',
          retryable: false,
          userMessage: '找不到原来的账号配置，请重新登录',
        );
      }
      final oldSession = _sessions[profileId] ?? await _readSessionFile(profileId);
      if (oldSession != null &&
          (oldSession.origin != origin ||
              oldSession.userName != trimmedName)) {
        throw const ClientError(
          code: 'validation_failed',
          stage: 'import',
          retryable: false,
          userMessage: '更新此配置需使用原来的服务器和账号；如需换号，请先退出当前登录',
        );
      }
      effectiveServer = oldSession?.server;
      if (routing == null) {
        effectiveRouting = oldSession?.routing;
      }
      title = existing.summary.name;
    } else {
      title = effectiveServer != null
          ? '澄流账号 · $trimmedName（$effectiveServer）'
          : '澄流账号 · $trimmedName';
    }

    // Revoke any abandoned candidate login before issuing a new bearer.
    await _revokeAbandonedCandidates();

    final session = await _portalClient.login(
      baseUrl: origin,
      userName: trimmedName,
      password: password,
      server: effectiveServer,
      routing: effectiveRouting,
    );
    final waitingId =
        'wait-${DateTime.now().millisecondsSinceEpoch}-${++_previewCounter}';
    final login = _WaitingPortalLogin(
      id: waitingId,
      session: session,
      title: title,
      profileId: profileId,
    );
    return _advancePortalLogin(login, first: true);
  }

  @override
  Future<PortalLoginStep> resumePortalLogin(
    String waitingId,
    String? server,
  ) async {
    final waiting = _waitingLogin;
    if (waiting == null || waiting.id != waitingId) {
      throw const ClientError(
        code: 'validation_failed',
        stage: 'import',
        retryable: false,
        userMessage: '本次登录已结束，请重新登录',
      );
    }
    _waitingLogin = null;
    if (server != null) {
      validatePortalServerId(server);
      if (!waiting.servers.containsKey(server)) {
        throw const ClientError(
          code: 'validation_failed',
          stage: 'import',
          retryable: false,
          userMessage: '请选择本次登录已就绪的服务器',
        );
      }
      waiting.session = waiting.session.copyWith(server: server);
      waiting.title = '澄流账号 · ${waiting.session.userName}（$server）';
    }
    return _advancePortalLogin(waiting, first: false);
  }

  Future<PortalLoginStep> _advancePortalLogin(
    _WaitingPortalLogin login, {
    required bool first,
  }) async {
    try {
      final overviewRes = await _portalClient.readOverview(
        login.session,
        includeRules: first,
      );
      final blocked = overviewRes.overview.blocked;
      if (const {
        'node_pending',
        'node_stale',
        'node_failed',
        'rollback_failed',
      }.contains(blocked)) {
        final servers =
            (login.session.server == null && login.profileId == null)
            ? overviewRes.availableServers
            : const <String, String>{};
        if (blocked == 'node_pending' || servers.isNotEmpty) {
          login.servers = servers;
          _waitingLogin = login;
          return LoginWaiting.fromJson({
            'waiting_id': login.id,
            'applied': overviewRes.overview.appliedCount,
            'enabled': overviewRes.overview.enabledCount,
            'reason': blocked!,
            'servers': servers,
          });
        }
      }
      final issue = overviewRes.overview.accountIssue;
      if (issue != null) {
        throw ClientError(
          code: 'validation_failed',
          stage: 'import',
          retryable: false,
          userMessage: issue,
        );
      }
      final catalog = overviewRes.buildCatalog();
      final downloaded = await _portalClient.downloadConfig(login.session);
      return await _previewBytes(
        downloaded.bytes,
        suggestedName: login.title,
        sourceKind: 'sbm_portal',
        sourceUrl: login.session.origin,
        profileIdOverride: login.profileId,
        portalSession: login.session,
        portalNodes: catalog,
      );
    } catch (_) {
      await _revokeSessions([login.session]);
      rethrow;
    }
  }

  Future<void> _revokeAbandonedCandidates() async {
    final sessions = <MobilePortalSession>[];
    if (_waitingLogin != null) {
      sessions.add(_waitingLogin!.session);
      _waitingLogin = null;
    }
    _previews.removeWhere((_, p) {
      if (p.portalSession != null) {
        sessions.add(p.portalSession!);
        return true;
      }
      return false;
    });
    _staged.removeWhere((_, s) {
      if (s.portalSession != null) {
        sessions.add(s.portalSession!);
        return true;
      }
      return false;
    });
    await _revokeSessions(sessions);
  }

  Future<bool> _revokeSessions(List<MobilePortalSession> incoming) async {
    final all = [..._pendingRevocations, ...incoming];
    _pendingRevocations.clear();
    final seen = <String>{};
    var confirmed = true;
    for (final s in all) {
      if (s.accessToken.isEmpty || !seen.add(s.accessToken)) continue;
      final ok = await _portalClient.logoutRemote(s);
      if (!ok) {
        confirmed = false;
        _pendingRevocations.add(s);
      }
    }
    return confirmed;
  }

  @override
  Future<bool> discardPortalLogin(String candidateId) async {
    final sessions = <MobilePortalSession>[];
    if (_waitingLogin?.id == candidateId) {
      sessions.add(_waitingLogin!.session);
      _waitingLogin = null;
    }
    final preview = _previews.remove(candidateId);
    if (preview?.portalSession != null) {
      sessions.add(preview!.portalSession!);
    }
    final staged = _staged.remove(candidateId);
    if (staged?.portalSession != null) {
      sessions.add(staged!.portalSession!);
    }
    return _revokeSessions(sessions);
  }

  @override
  Future<bool> cleanupUnusedPortalLogins() async {
    final sessions = <MobilePortalSession>[];
    if (_waitingLogin != null) {
      sessions.add(_waitingLogin!.session);
      _waitingLogin = null;
    }
    _previews.removeWhere((_, p) {
      if (p.portalSession != null) {
        sessions.add(p.portalSession!);
        return true;
      }
      return false;
    });
    _staged.removeWhere((_, s) {
      if (s.portalSession != null) {
        sessions.add(s.portalSession!);
        return true;
      }
      return false;
    });
    return _revokeSessions(sessions);
  }

  @override
  Future<PortalOverview> portalOverview(String profileId) async {
    final session = await _requirePortalSession(profileId);
    final res = await _portalClient.readOverview(
      session,
      includeRules: true,
      onUnauthorized: () => _forgetPortalToken(profileId, session),
    );
    await _applyPortalBlockDecision(
      profileId,
      session,
      res.accountBlock,
      res.confirmedRestored,
    );
    final record = _profiles[profileId];
    if (record != null) {
      try {
        _portalCatalogCache = (
          ownerId: profileId,
          revision: record.summary.revision,
          catalog: res.buildCatalog(),
        );
      } catch (_) {}
    }
    return res.overview;
  }

  @override
  Future<PortalOverview> portalReadiness(String profileId) async {
    final session = await _requirePortalSession(profileId);
    final res = await _portalClient.readOverview(
      session,
      includeRules: false,
      onUnauthorized: () => _forgetPortalToken(profileId, session),
    );
    await _applyPortalBlockDecision(
      profileId,
      session,
      res.accountBlock,
      res.confirmedRestored,
    );
    return res.overview;
  }

  @override
  Future<PortalUpdate> syncPortalConfig(String profileId, int revision) async {
    final session = await _requirePortalSession(profileId);
    final record = _profiles[profileId];
    if (record == null || record.summary.revision != revision) {
      throw const ClientError(
        code: 'validation_failed',
        stage: 'import',
        retryable: false,
        userMessage: '配置已更新，请重新同步',
      );
    }
    Map<String, PortalNodeCatalogEntry> catalog;
    final cached = _portalCatalogCache;
    if (cached != null &&
        cached.ownerId == profileId &&
        cached.revision == revision) {
      catalog = cached.catalog;
      _portalCatalogCache = null;
    } else {
      final ov = await _portalClient.readOverview(
        session,
        includeRules: false,
        onUnauthorized: () => _forgetPortalToken(profileId, session),
      );
      catalog = ov.buildCatalog();
    }

    final downloaded = await _portalClient.downloadConfig(
      session,
      ifNoneMatchSha256: record.summary.rawSha256,
      onUnauthorized: () => _forgetPortalToken(profileId, session),
    );
    final unchangedBytes =
        downloaded.notModified ||
        sha256.convert(downloaded.bytes).toString() == record.summary.rawSha256;
    if (unchangedBytes) {
      if (catalog.isNotEmpty) {
        record.portalNodes = catalog;
        final rawMap =
            jsonDecode(await record.configFile.readAsString())
                as Map<String, dynamic>;
        record.summary = _copyProfile(
          _buildSummary(
            rawMap,
            id: record.id,
            name: record.summary.name,
            sourceKind: record.summary.sourceKind,
            sourceUrl: record.sourceUrl,
            rawSha256: record.summary.rawSha256,
            revision: record.summary.revision,
            active: record.summary.isActive,
            addedTun: false,
            portalNodes: catalog,
            preferredNodeOverride: record.preferredNode,
          ),
          lastGoodRevision: record.previousRevision,
          hasRollback: record.summary.hasRollback,
        );
        _snapshot = _replaceSnapshot(profiles: _activeSummaries());
        await _persistProfiles();
        _emitSnapshotEvent();
      }
      return PortalUpdate.unchanged;
    }

    // Auto-save outbound-only changes when user enabled portalAutoSave.
    if (_snapshot.preferences.portalAutoSave &&
        _snapshot.activeProfileId == profileId) {
      try {
        final nextMap =
            jsonDecode(utf8.decode(downloaded.bytes)) as Map<String, dynamic>;
        final currMap =
            jsonDecode(await record.configFile.readAsString())
                as Map<String, dynamic>;
        final nextWithoutOutbounds = deepCopyJsonMap(nextMap)
          ..remove('outbounds');
        final currWithoutOutbounds = deepCopyJsonMap(currMap)
          ..remove('outbounds');
        final nextRules = _maps(_asMap(nextMap['route'])['rule_set'])
            .where((r) => r['type'] == 'remote')
            .toList();
        if (nextRules.isEmpty &&
            jsonEncode(nextWithoutOutbounds) ==
                jsonEncode(currWithoutOutbounds)) {
          final preview = await _previewBytes(
            downloaded.bytes,
            suggestedName: record.summary.name,
            sourceKind: 'sbm_portal',
            sourceUrl: session.origin,
            profileIdOverride: profileId,
            portalSession: session,
            portalNodes: catalog,
          );
          final staged = await stageRules(
            preview.previewId,
            consentRawSha256: preview.rawSha256,
            consentHttpRules: true,
          );
          await commitProfile(
            staged.stagedId,
            profileName: record.summary.name,
            expectedRevision: revision,
            activate: true,
          );
          return PortalUpdate.saved;
        }
      } catch (_) {}
    }

    return PortalUpdate.review;
  }

  @override
  Future<ImportPreview> previewPortalScope(
    String profileId,
    String? server,
  ) async {
    validatePortalServerId(server);
    final session = await _requirePortalSession(profileId);
    final record = _profiles[profileId];
    if (record == null) throw _profileMissing();
    final updatedSession = session.copyWith(server: server);
    final ov = await _portalClient.readOverview(
      updatedSession,
      includeRules: false,
      onUnauthorized: () => _forgetPortalToken(profileId, session),
    );
    final issue = ov.overview.accountIssue;
    if (issue != null) {
      throw ClientError(
        code: 'validation_failed',
        stage: 'import',
        retryable: false,
        userMessage: issue,
      );
    }
    final catalog = ov.buildCatalog();
    final downloaded = await _portalClient.downloadConfig(
      updatedSession,
      onUnauthorized: () => _forgetPortalToken(profileId, session),
    );
    return _previewBytes(
      downloaded.bytes,
      suggestedName: record.summary.name,
      sourceKind: 'sbm_portal',
      sourceUrl: updatedSession.origin,
      profileIdOverride: profileId,
      portalSession: updatedSession,
      portalNodes: catalog,
    );
  }

  @override
  Future<ImportPreview> previewPortalRouting(
    String profileId, {
    String? routing,
  }) async {
    final normalized = normalizePortalRouting(routing);
    final session = await _requirePortalSession(profileId);
    final record = _profiles[profileId];
    if (record == null) throw _profileMissing();
    final updatedSession = session.copyWith(routing: normalized);
    final ov = await _portalClient.readOverview(
      updatedSession,
      includeRules: false,
      onUnauthorized: () => _forgetPortalToken(profileId, session),
    );
    final issue = ov.overview.accountIssue;
    if (issue != null) {
      throw ClientError(
        code: 'validation_failed',
        stage: 'import',
        retryable: false,
        userMessage: issue,
      );
    }
    final catalog = ov.buildCatalog();
    final downloaded = await _portalClient.downloadConfig(
      updatedSession,
      onUnauthorized: () => _forgetPortalToken(profileId, session),
    );
    return _previewBytes(
      downloaded.bytes,
      suggestedName: record.summary.name,
      sourceKind: 'sbm_portal',
      sourceUrl: updatedSession.origin,
      profileIdOverride: profileId,
      portalSession: updatedSession,
      portalNodes: catalog,
    );
  }

  @override
  Future<bool> portalLogout(String profileId) async {
    final session = _sessions[profileId];
    if (_snapshot.portalProfileId != profileId || session == null) {
      throw const ClientError(
        code: 'portal_signed_out',
        stage: 'import',
        retryable: false,
        userMessage: '当前账号已退出登录',
      );
    }
    await _clearPortalAccountLocal(profileId, session);
    return _portalClient.logoutRemote(session);
  }

  Future<void> _clearPortalAccountLocal(
    String profileId,
    MobilePortalSession session,
  ) async {
    await disconnect(sessionId: _snapshot.sessionId);
    final toRemove = <String>[];
    for (final entry in _profiles.entries) {
      if (entry.value.summary.sourceKind != 'sbm_portal') continue;
      final s = _sessions[entry.key];
      if (entry.key == profileId ||
          (s != null &&
              s.origin == session.origin &&
              s.userName == session.userName)) {
        toRemove.add(entry.key);
      }
    }
    for (final id in toRemove) {
      final rec = _profiles.remove(id);
      _sessions.remove(id);
      await _deleteSessionFile(id);
      try {
        final dir = Directory(p.join(_profilesDirectory.path, id));
        if (dir.existsSync()) await dir.delete(recursive: true);
        if (rec != null && rec.configFile.existsSync()) {
          await rec.configFile.delete();
        }
      } catch (_) {}
    }
    _previews.removeWhere((_, p) => p.preview.sourceKind == 'sbm_portal');
    _staged.removeWhere((_, s) => s.preview.sourceKind == 'sbm_portal');
    _portalCatalogCache = null;
    _setActiveProfile(null, persist: false);
    _snapshot = _replaceSnapshot(
      activeProfileId: null,
      portalProfileId: null,
      profiles: _activeSummaries(),
      lastError: null,
    );
    await _persistProfiles();
    _emitSnapshotEvent();
  }

  @override
  Future<List<PortalDevice>> portalDevices(String profileId) async {
    final session = await _requirePortalSession(profileId);
    return _portalClient.portalDevices(
      session,
      onUnauthorized: () => _forgetPortalToken(profileId, session),
    );
  }

  @override
  Future<void> portalRevokeDevice(String profileId, String deviceId) async {
    final session = await _requirePortalSession(profileId);
    return _portalClient.portalRevokeDevice(
      session,
      deviceId,
      onUnauthorized: () => _forgetPortalToken(profileId, session),
    );
  }

  @override
  Future<PortalHistory> portalTraffic(String profileId, int days) async {
    final session = await _requirePortalSession(profileId);
    return _portalClient.portalTraffic(
      session,
      days,
      onUnauthorized: () => _forgetPortalToken(profileId, session),
    );
  }

  @override
  Future<Map<String, dynamic>> portalStatistics(
    String id,
    int days,
  ) async {
    final session = await _requirePortalSession(id);
    return _portalClient.portalStatistics(
      session,
      days,
      onUnauthorized: () => _forgetPortalToken(id, session),
    );
  }

  @override
  Future<Map<String, dynamic>> portalLink(
    String id,
    String operation,
    int days,
    int? maxAccess, {
    String? routing,
  }) async {
    final session = await _requirePortalSession(id);
    return _portalClient.portalLink(
      session,
      operation,
      days,
      maxAccess,
      routing: routing,
      onUnauthorized: () => _forgetPortalToken(id, session),
    );
  }

  @override
  Future<void> portalProfile(String id, String display) async {
    final session = await _requirePortalSession(id);
    return _portalClient.portalProfile(
      session,
      display,
      onUnauthorized: () => _forgetPortalToken(id, session),
    );
  }

  @override
  Future<void> portalPassword(String id, String old, String next) async {
    final session = await _requirePortalSession(id);
    await _portalClient.portalPassword(
      session,
      old,
      next,
      onUnauthorized: () => _forgetPortalToken(id, session),
    );
    await _clearPortalAccountLocal(id, session);
  }

  @override
  Future<void> portalRotate(String id, String password) async {
    final session = await _requirePortalSession(id);
    await _portalClient.portalRotate(
      session,
      password,
      onUnauthorized: () => _forgetPortalToken(id, session),
    );
  }

  @override
  Future<DnsWhitelist> portalDnsWhitelist(
    String id, {
    DnsWhitelist? update,
  }) async {
    final session = await _requirePortalSession(id);
    return _portalClient.portalDnsWhitelist(
      session,
      update: update,
      onUnauthorized: () => _forgetPortalToken(id, session),
    );
  }

  @override
  Stream<PortalActivity> portalActivity(String id) async* {
    final session = await _requirePortalSession(id);
    yield* _portalClient.portalActivity(
      session,
      onUnauthorized: () => _forgetPortalToken(id, session),
    );
  }

  // ---------------------------------------------------------------------------
  // Snapshot & Serialization Helpers
  // ---------------------------------------------------------------------------

  ClientError _profileMissing() => const ClientError(
    code: 'profile_missing',
    stage: 'profile',
    retryable: false,
    userMessage: '未找到配置。',
  );

  void _setActiveProfile(String? id, {bool persist = true}) {
    for (final record in _profiles.values) {
      record.summary = _copyProfile(record.summary, isActive: record.id == id);
    }
    if (persist && _initialized) unawaited(_persistProfiles());
  }

  List<ProfileSummary> _activeSummaries() =>
      _profiles.values.map((record) => record.summary).toList(growable: false);

  AppSnapshot _replaceSnapshot({
    ConnectionPhase? phase,
    ReachabilityState? reachability,
    Object? sessionId = _keepSnapshotValue,
    Object? runningProfile = _keepSnapshotValue,
    Object? activeProfileId = _keepSnapshotValue,
    Object? portalProfileId = _keepSnapshotValue,
    List<ProfileSummary>? profiles,
    CoreInfo? core,
    Object? activeGroup = _keepSnapshotValue,
    Object? activeNode = _keepSnapshotValue,
    Object? preferredNode = _keepSnapshotValue,
    Object? activeRoutingMode = _keepSnapshotValue,
    Object? activeIpRouting = _keepSnapshotValue,
    Object? activeMobileSettings = _keepSnapshotValue,
    Object? lastError = _keepSnapshotValue,
    Object? connectedSinceMs = _keepSnapshotValue,
    int? elapsedSecs,
    Object? downloadBps = _keepSnapshotValue,
    Object? uploadBps = _keepSnapshotValue,
    Object? downlinkTotal = _keepSnapshotValue,
    Object? uplinkTotal = _keepSnapshotValue,
    Object? proxyDownlinkTotal = _keepSnapshotValue,
    Object? proxyUplinkTotal = _keepSnapshotValue,
    Object? connectionsIn = _keepSnapshotValue,
    Object? connectionsOut = _keepSnapshotValue,
    Object? memoryBytes = _keepSnapshotValue,
    Object? goroutines = _keepSnapshotValue,
    Object? outletIp = _keepSnapshotValue,
    Object? outletCountryCode = _keepSnapshotValue,
    List<TrafficPoint>? trafficHistory,
    UserPreferences? preferences,
    List<LogEntry>? logs,
    List<LogEntry>? startupDiagnostics,
    String? appVersion,
    AppUpdateInfo? appUpdate,
    bool bumpSequence = true,
  }) {
    final nextSessionId = identical(sessionId, _keepSnapshotValue)
        ? _snapshot.sessionId
        : sessionId as String?;
    final nextRunningProfile = identical(runningProfile, _keepSnapshotValue)
        ? _snapshot.runningProfile
        : runningProfile as ProfileSummary?;
    final nextActiveProfileId = identical(activeProfileId, _keepSnapshotValue)
        ? _snapshot.activeProfileId
        : activeProfileId as String?;
    final nextPortalProfileId = identical(portalProfileId, _keepSnapshotValue)
        ? _snapshot.portalProfileId
        : portalProfileId as String?;
    final nextLastError = identical(lastError, _keepSnapshotValue)
        ? _snapshot.lastError
        : lastError as ClientError?;
    final nextConnectedSinceMs = identical(connectedSinceMs, _keepSnapshotValue)
        ? _snapshot.connectedSinceMs
        : connectedSinceMs as int?;
    final nextActiveGroup = identical(activeGroup, _keepSnapshotValue)
        ? (_activeGroup ?? _snapshot.activeGroup)
        : activeGroup as String?;
    final nextActiveNode = identical(activeNode, _keepSnapshotValue)
        ? (_activeNode ?? _snapshot.activeNode)
        : activeNode as String?;
    final nextPreferredNode = identical(preferredNode, _keepSnapshotValue)
        ? ((nextActiveProfileId != null
                  ? _profiles[nextActiveProfileId]?.summary.preferredNode
                  : null) ??
              _snapshot.preferredNode)
        : preferredNode as String?;
    final nextActiveRoutingMode = identical(activeRoutingMode, _keepSnapshotValue)
        ? (_snapshot.activeRoutingMode ??
              (preferences ?? _snapshot.preferences).localProxyRoutingMode)
        : activeRoutingMode as LocalProxyRoutingMode?;
    final nextActiveIpRouting = identical(activeIpRouting, _keepSnapshotValue)
        ? _snapshot.activeIpRouting
        : activeIpRouting as IpRouting?;
    final nextActiveMobileSettings =
        identical(activeMobileSettings, _keepSnapshotValue)
        ? _snapshot.activeMobileSettings
        : activeMobileSettings as MobileProxySettings?;
    final nextDownloadBps = identical(downloadBps, _keepSnapshotValue)
        ? _snapshot.downloadBps
        : downloadBps as int?;
    final nextUploadBps = identical(uploadBps, _keepSnapshotValue)
        ? _snapshot.uploadBps
        : uploadBps as int?;
    final nextDownlinkTotal = identical(downlinkTotal, _keepSnapshotValue)
        ? _snapshot.downlinkTotal
        : downlinkTotal as int?;
    final nextUplinkTotal = identical(uplinkTotal, _keepSnapshotValue)
        ? _snapshot.uplinkTotal
        : uplinkTotal as int?;
    final nextProxyDownlinkTotal =
        identical(proxyDownlinkTotal, _keepSnapshotValue)
        ? _snapshot.proxyDownlinkTotal
        : proxyDownlinkTotal as int?;
    final nextProxyUplinkTotal = identical(proxyUplinkTotal, _keepSnapshotValue)
        ? _snapshot.proxyUplinkTotal
        : proxyUplinkTotal as int?;
    final nextConnectionsIn = identical(connectionsIn, _keepSnapshotValue)
        ? _snapshot.connectionsIn
        : connectionsIn as int?;
    final nextConnectionsOut = identical(connectionsOut, _keepSnapshotValue)
        ? _snapshot.connectionsOut
        : connectionsOut as int?;
    final nextMemoryBytes = identical(memoryBytes, _keepSnapshotValue)
        ? _snapshot.memoryBytes
        : memoryBytes as int?;
    final nextGoroutines = identical(goroutines, _keepSnapshotValue)
        ? _snapshot.goroutines
        : goroutines as int?;
    final nextOutletIp = identical(outletIp, _keepSnapshotValue)
        ? _snapshot.outletIp
        : outletIp as String?;
    final nextOutletCountryCode =
        identical(outletCountryCode, _keepSnapshotValue)
        ? _snapshot.outletCountryCode
        : outletCountryCode as String?;

    return AppSnapshot(
      seq: bumpSequence ? _snapshot.seq + 1 : _snapshot.seq,
      operationId: null,
      sessionId: nextSessionId,
      phase: phase ?? _snapshot.phase,
      reachability: reachability ?? _snapshot.reachability,
      core: core ?? _snapshot.core,
      activeProfileId: nextActiveProfileId,
      portalProfileId: nextPortalProfileId,
      runningProfile: nextRunningProfile,
      profiles: profiles ?? _snapshot.profiles,
      activeGroup: nextActiveGroup,
      activeNode: nextActiveNode,
      preferredNode: nextPreferredNode,
      activeProxyMode: ProxyMode.tun,
      activeRoutingMode: nextActiveRoutingMode,
      activeLocalProxyPort: null,
      activeBypassLocalAddresses: null,
      activeIpRouting: nextActiveIpRouting,
      activeMobileSettings: nextActiveMobileSettings,
      cleanupRequired: false,
      systemProxyActive: false,
      controlApiHealthy: (phase ?? _snapshot.phase).isConnectedOrDegraded,
      connectedSinceMs: nextConnectedSinceMs,
      elapsedSecs: elapsedSecs ?? _snapshot.elapsedSecs,
      downloadBps: nextDownloadBps,
      uploadBps: nextUploadBps,
      downlinkTotal: nextDownlinkTotal,
      uplinkTotal: nextUplinkTotal,
      proxyDownlinkTotal: nextProxyDownlinkTotal,
      proxyUplinkTotal: nextProxyUplinkTotal,
      connectionsIn: nextConnectionsIn,
      connectionsOut: nextConnectionsOut,
      memoryBytes: nextMemoryBytes,
      goroutines: nextGoroutines,
      outletIp: nextOutletIp,
      outletCountryCode: nextOutletCountryCode,
      trafficHistory: trafficHistory ?? _snapshot.trafficHistory,
      logs: logs ?? _snapshot.logs,
      startupDiagnostics: startupDiagnostics ?? _snapshot.startupDiagnostics,
      lastError: nextLastError,
      recoveryItems: const [],
      recoveryCheckedAtMs: null,
      appVersion: appVersion ?? _snapshot.appVersion,
      appUpdate: appUpdate ?? _snapshot.appUpdate,
      preferences: preferences ?? _snapshot.preferences,
      capabilities: _snapshot.capabilities,
    );
  }

  ProfileSummary _copyProfile(
    ProfileSummary profile, {
    String? name,
    int? revision,
    int? lastGoodRevision,
    bool? hasRollback,
    bool? isActive,
    bool? checkPassed,
    int? updatedAtMs,
  }) => ProfileSummary(
    id: profile.id,
    name: name ?? profile.name,
    sourceKind: profile.sourceKind,
    sourceHost: profile.sourceHost,
    sourceIsHttp: profile.sourceIsHttp,
    revision: revision ?? profile.revision,
    lastGoodRevision: lastGoodRevision ?? profile.lastGoodRevision,
    hasRollback: hasRollback ?? profile.hasRollback,
    isActive: isActive ?? profile.isActive,
    rawSha256: profile.rawSha256,
    rulesReady: profile.rulesReady,
    checkPassed: checkPassed ?? profile.checkPassed,
    canActivate: profile.canActivate,
    hasHttpRules: profile.hasHttpRules,
    nodeCount: profile.nodeCount,
    ruleSetCount: profile.ruleSetCount,
    routeRuleCount: profile.routeRuleCount,
    dnsServerCount: profile.dnsServerCount,
    httpClientCount: profile.httpClientCount,
    tunInterfaceName: profile.tunInterfaceName,
    autoRoute: profile.autoRoute,
    strictRoute: profile.strictRoute,
    selectorTag: profile.selectorTag,
    interruptExistConnections: profile.interruptExistConnections,
    defaultNode: profile.defaultNode,
    preferredNode: profile.preferredNode,
    requiresNodeSelection: profile.requiresNodeSelection,
    nodes: profile.nodes,
    ruleSources: profile.ruleSources,
    strippedFields: profile.strippedFields,
    warnings: profile.warnings,
    blockingIssues: profile.blockingIssues,
    updatedAtMs: updatedAtMs ?? profile.updatedAtMs,
  );

  Map<String, dynamic> _profileToJson(ProfileSummary profile) => {
    'id': profile.id,
    'name': profile.name,
    'source_kind': profile.sourceKind,
    'source_host': profile.sourceHost,
    'source_is_http': profile.sourceIsHttp,
    'revision': profile.revision,
    'last_good_revision': profile.lastGoodRevision,
    'has_rollback': profile.hasRollback,
    'is_active': profile.isActive,
    'raw_sha256': profile.rawSha256,
    'rules_ready': profile.rulesReady,
    'check_passed': profile.checkPassed,
    'can_activate': profile.canActivate,
    'has_http_rules': profile.hasHttpRules,
    'node_count': profile.nodeCount,
    'rule_set_count': profile.ruleSetCount,
    'route_rule_count': profile.routeRuleCount,
    'dns_server_count': profile.dnsServerCount,
    'http_client_count': profile.httpClientCount,
    'tun_interface_name': profile.tunInterfaceName,
    'auto_route': profile.autoRoute,
    'strict_route': profile.strictRoute,
    'selector_tag': profile.selectorTag,
    'interrupt_exist_connections': profile.interruptExistConnections,
    'default_node': profile.defaultNode,
    'preferred_node': profile.preferredNode,
    'requires_node_selection': profile.requiresNodeSelection,
    'nodes': [
      for (final node in profile.nodes)
        {
          if (node.portalProfileId != null || node.portalDisplayName != null)
            'portal': {
              'profile_id': node.portalProfileId,
              'display_name': node.portalDisplayName,
            },
          'tag': node.tag,
          'protocol': node.protocol,
          'transport_summary': node.transportSummary,
          'is_default': node.isDefault,
          'is_selected': node.isSelected,
          'is_active': node.isActive,
        },
    ],
    'rule_sources': [
      for (final rule in profile.ruleSources)
        {
          'tag': rule.tag,
          'format': rule.format,
          'is_remote': rule.isRemote,
          'is_http': rule.isHttp,
          'host': rule.host,
          'url_redacted': rule.urlRedacted,
          'http_client': rule.httpClient,
          'can_stage_equivalently': rule.canStageEquivalently,
          'sha256': rule.sha256,
          'size_bytes': rule.sizeBytes,
          'status': rule.status,
        },
    ],
    'stripped_fields': profile.strippedFields,
    'warnings': profile.warnings,
    'blocking_issues': [
      for (final issue in profile.blockingIssues)
        {
          'field_path': issue.fieldPath,
          'blocking': issue.blocking,
          'message': issue.message,
        },
    ],
    'updated_at_ms': profile.updatedAtMs,
  };

  Map<String, dynamic> _snapshotToJson(AppSnapshot snapshot) => {
    'seq': snapshot.seq,
    'session_id': snapshot.sessionId,
    'phase': _phaseWire(snapshot.phase),
    'reachability': snapshot.reachability.name,
    'core': {
      'target_version': snapshot.core.targetVersion,
      'target_arch': snapshot.core.targetArch,
      'installed': snapshot.core.installed,
      'verified': snapshot.core.verified,
      'bundled': snapshot.core.bundled,
      'exe_sha256': snapshot.core.exeSha256,
      'zip_sha256': snapshot.core.zipSha256,
      'source_url': snapshot.core.sourceUrl,
      'download_size_bytes': snapshot.core.downloadSizeBytes,
      'build_tags': snapshot.core.buildTags,
    },
    'active_profile_id': snapshot.activeProfileId,
    'portal_profile_id': snapshot.portalProfileId,
    'running_profile': snapshot.runningProfile == null
        ? null
        : _profileToJson(snapshot.runningProfile!),
    'profiles': snapshot.profiles.map(_profileToJson).toList(),
    'active_group': snapshot.activeGroup,
    'active_node': snapshot.activeNode,
    'preferred_node': snapshot.preferredNode,
    'active_proxy_mode': snapshot.activeProxyMode?.wire,
    'active_routing_mode': snapshot.activeRoutingMode?.wire,
    'active_ip_routing': snapshot.activeIpRouting?.toJson(),
    'active_mobile_settings': snapshot.activeMobileSettings?.toJson(),
    'control_api_healthy': snapshot.controlApiHealthy,
    'connected_since_ms': snapshot.connectedSinceMs,
    'elapsed_secs': snapshot.elapsedSecs,
    'download_bps': snapshot.downloadBps,
    'upload_bps': snapshot.uploadBps,
    'downlink_total': snapshot.downlinkTotal,
    'uplink_total': snapshot.uplinkTotal,
    'proxy_downlink_total': snapshot.proxyDownlinkTotal,
    'proxy_uplink_total': snapshot.proxyUplinkTotal,
    'connections_in': snapshot.connectionsIn,
    'connections_out': snapshot.connectionsOut,
    'memory_bytes': snapshot.memoryBytes,
    'goroutines': snapshot.goroutines,
    'outlet_ip': snapshot.outletIp,
    'outlet_country_code': snapshot.outletCountryCode,
    'traffic_history': [
      for (final pt in snapshot.trafficHistory)
        {
          'timestamp_ms': pt.timestampMs,
          'download_bps': pt.downloadBps,
          'upload_bps': pt.uploadBps,
        },
    ],
    'cleanup_required': snapshot.cleanupRequired,
    'system_proxy_active': snapshot.systemProxyActive,
    'logs': [
      for (final log in snapshot.logs)
        {
          'seq': log.seq,
          'timestamp_ms': log.timestampMs,
          'level': log.level.name,
          'message': log.message,
        },
    ],
    'startup_diagnostics': [
      for (final diag in snapshot.startupDiagnostics)
        {
          'seq': diag.seq,
          'timestamp_ms': diag.timestampMs,
          'level': diag.level.name,
          'message': diag.message,
        },
    ],
    'last_error': snapshot.lastError == null
        ? null
        : {
            'code': snapshot.lastError!.code,
            'stage': snapshot.lastError!.stage,
            'field_path': snapshot.lastError!.fieldPath,
            'retryable': snapshot.lastError!.retryable,
            'user_message': snapshot.lastError!.userMessage,
          },
    'recovery_items': const [],
    'app_version': snapshot.appVersion,
    'app_update': {
      'current_version': snapshot.appUpdate.currentVersion,
      'status': _updateStatusWire(snapshot.appUpdate.status),
      'checked_at_ms': snapshot.appUpdate.checkedAtMs,
      'latest_version': snapshot.appUpdate.latestVersion,
      'release_tag': snapshot.appUpdate.releaseTag,
      'release_name': snapshot.appUpdate.releaseName,
      'release_notes': snapshot.appUpdate.releaseNotes,
      'published_at': snapshot.appUpdate.publishedAt,
      'release_page_url': snapshot.appUpdate.releasePageUrl,
      'asset_name': snapshot.appUpdate.assetName,
      'asset_download_url': snapshot.appUpdate.assetDownloadUrl,
      'asset_size_bytes': snapshot.appUpdate.assetSizeBytes,
      'asset_sha256': snapshot.appUpdate.assetSha256,
      'downloaded_path': snapshot.appUpdate.downloadedPath,
      'message': snapshot.appUpdate.message,
    },
    'preferences': snapshot.preferences.toJson(),
    'capabilities': {
      'supports_tun': snapshot.capabilities.supportsTun,
      'supports_local_proxy': snapshot.capabilities.supportsLocalProxy,
      'supports_live_select': snapshot.capabilities.supportsLiveSelect,
      'supports_traffic': snapshot.capabilities.supportsTraffic,
      'can_install_core': snapshot.capabilities.canInstallCore,
      'supports_tray': snapshot.capabilities.supportsTray,
      'tun_service_installed': snapshot.capabilities.tunServiceInstalled,
    },
  };

  String _updateStatusWire(UpdateCheckStatus status) => switch (status) {
    UpdateCheckStatus.idle => 'idle',
    UpdateCheckStatus.upToDate => 'up_to_date',
    UpdateCheckStatus.updateAvailable => 'update_available',
    UpdateCheckStatus.downloaded => 'downloaded',
    UpdateCheckStatus.error => 'error',
  };

  String _phaseWire(ConnectionPhase phase) => switch (phase) {
    ConnectionPhase.missingCore => 'missing_core',
    ConnectionPhase.missingProfile => 'missing_profile',
    ConnectionPhase.profileNeedsReview => 'profile_needs_review',
    ConnectionPhase.disconnected => 'disconnected',
    ConnectionPhase.preparing => 'preparing',
    ConnectionPhase.awaitingElevation => 'awaiting_elevation',
    ConnectionPhase.starting => 'starting',
    ConnectionPhase.connected => 'connected',
    ConnectionPhase.controlApiLost => 'control_api_lost',
    ConnectionPhase.disconnecting => 'disconnecting',
    ConnectionPhase.failed => 'failed',
    ConnectionPhase.recoveryPending => 'recovery_pending',
  };
}

class _MobileProfileRecord {
  _MobileProfileRecord({
    required this.id,
    required this.configFile,
    required this.summary,
    required this.sourceUrl,
    this.ruleLocalPaths = const {},
    this.portalNodes = const {},
    this.preferredNode,
    this.preferredProfileId,
    this.previousConfigFile,
    this.previousRevision,
    this.previousRuleLocalPaths = const {},
    this.previousPortalNodes = const {},
  });

  final String id;
  File configFile;
  ProfileSummary summary;
  final String? sourceUrl;
  Map<String, String> ruleLocalPaths;
  Map<String, PortalNodeCatalogEntry> portalNodes;
  String? preferredNode;
  String? preferredProfileId;
  File? previousConfigFile;
  int? previousRevision;
  Map<String, String> previousRuleLocalPaths;
  Map<String, PortalNodeCatalogEntry> previousPortalNodes;
}

class _PendingMobilePreview {
  _PendingMobilePreview({
    required this.preview,
    required this.config,
    required this.sourceUrl,
    this.portalSession,
    this.portalNodes = const {},
  });

  final ImportPreview preview;
  final Map<String, dynamic> config;
  final String? sourceUrl;
  final MobilePortalSession? portalSession;
  final Map<String, PortalNodeCatalogEntry> portalNodes;
}

class _PendingMobileStaged {
  _PendingMobileStaged({
    required this.preview,
    required this.config,
    required this.sourceUrl,
    this.portalSession,
    this.portalNodes = const {},
    this.ruleLocalPaths = const {},
    this.stagedRuleMeta = const {},
    required this.kernelCheckPassed,
  });

  final ImportPreview preview;
  final Map<String, dynamic> config;
  final String? sourceUrl;
  final MobilePortalSession? portalSession;
  final Map<String, PortalNodeCatalogEntry> portalNodes;
  final Map<String, String> ruleLocalPaths;
  final Map<String, ({String sha256, int sizeBytes})> stagedRuleMeta;
  final bool kernelCheckPassed;
}

class _WaitingPortalLogin {
  _WaitingPortalLogin({
    required this.id,
    required this.session,
    required this.title,
    required this.profileId,
  });

  final String id;
  MobilePortalSession session;
  String title;
  final String? profileId;
  Map<String, String> servers = const {};
}
