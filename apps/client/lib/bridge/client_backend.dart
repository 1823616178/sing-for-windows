import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:path/path.dart' as p;

import '../models/client_models.dart';
import '../models/portal.dart';
import 'generated/api.dart' as rust_api;
import 'generated/frb_generated.dart';

abstract class ClientBackend {
  Future<AppSnapshot> deactivateProfile(String id);
  Future<String> portalHealth(String base);
  Future<void> portalProfile(String id, String display);
  Future<DnsWhitelist> portalDnsWhitelist(String id, {DnsWhitelist? update});
  Future<void> portalPassword(String id, String old, String next);
  Future<void> portalRotate(String id, String password);
  Stream<PortalActivity> portalActivity(String id);
  Future<Map<String, dynamic>> portalLink(
    String id,
    String operation,
    int days,
    int? maxAccess, {
    String? routing,
  });
  Future<Map<String, dynamic>> portalStatistics(String id, int days);
  Future<List<NodeMeasurement>> probeNodes(
    String sessionId,
    List<String> members,
  );
  Future<String> portalInvitation(String baseUrl);
  Future<bool> portalRegister({
    required String baseUrl,
    required String userName,
    required String password,
    required String displayName,
    required String invite,
  });
  Future<bool> portalLogout(String profileId);
  Future<List<PortalDevice>> portalDevices(String profileId);
  Future<void> portalRevokeDevice(String profileId, String deviceId);
  Future<PortalHistory> portalTraffic(String profileId, int days);
  Future<PortalOverview> portalOverview(String profileId);
  Future<PortalOverview> portalReadiness(String profileId);
  Future<PortalAnnouncementList> portalPublicAnnouncements(String baseUrl);
  Future<PortalAnnouncementList> portalAnnouncements(String profileId);
  Future<int> portalMarkAnnouncementsRead(
    String profileId, {
    List<String> ids = const [],
    bool all = false,
  });
  Future<PortalLoginStep> resumePortalLogin(String waitingId, String? server);
  Future<PortalUpdate> syncPortalConfig(String profileId, int revision);
  Future<AppSnapshot> initApp({String? dataDir});
  Future<AppSnapshot> getSnapshot();
  Stream<Map<String, dynamic>> subscribeEvents();

  Future<CoreInfo> inspectCore();
  Future<CoreInfo> prepareCoreOnline();
  Future<CoreInfo> prepareCoreOffline(String zipPath);

  Future<ImportPreview> previewImportFile(
    String filePath, {
    String? suggestedName,
  });
  Future<PortalLoginStep> previewPortalLogin({
    required String baseUrl,
    required String userName,
    required String password,
    String? profileId,
    String? server,
    String? routing,
  });
  Future<bool> discardPortalLogin(String candidateId);
  Future<bool> cleanupUnusedPortalLogins();
  Future<ImportPreview> previewPortalScope(String profileId, String? server);
  Future<ImportPreview> previewPortalRouting(
    String profileId, {
    String? routing,
  });
  Future<ImportPreview> previewImportUrl(
    String rawUrl, {
    required bool allowHttp,
    String? suggestedName,
  });
  Future<ImportPreview> refreshProfilePreview(
    String profileId, {
    required bool allowHttp,
  });
  Future<StageResult> stageRules(
    String previewId, {
    required String consentRawSha256,
    required bool consentHttpRules,
  });
  Future<ProfileSummary> commitProfile(
    String stagedId, {
    required String profileName,
    int? expectedRevision,
    required bool activate,
  });
  Future<ProfileSummary> savePreviewOnly(
    String previewId, {
    required String profileName,
  });
  Future<ProfileSummary> renameProfile(String profileId, String newName);
  Future<AppSnapshot> activateProfile(
    String profileId, {
    required bool disconnectIfConnected,
  });
  Future<ProfileSummary> rollbackProfile(
    String profileId, {
    int? expectedRevision,
    String? previousNode,
  });
  Future<AppSnapshot> deleteProfile(String profileId);

  Future<String> connect(String profileId, int expectedRevision);
  Future<AppSnapshot> selectNode({
    String? sessionId,
    required String groupTag,
    required String memberTag,
  });
  Future<AppSnapshot> setRoutingMode(LocalProxyRoutingMode mode);
  Future<AppSnapshot> setSystemProxy(bool enabled);
  Future<AppSnapshot> disconnect({String? sessionId});
  Future<AppSnapshot> cancelOperation(String operationId);
  Future<AppSnapshot> resyncSession();
  Future<AppSnapshot> recheckRecovery();

  Future<UserPreferences> updatePreferences(UserPreferences prefs);
  Future<AppSnapshot> clearLogs();
  Future<ClearAllDataResult> clearAllData({bool clearCore = false});
  Future<String> exportSanitizedLogs();

  Future<AppUpdateInfo> checkAppUpdate();
  Future<AppUpdateInfo> downloadAppUpdate();
  Future<String> launchAppUpdateInstaller();
  Future<String> openReleasePage();

  // Mobile-oriented live telemetry, Per-App Proxy, diagnostics, and system controls.
  Future<void> setAppForeground(bool foreground);
  Future<bool> resetNetworkConnections();
  Stream<List<LiveConnection>> watchLiveConnections();
  Future<List<LiveConnection>> getLiveConnections();
  Future<bool> closeLiveConnection(String id);
  Future<bool> closeAllLiveConnections();
  Future<InstalledAppsResult> listInstalledApps();
  Future<List<WindowsAppEntry>> listWindowsApps();
  Future<AppIconBytes?> getAppIcon(String packageName);
  Future<RouteDiagnosisResult> diagnoseRoute({
    String? domain,
    String? ip,
    String? packageName,
    String? wifiSsid,
    String? networkType,
    int? port,
  });
  Future<OutletIpInfo?> refreshOutletIp();
  Future<TrafficStatsSnapshot> getTrafficStats();
  Future<void> clearTrafficStats();
  Future<MobileSystemStatus> getMobileSystemStatus();
  Future<bool> setExcludeFromRecents(bool exclude);
  Future<bool> requestIgnoreBatteryOptimizations();
  Future<bool> openAppSettings();
}

/// Real Rust backend communicating via `flutter_rust_bridge` v2.
class RustClientBackend implements ClientBackend {
  @override
  Future<AppSnapshot> deactivateProfile(String id) => _call(
    () => rust_api.deactivateProfile(profileId: id),
    AppSnapshot.fromJson,
  );
  @override
  Future<String> portalHealth(String base) => _call(
    () => rust_api.portalHealth(baseUrl: base),
    (j) => j['health'] == true && j['ready'] == true
        ? '服务器在线，可正常登录和使用'
        : '服务器可访问，但部分状态检测未通过，可能暂时不稳定',
  );
  @override
  Future<DnsWhitelist> portalDnsWhitelist(String id, {DnsWhitelist? update}) =>
      _call(
        () => rust_api.portalDnsWhitelist(
          profileId: id,
          revision: update?.revision,
          domains: update?.domains ?? const [],
          ipCidrs: update?.ipCidrs ?? const [],
        ),
        DnsWhitelist.fromJson,
      );

  @override
  Future<void> portalProfile(String id, String display) => _call<void>(
    () => rust_api.portalProfile(profileId: id, displayName: display),
    (_) {},
  );
  @override
  Future<void> portalRotate(String id, String password) => _call<void>(
    () => rust_api.portalRotate(profileId: id, password: password),
    (_) {},
  );

  @override
  Stream<PortalActivity> portalActivity(String id) async* {
    await _ensureRustInit();
    try {
      yield* rust_api
          .portalActivity(profileId: id)
          .where((raw) => raw.isNotEmpty)
          .map(
            (raw) => PortalActivity.fromJson(
              jsonDecode(raw) as Map<String, dynamic>,
            ),
          );
    } catch (e) {
      throw ClientError.parseFromBridge(e);
    }
  }

  @override
  Future<void> portalPassword(String id, String old, String next) =>
      _call<void>(
        () => rust_api.portalPassword(
          profileId: id,
          oldPassword: old,
          newPassword: next,
        ),
        (_) {},
      );
  @override
  Future<Map<String, dynamic>> portalLink(
    String id,
    String operation,
    int days,
    int? maxAccess, {
    String? routing,
  }) => _call(
    () => rust_api.portalLink(
      profileId: id,
      operation: operation,
      days: days,
      maxAccess: maxAccess,
      routing: routing,
    ),
    (j) => j,
  );
  @override
  Future<Map<String, dynamic>> portalStatistics(String id, int days) => _call(
    () => rust_api.portalStatistics(profileId: id, days: days),
    (j) => j,
  );
  @override
  Future<List<NodeMeasurement>> probeNodes(
    String sessionId,
    List<String> members,
  ) => _call(
    () => rust_api.probeNodes(sessionId: sessionId, members: members),
    NodeMeasurement.parseBatch,
  );

  bool _initialized = false;

  Future<void> _ensureRustInit() async {
    if (_initialized) return;
    final lib = _resolveNativeLibrary();
    await ChengliuRustLib.init(externalLibrary: lib);
    _initialized = true;
  }

  ExternalLibrary? _resolveNativeLibrary() {
    if (!Platform.isWindows) return null;
    final exeDir = p.dirname(Platform.resolvedExecutable);
    final candidates = <String>[
      p.join(exeDir, 'chengliu_bridge.dll'),
      p.normalize(
        p.join(
          exeDir,
          '..',
          '..',
          '..',
          '..',
          '..',
          'target',
          'release',
          'chengliu_bridge.dll',
        ),
      ),
      p.normalize(
        p.join(
          exeDir,
          '..',
          '..',
          '..',
          '..',
          '..',
          'target',
          'debug',
          'chengliu_bridge.dll',
        ),
      ),
      p.normalize(
        p.join(
          Directory.current.path,
          '..',
          '..',
          'target',
          'release',
          'chengliu_bridge.dll',
        ),
      ),
      p.normalize(
        p.join(
          Directory.current.path,
          '..',
          '..',
          'target',
          'debug',
          'chengliu_bridge.dll',
        ),
      ),
    ];
    for (final path in candidates) {
      if (File(path).existsSync()) {
        return ExternalLibrary.open(path);
      }
    }
    return null;
  }

  Future<T> _call<T>(
    Future<String> Function() fn,
    T Function(Map<String, dynamic>) decode,
  ) async {
    await _ensureRustInit();
    try {
      final raw = await fn();
      return decode(jsonDecode(raw) as Map<String, dynamic>);
    } catch (e) {
      throw ClientError.parseFromBridge(e);
    }
  }

  @override
  Future<AppSnapshot> initApp({String? dataDir}) =>
      _call(() => rust_api.initApp(dataDir: dataDir), AppSnapshot.fromJson);

  @override
  Future<AppSnapshot> getSnapshot() =>
      _call(rust_api.getSnapshot, AppSnapshot.fromJson);

  @override
  Stream<Map<String, dynamic>> subscribeEvents() {
    return rust_api.subscribeEvents().map((raw) {
      return jsonDecode(raw) as Map<String, dynamic>;
    });
  }

  @override
  Future<CoreInfo> inspectCore() =>
      _call(rust_api.inspectCore, CoreInfo.fromJson);

  @override
  Future<CoreInfo> prepareCoreOnline() =>
      _call(rust_api.prepareCoreOnline, CoreInfo.fromJson);

  @override
  Future<CoreInfo> prepareCoreOffline(String zipPath) => _call(
    () => rust_api.prepareCoreOffline(zipPath: zipPath),
    CoreInfo.fromJson,
  );

  @override
  Future<ImportPreview> previewImportFile(
    String filePath, {
    String? suggestedName,
  }) => _call(
    () => rust_api.previewImportFile(
      filePath: filePath,
      suggestedName: suggestedName,
    ),
    ImportPreview.fromJson,
  );

  @override
  Future<String> portalInvitation(String baseUrl) => _call(
    () => rust_api.portalInvitation(baseUrl: baseUrl),
    (j) => j['invite'] as String,
  );

  @override
  Future<bool> portalRegister({
    required String baseUrl,
    required String userName,
    required String password,
    required String displayName,
    required String invite,
  }) => _call(
    () => rust_api.portalRegister(
      baseUrl: baseUrl,
      userName: userName,
      password: password,
      displayName: displayName,
      invite: invite,
    ),
    (j) => j['pending'] == true,
  );

  @override
  Future<bool> portalLogout(String profileId) => _call(
    () => rust_api.portalLogout(profileId: profileId),
    (j) => j['revoked'] as bool,
  );

  @override
  Future<List<PortalDevice>> portalDevices(String profileId) => _call(
    () => rust_api.portalDevices(profileId: profileId),
    (j) => (j['items'] as List)
        .map((item) => PortalDevice.fromJson(item as Map<String, dynamic>))
        .toList(),
  );

  @override
  Future<void> portalRevokeDevice(String profileId, String deviceId) =>
      _call<void>(
        () => rust_api.portalRevokeDevice(
          profileId: profileId,
          deviceId: deviceId,
        ),
        (_) {},
      );

  @override
  Future<PortalHistory> portalTraffic(String profileId, int days) => _call(
    () => rust_api.portalTraffic(profileId: profileId, days: days),
    (j) => PortalHistory.fromJson(j, days),
  );

  @override
  Future<PortalOverview> portalOverview(String profileId) => _call(
    () => rust_api.portalOverview(profileId: profileId),
    PortalOverview.fromJson,
  );

  @override
  Future<PortalAnnouncementList> portalPublicAnnouncements(String baseUrl) =>
      _call(
        () => rust_api.portalPublicAnnouncements(baseUrl: baseUrl),
        PortalAnnouncementList.fromJson,
      );

  @override
  Future<PortalAnnouncementList> portalAnnouncements(String profileId) => _call(
    () => rust_api.portalAnnouncements(profileId: profileId),
    PortalAnnouncementList.fromJson,
  );

  @override
  Future<int> portalMarkAnnouncementsRead(
    String profileId, {
    List<String> ids = const [],
    bool all = false,
  }) => _call(
    () => rust_api.portalMarkAnnouncementsRead(
      profileId: profileId,
      ids: ids,
      all: all,
    ),
    (j) => (j['unread_count'] as num?)?.toInt() ?? 0,
  );

  @override
  Future<PortalUpdate> syncPortalConfig(String profileId, int revision) =>
      _call(
        () => rust_api.syncPortalConfig(
          profileId: profileId,
          expectedRevision: BigInt.from(revision),
        ),
        (result) => PortalUpdate.values.byName(result['status'] as String),
      );

  @override
  Future<PortalLoginStep> previewPortalLogin({
    required String baseUrl,
    required String userName,
    required String password,
    String? profileId,
    String? server,
    String? routing,
  }) => _call(
    () => rust_api.previewPortalLogin(
      baseUrl: baseUrl,
      userName: userName,
      password: password,
      profileId: profileId,
      server: server,
      routing: routing,
    ),
    PortalLoginStep.fromJson,
  );

  @override
  Future<PortalLoginStep> resumePortalLogin(String waitingId, String? server) =>
      _call(
        () => rust_api.resumePortalLogin(waitingId: waitingId, server: server),
        PortalLoginStep.fromJson,
      );

  @override
  Future<PortalOverview> portalReadiness(String profileId) => _call(
    () => rust_api.portalReadiness(profileId: profileId),
    PortalOverview.fromJson,
  );

  @override
  Future<bool> discardPortalLogin(String candidateId) => _call(
    () => rust_api.discardPortalLogin(candidateId: candidateId),
    (json) => json['revoked'] == true,
  );

  @override
  Future<bool> cleanupUnusedPortalLogins() => _call(
    rust_api.cleanupUnusedPortalLogins,
    (json) => json['revoked'] == true,
  );

  @override
  Future<ImportPreview> previewPortalScope(String profileId, String? server) =>
      _call(
        () => rust_api.previewPortalScope(profileId: profileId, server: server),
        ImportPreview.fromJson,
      );

  @override
  Future<ImportPreview> previewPortalRouting(
    String profileId, {
    String? routing,
  }) => _call(
    () => rust_api.previewPortalRouting(profileId: profileId, routing: routing),
    ImportPreview.fromJson,
  );

  @override
  Future<ImportPreview> previewImportUrl(
    String rawUrl, {
    required bool allowHttp,
    String? suggestedName,
  }) => _call(
    () => rust_api.previewImportUrl(
      rawUrl: rawUrl,
      allowHttp: allowHttp,
      suggestedName: suggestedName,
    ),
    ImportPreview.fromJson,
  );

  @override
  Future<ImportPreview> refreshProfilePreview(
    String profileId, {
    required bool allowHttp,
  }) => _call(
    () => rust_api.refreshProfilePreview(
      profileId: profileId,
      allowHttp: allowHttp,
    ),
    ImportPreview.fromJson,
  );

  @override
  Future<StageResult> stageRules(
    String previewId, {
    required String consentRawSha256,
    required bool consentHttpRules,
  }) => _call(
    () => rust_api.stageRules(
      previewId: previewId,
      consentRawSha256: consentRawSha256,
      consentHttpRules: consentHttpRules,
    ),
    StageResult.fromJson,
  );

  @override
  Future<ProfileSummary> commitProfile(
    String stagedId, {
    required String profileName,
    int? expectedRevision,
    required bool activate,
  }) => _call(
    () => rust_api.commitProfile(
      stagedId: stagedId,
      profileName: profileName,
      expectedRevision: expectedRevision != null
          ? BigInt.from(expectedRevision)
          : null,
      activate: activate,
    ),
    ProfileSummary.fromJson,
  );

  @override
  Future<ProfileSummary> savePreviewOnly(
    String previewId, {
    required String profileName,
  }) => _call(
    () => rust_api.savePreviewOnly(
      previewId: previewId,
      profileName: profileName,
    ),
    ProfileSummary.fromJson,
  );

  @override
  Future<ProfileSummary> renameProfile(String profileId, String newName) =>
      _call(
        () => rust_api.renameProfile(profileId: profileId, newName: newName),
        ProfileSummary.fromJson,
      );

  @override
  Future<AppSnapshot> activateProfile(
    String profileId, {
    required bool disconnectIfConnected,
  }) => _call(
    () => rust_api.activateProfile(
      profileId: profileId,
      disconnectIfConnected: disconnectIfConnected,
    ),
    AppSnapshot.fromJson,
  );

  @override
  Future<ProfileSummary> rollbackProfile(
    String profileId, {
    int? expectedRevision,
    String? previousNode,
  }) => _call(
    () => rust_api.rollbackProfile(
      profileId: profileId,
      expectedRevision: expectedRevision == null
          ? null
          : BigInt.from(expectedRevision),
      previousNode: previousNode,
    ),
    ProfileSummary.fromJson,
  );

  @override
  Future<AppSnapshot> deleteProfile(String profileId) => _call(
    () => rust_api.deleteProfile(profileId: profileId),
    AppSnapshot.fromJson,
  );

  @override
  Future<String> connect(String profileId, int expectedRevision) async {
    await _ensureRustInit();
    try {
      return await rust_api.connect(
        profileId: profileId,
        expectedRevision: BigInt.from(expectedRevision),
      );
    } catch (e) {
      throw ClientError.parseFromBridge(e);
    }
  }

  @override
  Future<AppSnapshot> selectNode({
    String? sessionId,
    required String groupTag,
    required String memberTag,
  }) => _call(
    () => rust_api.selectNode(
      sessionId: sessionId,
      groupTag: groupTag,
      memberTag: memberTag,
    ),
    AppSnapshot.fromJson,
  );

  @override
  Future<AppSnapshot> setRoutingMode(LocalProxyRoutingMode mode) => _call(
    () => rust_api.setRoutingMode(mode: mode.wire),
    AppSnapshot.fromJson,
  );

  @override
  Future<AppSnapshot> setSystemProxy(bool enabled) => _call(
    () => rust_api.setSystemProxy(enabled: enabled),
    AppSnapshot.fromJson,
  );

  @override
  Future<AppSnapshot> disconnect({String? sessionId}) => _call(
    () => rust_api.disconnect(sessionId: sessionId),
    AppSnapshot.fromJson,
  );

  @override
  Future<AppSnapshot> cancelOperation(String operationId) => _call(
    () => rust_api.cancelOperation(operationId: operationId),
    AppSnapshot.fromJson,
  );

  @override
  Future<AppSnapshot> resyncSession() =>
      _call(rust_api.resyncSession, AppSnapshot.fromJson);

  @override
  Future<AppSnapshot> recheckRecovery() =>
      _call(rust_api.recheckRecovery, AppSnapshot.fromJson);

  @override
  Future<UserPreferences> updatePreferences(UserPreferences prefs) => _call(
    () => rust_api.updatePreferences(prefsJson: jsonEncode(prefs.toJson())),
    UserPreferences.fromJson,
  );

  @override
  Future<AppSnapshot> clearLogs() =>
      _call(rust_api.clearLogs, AppSnapshot.fromJson);

  @override
  Future<ClearAllDataResult> clearAllData({bool clearCore = false}) => _call(
    () => rust_api.clearAllData(clearCore: clearCore),
    ClearAllDataResult.fromJson,
  );

  @override
  Future<String> exportSanitizedLogs() async {
    await _ensureRustInit();
    try {
      return await rust_api.exportSanitizedLogs();
    } catch (e) {
      throw ClientError.parseFromBridge(e);
    }
  }

  @override
  Future<AppUpdateInfo> checkAppUpdate() =>
      _call(rust_api.checkAppUpdate, AppUpdateInfo.fromJson);

  @override
  Future<AppUpdateInfo> downloadAppUpdate() =>
      _call(rust_api.downloadAppUpdate, AppUpdateInfo.fromJson);

  @override
  Future<String> launchAppUpdateInstaller() => _call(
    rust_api.launchAppUpdateInstaller,
    (j) => (j['path'] as String?) ?? '',
  );

  @override
  Future<String> openReleasePage() =>
      _call(rust_api.openReleasePage, (j) => (j['url'] as String?) ?? '');

  @override
  Future<void> setAppForeground(bool foreground) async {}

  @override
  Future<bool> resetNetworkConnections() async => false;

  @override
  Stream<List<LiveConnection>> watchLiveConnections() => const Stream.empty();

  @override
  Future<List<LiveConnection>> getLiveConnections() async => const [];

  @override
  Future<bool> closeLiveConnection(String id) async => false;

  @override
  Future<bool> closeAllLiveConnections() async => false;

  @override
  Future<InstalledAppsResult> listInstalledApps() async =>
      const InstalledAppsResult(apps: [], permissionRestricted: false);

  @override
  Future<List<WindowsAppEntry>> listWindowsApps() async {
    await _ensureRustInit();
    try {
      final raw = await rust_api.listWindowsApps();
      final list = jsonDecode(raw) as List<dynamic>;
      return list
          .whereType<Map>()
          .map((e) => WindowsAppEntry.fromJson(Map<String, dynamic>.from(e)))
          .toList(growable: false);
    } catch (e) {
      throw ClientError.parseFromBridge(e);
    }
  }

  @override
  Future<AppIconBytes?> getAppIcon(String packageName) async => null;

  @override
  Future<RouteDiagnosisResult> diagnoseRoute({
    String? domain,
    String? ip,
    String? packageName,
    String? wifiSsid,
    String? networkType,
    int? port,
  }) async => const RouteDiagnosisResult(
    inputSummary: '',
    clashMode: 'rule',
    matchedRule: '当前平台暂不支持',
    matchedDetail: '路由诊断仅在移动端提供',
    outbound: '—',
    isFinalFallback: true,
  );

  @override
  Future<OutletIpInfo?> refreshOutletIp() async => null;

  @override
  Future<TrafficStatsSnapshot> getTrafficStats() async =>
      const TrafficStatsSnapshot(enabled: false);

  @override
  Future<void> clearTrafficStats() async {}

  @override
  Future<MobileSystemStatus> getMobileSystemStatus() async =>
      const MobileSystemStatus();

  @override
  Future<bool> setExcludeFromRecents(bool exclude) async => false;

  @override
  Future<bool> requestIgnoreBatteryOptimizations() async => false;

  @override
  Future<bool> openAppSettings() async => false;
}
