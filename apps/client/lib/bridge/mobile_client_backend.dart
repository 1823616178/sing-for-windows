import '../models/client_models.dart';
import '../models/portal.dart';
import 'android_vpn_bridge.dart';
import 'client_backend.dart';

/// Platform-safe backend for generated Android/macOS shells.
///
/// The Windows backend owns the helper process, Wintun adapter and DPAPI
/// storage. No inherited Rust method is allowed to reach those Windows APIs
/// from a mobile or macOS shell. Android's native libbox service is exposed
/// separately through [AndroidVpnBridge] until mobile profile storage is
/// connected to it.
class MobileClientBackend extends RustClientBackend {
  MobileClientBackend({
    required this.platformLabel,
    AndroidVpnBridge? vpnBridge,
  }) : vpnBridge = vpnBridge ?? AndroidVpnBridge();

  final String platformLabel;
  final AndroidVpnBridge vpnBridge;
  late AppSnapshot _snapshot = AppSnapshot.mobileUnavailable(
    platformLabel: platformLabel,
  );

  ClientError _unsupportedError() => ClientError(
    code: 'unsupported_platform',
    stage: 'launch',
    retryable: false,
    userMessage: '$platformLabel 版本的代理内核和 VPN 服务尚未接入，当前可使用界面预览。',
  );

  Future<T> _unsupported<T>() async => throw _unsupportedError();

  @override
  Future<AppSnapshot> initApp({String? dataDir}) async => _snapshot;

  @override
  Future<AppSnapshot> getSnapshot() async => _snapshot;

  @override
  Stream<Map<String, dynamic>> subscribeEvents() => const Stream.empty();

  @override
  Future<UserPreferences> updatePreferences(UserPreferences prefs) async {
    _snapshot = _snapshot.copyWith(preferences: prefs);
    return prefs;
  }

  @override
  Future<AppSnapshot> setSystemProxy(bool enabled) async => _snapshot;

  @override
  Future<AppSnapshot> deactivateProfile(String id) async => _snapshot;

  @override
  Future<DnsWhitelist> portalDnsWhitelist(String id, {DnsWhitelist? update}) =>
      _unsupported();

  @override
  Stream<PortalActivity> portalActivity(String id) => const Stream.empty();

  @override
  Future<Map<String, dynamic>> portalLink(
    String id,
    String operation,
    int days,
    int? maxAccess, {
    String? routing,
  }) => _unsupported();

  @override
  Future<Map<String, dynamic>> portalStatistics(String id, int days) =>
      _unsupported();

  @override
  Future<List<NodeMeasurement>> probeNodes(
    String sessionId,
    List<String> members,
  ) => _unsupported();

  @override
  Future<String> portalInvitation(String baseUrl) => _unsupported();

  @override
  Future<bool> portalLogout(String profileId) => _unsupported();

  @override
  Future<List<PortalDevice>> portalDevices(String profileId) => _unsupported();

  @override
  Future<void> portalRevokeDevice(String profileId, String deviceId) =>
      _unsupported();

  @override
  Future<PortalHistory> portalTraffic(String profileId, int days) =>
      _unsupported();

  @override
  Future<PortalOverview> portalOverview(String profileId) => _unsupported();

  @override
  Future<PortalAnnouncementList> portalPublicAnnouncements(String baseUrl) =>
      _unsupported();

  @override
  Future<PortalAnnouncementList> portalAnnouncements(String profileId) =>
      _unsupported();

  @override
  Future<int> portalMarkAnnouncementsRead(
    String profileId, {
    List<String> ids = const [],
    bool all = false,
  }) => _unsupported();

  @override
  Future<PortalLoginStep> resumePortalLogin(String waitingId, String? server) =>
      _unsupported();

  @override
  Future<PortalUpdate> syncPortalConfig(String profileId, int revision) =>
      _unsupported();

  @override
  Future<PortalOverview> portalReadiness(String profileId) => _unsupported();

  @override
  Future<String> connect(String profileId, int expectedRevision) async {
    if (!vpnBridge.isSupported) return _unsupported();
    var status = await vpnBridge.status();
    if (!status.runtimeAvailable && !status.coreAvailable) {
      throw ClientError(
        code: 'core_unavailable',
        stage: 'launch',
        retryable: false,
        userMessage: 'Android 代理核心尚未随应用打包，当前仅提供界面预览。',
      );
    }
    if (!status.vpnPermission) {
      final granted = await vpnBridge.requestPermission();
      if (!granted) {
        throw ClientError(
          code: 'vpn_permission_required',
          stage: 'launch',
          retryable: true,
          userMessage: '未授权 Android VPN，本次连接未启动。再次点击连接即可重试。',
        );
      }
      // VpnService.prepare() is the source of truth after the system dialog.
      // Refresh it so a first-click grant is reflected immediately, while a
      // cancellation leaves the next click able to request permission again.
      status = await vpnBridge.status();
      if (!status.vpnPermission) {
        throw ClientError(
          code: 'vpn_permission_required',
          stage: 'launch',
          retryable: true,
          userMessage: '未完成 Android VPN 授权。再次点击连接即可重试。',
        );
      }
    }
    if (!status.runtimeAvailable && !status.coreAvailable) {
      throw ClientError(
        code: 'core_unavailable',
        stage: 'launch',
        retryable: false,
        userMessage: 'Android 代理核心尚未随应用打包，当前仅提供界面预览。',
      );
    }
    throw ClientError(
      code: 'vpn_bridge_unavailable',
      stage: 'launch',
      retryable: false,
      userMessage: 'Android TUN 核心桥接尚未接入，未启动不完整的 VPN 隧道。',
    );
  }

  @override
  Future<AppSnapshot> setRoutingMode(LocalProxyRoutingMode mode) async =>
      _snapshot;

  @override
  Future<AppSnapshot> disconnect({String? sessionId}) async {
    if (vpnBridge.isSupported) await vpnBridge.stop();
    return _snapshot;
  }

  @override
  Future<AppSnapshot> cancelOperation(String operationId) async => _snapshot;

  @override
  Future<AppSnapshot> resyncSession() async => _snapshot;

  @override
  Future<AppSnapshot> recheckRecovery() async => _snapshot;

  @override
  Future<CoreInfo> prepareCoreOnline() => _unsupported();

  @override
  Future<CoreInfo> prepareCoreOffline(String zipPath) => _unsupported();

  @override
  Future<CoreInfo> inspectCore() async => _snapshot.core;

  @override
  Future<AppUpdateInfo> checkAppUpdate() async => _snapshot.appUpdate;

  @override
  Future<String> exportSanitizedLogs() async => '';

  @override
  Future<void> portalPassword(String id, String old, String next) =>
      _unsupported();

  @override
  Future<void> portalProfile(String id, String display) => _unsupported();

  @override
  Future<void> portalRotate(String id, String password) => _unsupported();

  @override
  Future<String> portalHealth(String base) => _unsupported();

  @override
  Future<bool> portalRegister({
    required String baseUrl,
    required String userName,
    required String password,
    required String displayName,
    required String invite,
  }) => _unsupported();

  @override
  Future<PortalLoginStep> previewPortalLogin({
    required String baseUrl,
    required String userName,
    required String password,
    String? profileId,
    String? server,
    String? routing,
  }) => _unsupported();

  @override
  Future<ImportPreview> previewImportFile(
    String filePath, {
    String? suggestedName,
  }) => _unsupported();

  @override
  Future<ImportPreview> previewImportUrl(
    String rawUrl, {
    required bool allowHttp,
    String? suggestedName,
  }) => _unsupported();

  @override
  Future<ImportPreview> refreshProfilePreview(
    String profileId, {
    required bool allowHttp,
  }) => _unsupported();

  @override
  Future<ImportPreview> previewPortalScope(String profileId, String? server) =>
      _unsupported();

  @override
  Future<ImportPreview> previewPortalRouting(
    String profileId, {
    String? routing,
  }) => _unsupported();

  @override
  Future<StageResult> stageRules(
    String previewId, {
    required String consentRawSha256,
    required bool consentHttpRules,
  }) => _unsupported();

  @override
  Future<ProfileSummary> commitProfile(
    String stagedId, {
    required String profileName,
    int? expectedRevision,
    required bool activate,
  }) => _unsupported();

  @override
  Future<ProfileSummary> savePreviewOnly(
    String previewId, {
    required String profileName,
  }) => _unsupported();

  @override
  Future<bool> discardPortalLogin(String candidateId) => _unsupported();

  @override
  Future<bool> cleanupUnusedPortalLogins() => _unsupported();

  @override
  Future<ProfileSummary> renameProfile(String profileId, String newName) =>
      _unsupported();

  @override
  Future<AppSnapshot> activateProfile(
    String profileId, {
    required bool disconnectIfConnected,
  }) => _unsupported();

  @override
  Future<ProfileSummary> rollbackProfile(
    String profileId, {
    int? expectedRevision,
    String? previousNode,
  }) => _unsupported();

  @override
  Future<AppSnapshot> deleteProfile(String profileId) => _unsupported();

  @override
  Future<AppSnapshot> selectNode({
    String? sessionId,
    required String groupTag,
    required String memberTag,
  }) => _unsupported();

  @override
  Future<AppSnapshot> clearLogs() async => _snapshot;

  @override
  Future<ClearAllDataResult> clearAllData({bool clearCore = false}) =>
      _unsupported();

  @override
  Future<AppUpdateInfo> downloadAppUpdate() => _unsupported();

  @override
  Future<String> launchAppUpdateInstaller() => _unsupported();

  @override
  Future<String> openReleasePage() => _unsupported();
}
