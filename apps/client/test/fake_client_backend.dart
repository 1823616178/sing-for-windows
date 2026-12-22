import 'dart:async';
import 'package:chengliu/bridge/client_backend.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/models/portal.dart';

/// Pure-Dart in-memory fake backend for Flutter widget tests (05-delivery.md).
class FakeClientBackend implements ClientBackend {
  @override
  Future<AppSnapshot> deactivateProfile(String id) async => _snapshot;
  @override
  Future<String> portalHealth(String base) async => '服务器在线，可正常登录和使用';
  String? nickname;
  bool changed = false;
  bool linked = false;
  String? lastLinkRouting;
  String? serverRouting = 'cn';
  String? selectedRouting;
  bool rulesReady = true;
  String? pendingRouting;
  final whitelists = <String, DnsWhitelist>{};

  @override
  Future<DnsWhitelist> portalDnsWhitelist(String id, {DnsWhitelist? update}) async {
    final current = whitelists[id] ?? const DnsWhitelist(
      revision: '0', domains: [], ipCidrs: [],
    );
    if (update == null) return current;
    if (current.revision != update.revision) {
      throw const ClientError(
        code: 'revision_conflict', stage: 'import', retryable: false,
        userMessage: '其他设备已修改白名单，请重新读取后再保存',
      );
    }
    return whitelists[id] = DnsWhitelist(
      revision: (int.parse(current.revision) + 1).toString(),
      domains: update.domains, ipCidrs: update.ipCidrs,
    );
  }

  @override
  Future<void> portalProfile(String id, String display) async {
    nickname = display;
  }

  @override
  Future<void> portalPassword(String id, String old, String next) async {
    changed = true;
    _signOut(id);
  }

  @override
  Future<Map<String, dynamic>> portalLink(
    String id,
    String operation,
    int days,
    int? maxAccess, {
    String? routing,
  }) async {
    if (operation == 'create') {
      linked = true;
      lastLinkRouting = routing;
    }
    if (operation == 'revoke') linked = false;
    return {'active': linked, 'access_count': 0};
  }

  @override
  Future<Map<String, dynamic>> portalStatistics(String id, int days) async => {
    'source': 'statistics',
    'previous': {'total': '2048'},
    'delayed': true,
    'current': {'up': '1024', 'down': '2048', 'conns': '23'},
  };

  FakeClientBackend({AppSnapshot? initial})
    : _snapshot = initial ?? createSampleConnectedSnapshot();

  AppSnapshot _snapshot;
  late int _seq = _snapshot.seq;

  static AppSnapshot createSampleConnectedSnapshot({
    bool portal = false,
    ConnectionPhase phase = ConnectionPhase.connected,
    PlatformCapabilities capabilities = const PlatformCapabilities(),
    UserPreferences preferences = const UserPreferences(),
  }) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final effectiveMode = capabilities.supportsLocalProxy
        ? preferences.proxyMode
        : ProxyMode.tun;
    final isConnected = phase == ConnectionPhase.connected;
    final nodes = [
      NodeSummary(
        tag: '香港 01',
        protocol: 'TUIC',
        transportSummary: 'TUIC · TLS',
        isDefault: true,
        isSelected: true,
        isActive: phase == ConnectionPhase.connected,
      ),
      const NodeSummary(
        tag: '香港 02',
        protocol: 'VLESS',
        transportSummary: 'VLESS · WS + TLS',
        isDefault: false,
        isSelected: false,
        isActive: false,
      ),
      const NodeSummary(
        tag: '香港 03',
        protocol: 'TUIC',
        transportSummary: 'TUIC · TLS',
        isDefault: false,
        isSelected: false,
        isActive: false,
      ),
      const NodeSummary(
        tag: '香港 04',
        protocol: 'VLESS',
        transportSummary: 'VLESS · WS + TLS',
        isDefault: false,
        isSelected: false,
        isActive: false,
      ),
    ];

    final rules = List.generate(
      12,
      (i) => RuleSourceSummary(
        tag: 'r${(i + 1).toString().padLeft(2, '0')}',
        format: 'binary',
        isRemote: true,
        isHttp: true,
        host: 'rules.example.invalid',
        urlRedacted: 'http://rules.example.invalid/...',
        httpClient: 'rules',
        canStageEquivalently: true,
        sha256: 'abc$i',
        sizeBytes: 4096,
        status: 'staged',
      ),
    );

    final profile = ProfileSummary(
      id: 'prf-daily',
      name: '日常分流',
      sourceKind: portal ? 'sbm_portal' : 'remote_url',
      sourceHost: 'config.example.invalid',
      sourceIsHttp: !portal,
      revision: 3,
      lastGoodRevision: 2,
      hasRollback: true,
      isActive: true,
      rawSha256: 'deadbeef',
      rulesReady: true,
      checkPassed: true,
      canActivate: true,
      hasHttpRules: true,
      nodeCount: 4,
      ruleSetCount: 12,
      routeRuleCount: 7,
      dnsServerCount: 3,
      httpClientCount: 2,
      tunInterfaceName: 'DesignDemo',
      autoRoute: true,
      strictRoute: false,
      selectorTag: 'pick',
      interruptExistConnections: true,
      defaultNode: '香港 01',
      preferredNode: '香港 01',
      nodes: nodes,
      ruleSources: rules,
      strippedFields: const [
        'inbounds[0].iproute2_table_index',
        'inbounds[0].iproute2_rule_index',
        'inbounds[0].auto_redirect',
      ],
      warnings: const [],
      blockingIssues: const [],
      updatedAtMs: now,
    );

    return AppSnapshot(
      seq: 10,
      operationId: phase.isBusyStarting ? 'op-starting' : null,
      sessionId: phase == ConnectionPhase.connected ? 'ses-demo' : null,
      activeIpRouting: isConnected ? preferences.ipRouting : null,
      activeAppRouting: isConnected ? preferences.appRouting : null,
      phase: phase,
      reachability: ReachabilityState.unchecked,
      core: const CoreInfo(
        targetVersion: '1.14.9',
        targetArch: 'windows/amd64',
        installed: true,
        verified: true,
        installedVersion: '1.14.9',
        installedArch: 'windows/amd64',
        exeSha256:
            '3b05bed4dcbfcaf2cea3de786486d8bcc0354582b104a31db67c3a7c27ff9b2c',
        zipSha256:
            '51fe912f6b357aca1863a747e9e521603c922fdc1557eecbef5f1271186c76f1',
        sourceUrl:
            'https://github.com/SagerNet/sing-box/releases/download/v1.14.9/sing-box-1.14.9-windows-amd64.zip',
        downloadSizeBytes: 33253213,
        buildTags: ['with_quic', 'with_clash_api'],
      ),
      activeProfileId: 'prf-daily',
      portalProfileId: portal ? profile.id : null,
      profiles: [profile],
      activeGroup: 'pick',
      activeNode: isConnected ? '香港 01' : null,
      preferredNode: '香港 01',
      activeProxyMode: isConnected ? effectiveMode : null,
      activeRoutingMode:
          isConnected &&
              (effectiveMode == ProxyMode.localProxy ||
                  !capabilities.supportsLocalProxy)
          ? preferences.localProxyRoutingMode
          : null,
      activeLocalProxyPort: isConnected && effectiveMode == ProxyMode.localProxy
          ? preferences.localProxyPort
          : null,
      activeMobileSettings: isConnected && !capabilities.supportsLocalProxy
          ? preferences.mobile
          : null,
      systemProxyActive:
          isConnected &&
          effectiveMode == ProxyMode.localProxy &&
          preferences.autoSetSystemProxy,
      controlApiHealthy: isConnected,
      connectedSinceMs: phase == ConnectionPhase.connected
          ? now - 3742000
          : null,
      elapsedSecs: phase == ConnectionPhase.connected ? 3742 : 0,
      downloadBps: phase == ConnectionPhase.connected ? 3879731 : null,
      uploadBps: phase == ConnectionPhase.connected ? 367001 : null,
      downlinkTotal:
          isConnected && !capabilities.supportsLocalProxy ? 52428800 : null,
      uplinkTotal:
          isConnected && !capabilities.supportsLocalProxy ? 8388608 : null,
      proxyDownlinkTotal:
          isConnected && !capabilities.supportsLocalProxy ? 36700160 : null,
      proxyUplinkTotal:
          isConnected && !capabilities.supportsLocalProxy ? 5242880 : null,
      connectionsIn: isConnected && !capabilities.supportsLocalProxy ? 14 : null,
      connectionsOut:
          isConnected && !capabilities.supportsLocalProxy ? 12 : null,
      memoryBytes:
          isConnected && !capabilities.supportsLocalProxy ? 28311552 : null,
      goroutines: isConnected && !capabilities.supportsLocalProxy ? 64 : null,
      trafficHistory: phase == ConnectionPhase.connected
          ? List.generate(
              30,
              (i) => TrafficPoint(
                timestampMs: now - (30 - i) * 1000,
                downloadBps: (2500000 + (i % 7) * 850000),
                uploadBps: (300000 + (i % 5) * 180000),
              ),
            )
          : const [],
      logs: [
        LogEntry(
          seq: 4,
          timestampMs: now,
          level: LogLevel.info,
          message: '本机隧道已就绪，控制接口响应正常',
        ),
        LogEntry(
          seq: 3,
          timestampMs: now - 1000,
          level: LogLevel.info,
          message: '已加载 12 个规则集快照',
        ),
        LogEntry(
          seq: 2,
          timestampMs: now - 2000,
          level: LogLevel.info,
          message: '运行配置已通过检查',
        ),
        LogEntry(
          seq: 1,
          timestampMs: now - 16000,
          level: LogLevel.warn,
          message: '规则来源含 HTTP，已确认本次快照',
        ),
      ],
      recoveryItems: const [],
      preferences: preferences,
      capabilities: capabilities,
    );
  }

  @override
  Future<AppSnapshot> initApp({String? dataDir}) async => _snapshot;

  @override
  Future<AppSnapshot> getSnapshot() async => _snapshot;

  @override
  Stream<Map<String, dynamic>> subscribeEvents() =>
      StreamController<Map<String, dynamic>>().stream;

  @override
  Future<CoreInfo> inspectCore() async => _snapshot.core;

  @override
  Future<CoreInfo> prepareCoreOnline() async {
    _snapshot = AppSnapshot(
      seq: ++_seq,
      phase: _snapshot.profiles.isEmpty
          ? ConnectionPhase.missingProfile
          : ConnectionPhase.disconnected,
      reachability: _snapshot.reachability,
      core: CoreInfo(
        targetVersion: _snapshot.core.targetVersion,
        targetArch: _snapshot.core.targetArch,
        installed: true,
        verified: true,
        installedVersion: _snapshot.core.targetVersion,
        installedArch: _snapshot.core.targetArch,
        exeSha256: _snapshot.core.exeSha256,
        zipSha256: _snapshot.core.zipSha256,
        sourceUrl: _snapshot.core.sourceUrl,
        downloadSizeBytes: _snapshot.core.downloadSizeBytes,
        buildTags: const ['with_quic', 'with_clash_api'],
      ),
      activeProfileId: _snapshot.activeProfileId,
      portalProfileId: _snapshot.portalProfileId,
      profiles: _snapshot.profiles,
      controlApiHealthy: false,
      elapsedSecs: 0,
      trafficHistory: const [],
      logs: _snapshot.logs,
      recoveryItems: _snapshot.recoveryItems,
      preferences: _snapshot.preferences,
      capabilities: _snapshot.capabilities,
    );
    return _snapshot.core;
  }

  @override
  Future<CoreInfo> prepareCoreOffline(String zipPath) => prepareCoreOnline();

  @override
  Future<ImportPreview> previewImportFile(
    String filePath, {
    String? suggestedName,
  }) async {
    final base = createSampleConnectedSnapshot().profiles.first;
    return ImportPreview(
      previewId: 'prv-test',
      suggestedName: suggestedName ?? '备用分流',
      sourceKind: 'local_file',
      sourceIsHttp: false,
      rawSha256: 'sha-test',
      summary: base,
      risks: const [],
      canStageRules: true,
    );
  }

  int probeCount = 0;
  int connectCount = 0;
  Map<String, int> delays = {'香港 01': 120, '香港 02': 50};
  Map<String, String> countries = {};
  @override
  Future<List<NodeMeasurement>> probeNodes(
    String sessionId,
    List<String> members,
  ) async {
    probeCount++;
    return [
      for (final member in members)
        NodeMeasurement(delays[member], countryCode: countries[member]),
    ];
  }

  bool loggedOut = false;
  bool revoked = false;
  String? invitation;
  int invitationRequests = 0;
  String? invitationBaseUrl;

  @override
  Future<String> portalInvitation(String baseUrl) async {
    invitationRequests++;
    invitationBaseUrl = baseUrl;
    return 'test-code-$invitationRequests';
  }

  int historyDays = 0;
  @override
  Future<bool> portalRegister({
    required String baseUrl,
    required String userName,
    required String password,
    required String displayName,
    required String invite,
  }) async {
    lastRegisterBaseUrl = baseUrl;
    invitation = invite;
    return true;
  }

  @override
  Future<bool> portalLogout(String profileId) async {
    loggedOut = true;
    _signOut(profileId);
    return true;
  }

  void _signOut(String profileId) {
    _snapshot = AppSnapshot(
      seq: ++_seq,
      phase: ConnectionPhase.missingProfile,
      reachability: _snapshot.reachability,
      core: _snapshot.core,
      profiles: _snapshot.profiles.where((p) => p.id != profileId).toList(),
      controlApiHealthy: false,
      elapsedSecs: 0,
      trafficHistory: const [],
      logs: const [],
      recoveryItems: const [],
      preferences: _snapshot.preferences,
      capabilities: _snapshot.capabilities,
    );
  }

  @override
  Future<List<PortalDevice>> portalDevices(String profileId) async => [
    PortalDevice.fromJson({
      'id': 'home',
      'name': 'Windows PC',
      'current': true,
      'last': 1700000000,
      'expires': 1900000000,
    }),
    if (!revoked)
      PortalDevice.fromJson({
        'id': 'other',
        'name': '测试浏览器',
        'current': false,
        'last': 1700000000,
        'expires': 1900000000,
      }),
  ];
  @override
  Future<void> portalRevokeDevice(String profileId, String deviceId) async {
    revoked = deviceId == 'other';
  }

  @override
  Future<PortalHistory> portalTraffic(String profileId, int days) async {
    historyDays = days;
    return PortalHistory.fromJson({
      'effective_from': 1700000000 - days * 86400,
      'effective_to': 1700000000,
      'summary': {'up': '1024', 'down': '3072'},
      'points': [
        {'t': 1699999000, 'up': '1024', 'down': '3072'},
      ],
      'by_server': [
        {'server_name': '测试服务器', 'up': '1024', 'down': '3072'},
      ],
    }, days);
  }

  int syncCount = 0;
  bool sessionExpired = false;

  @override
  Future<PortalOverview> portalOverview(String profileId) async {
    if (sessionExpired) {
      throw const ClientError(
        code: 'portal_session_expired',
        stage: 'import',
        userMessage: '登录已过期，请重新登录',
        retryable: false,
      );
    }
    return PortalOverview.fromJson({
      'routing': selectedRouting,
      'rules_manifest': rulesReady
          ? {
              'success_ts': 1797300000,
              'files': [
                {
                  'tag': 'geosite-cn',
                  'path': '/api/v1/rules/geosite-cn.srs',
                  'sha256': 'a1b2c3d4e5f60708',
                  'bytes': 102400,
                  'updated_ts': 1797300000,
                },
                {
                  'tag': 'geoip-cn',
                  'path': '/api/v1/rules/geoip-cn.srs',
                  'sha256': '1122334455667788',
                  'bytes': 65536,
                  'updated_ts': 1797300000,
                },
                {
                  'tag': 'ads',
                  'path': '/api/v1/rules/ads.srs',
                  'sha256': '99aabbccddeeff00',
                  'bytes': 204800,
                  'updated_ts': 1797300000,
                },
              ],
            }
          : null,
      'account': {
        'user_name': 'alice',
        'display_name': nickname ?? '测试用户',
        'announcement': '今晚维护窗口',
        'groups': ['研发组'],
        'routing': serverRouting,
        'rules_ready': rulesReady,
        'routing_revision': 'rev-cn-1',
        'limit_bytes': '10737418240',
        'used_bytes': '2147483648',
        'remaining_bytes': '8589934592',
        'expires_ts': null,
        'period_end_ts': 1900000000,
        'recommended_server': 'hk',
      },
      'nodes': [
        {
          'server_id': 'hk',
          'server_name': '香港中心',
          'inbound_tag': 'HK-1',
          'outbound_tag': '香港 02',
          'protocol': 'vless',
          'status': 'applied',
          'enabled': true,
        },
        {
          'server_id': 'ty',
          'server_name': '东京中心',
          'inbound_tag': 'TY-2',
          'protocol': 'tuic',
          'status': 'stale',
          'enabled': true,
        },
      ],
    });
  }

  List<PortalAnnouncement> publicAnnouncements = [];
  List<PortalAnnouncement>? announcements;
  bool announcementsSupported = false;
  int publicAnnouncementCalls = 0;
  final List<({List<String> ids, bool all})> markedAnnouncementReads = [];

  @override
  Future<PortalAnnouncementList> portalPublicAnnouncements(
    String baseUrl,
  ) async {
    publicAnnouncementCalls++;
    return PortalAnnouncementList(
      items: List.unmodifiable(publicAnnouncements),
      unreadCount: 0,
      supported: publicAnnouncements.isNotEmpty || announcementsSupported,
    );
  }

  @override
  Future<PortalAnnouncementList> portalAnnouncements(String profileId) async {
    final list = announcements;
    if (list == null) {
      return PortalAnnouncementList(
        items: const [],
        unreadCount: 0,
        supported: announcementsSupported,
      );
    }
    return PortalAnnouncementList(
      items: List.unmodifiable(list),
      unreadCount: list.where((item) => !item.read).length,
      supported: true,
    );
  }

  @override
  Future<int> portalMarkAnnouncementsRead(
    String profileId, {
    List<String> ids = const [],
    bool all = false,
  }) async {
    markedAnnouncementReads.add((ids: List.of(ids), all: all));
    final list = announcements;
    if (list == null) return 0;
    final idSet = ids.toSet();
    final now = DateTime.now();
    announcements = list
        .map(
          (item) => all || idSet.contains(item.id)
              ? item.copyWith(read: true, readAt: item.readAt ?? now)
              : item,
        )
        .toList();
    return announcements!.where((item) => !item.read).length;
  }

  @override
  Future<PortalUpdate> syncPortalConfig(String profileId, int revision) async {
    syncCount++;
    return PortalUpdate.review;
  }

  int loginCount = 0;
  String? lastLoginBaseUrl;
  String? lastRegisterBaseUrl;
  String? loginRouting;
  int rotations = 0;
  @override
  Future<void> portalRotate(String id, String password) async {
    rotations++;
  }

  @override
  Stream<PortalActivity> portalActivity(String id) => Stream.value(
    PortalActivity.fromJson({
      'live': false,
      'items': [
        {'ts': 1700000000, 'action': 'provision_rotate'},
      ],
    }),
  );

  int stageCount = 0;
  int commitCount = 0;
  Object? failStageRules;
  bool _pendingPortalLogin = false;

  @override
  Future<PortalLoginStep> previewPortalLogin({
    required String baseUrl,
    required String userName,
    required String password,
    String? profileId,
    String? server,
    String? routing,
  }) async {
    loginCount++;
    lastLoginBaseUrl = baseUrl;
    loginRouting = routing;
    if ((baseUrl != defaultPortalBaseUrl &&
            baseUrl != 'https://panel.example.test' &&
            baseUrl != 'http://panel.example.test') ||
        userName != 'alice' ||
        password != ' test ') {
      throw const ClientError(
        code: 'validation_failed',
        stage: 'import',
        retryable: true,
        userMessage: '用户名或密码错误',
      );
    }
    _pendingPortalLogin = true;
    final summary = createSampleConnectedSnapshot().profiles.first;
    return ImportPreview(
      previewId: 'prv-sbm',
      suggestedName: '澄流账号 · alice',
      sourceKind: 'sbm_portal',
      sourceIsHttp: baseUrl.startsWith('http://'),
      rawSha256: 'sha-test',
      summary: summary,
      risks: const [],
      canStageRules: true,
    );
  }

  String? discardedLogin;
  String? requestedServer;

  @override
  Future<PortalLoginStep> resumePortalLogin(String waitingId, String? server) =>
      throw UnimplementedError();

  @override
  Future<PortalOverview> portalReadiness(String profileId) =>
      portalOverview(profileId);

  @override
  Future<bool> discardPortalLogin(String candidateId) async {
    discardedLogin = candidateId;
    return true;
  }

  @override
  Future<bool> cleanupUnusedPortalLogins() async => true;

  @override
  Future<ImportPreview> previewPortalScope(String profileId, String? server) {
    requestedServer = server;
    return previewPortalRouting(profileId);
  }

  @override
  Future<ImportPreview> previewPortalRouting(
    String profileId, {
    String? routing,
  }) async {
    if (routing == 'cn' && !rulesReady) {
      throw const ClientError(
        code: 'validation_failed',
        stage: 'import',
        retryable: false,
        userMessage: '服务器分流规则尚未准备好，请联系管理员更新，或先切换为「全局代理」',
      );
    }
    pendingRouting = routing;
    final p = _snapshot.profiles.firstWhere(
      (x) => x.id == profileId,
      orElse: () => createSampleConnectedSnapshot(portal: true).profiles.first,
    );
    return ImportPreview(
      previewId: 'prv-routing',
      suggestedName: p.name,
      sourceKind: 'sbm_portal',
      sourceIsHttp: p.sourceIsHttp,
      rawSha256: 'sha-routing',
      summary: p,
      risks: const [],
      canStageRules: true,
    );
  }

  @override
  Future<ImportPreview> previewImportUrl(
    String rawUrl, {
    required bool allowHttp,
    String? suggestedName,
  }) async {
    return previewImportFile(rawUrl, suggestedName: suggestedName ?? '远程配置');
  }

  @override
  Future<ImportPreview> refreshProfilePreview(
    String profileId, {
    required bool allowHttp,
  }) => previewImportFile(profileId, suggestedName: '日常分流');

  @override
  Future<StageResult> stageRules(
    String previewId, {
    required String consentRawSha256,
    required bool consentHttpRules,
  }) async {
    stageCount++;
    if (failStageRules != null) throw failStageRules!;
    return StageResult(
      stagedId: 'stg-test',
      previewId: previewId,
      rawSha256: consentRawSha256,
      stagedCount: 12,
      totalCount: 12,
      changedRules: const [],
      kernelCheckPassed: true,
      kernelCheckMessage: '内核 check 已通过',
      diffSummary: const ['全部规则集摘要与当前版本一致'],
    );
  }

  @override
  Future<ProfileSummary> commitProfile(
    String stagedId, {
    required String profileName,
    int? expectedRevision,
    required bool activate,
  }) async {
    commitCount++;
    final fromPortalLogin = _pendingPortalLogin;
    _pendingPortalLogin = false;
    if (expectedRevision != null) {
      selectedRouting = pendingRouting;
    }
    final p = createSampleConnectedSnapshot().profiles.first;
    final added = ProfileSummary(
      id: 'prf-${++_seq}',
      name: profileName,
      sourceKind: fromPortalLogin ? 'sbm_portal' : p.sourceKind,
      sourceHost: p.sourceHost,
      sourceIsHttp: p.sourceIsHttp,
      revision: 1,
      hasRollback: false,
      isActive: activate,
      rawSha256: p.rawSha256,
      rulesReady: true,
      checkPassed: true,
      canActivate: true,
      hasHttpRules: p.hasHttpRules,
      nodeCount: p.nodeCount,
      ruleSetCount: p.ruleSetCount,
      routeRuleCount: p.routeRuleCount,
      dnsServerCount: p.dnsServerCount,
      httpClientCount: p.httpClientCount,
      tunInterfaceName: p.tunInterfaceName,
      autoRoute: p.autoRoute,
      strictRoute: p.strictRoute,
      selectorTag: p.selectorTag,
      interruptExistConnections: p.interruptExistConnections,
      defaultNode: p.defaultNode,
      preferredNode: p.preferredNode,
      nodes: p.nodes,
      ruleSources: p.ruleSources,
      strippedFields: p.strippedFields,
      warnings: p.warnings,
      blockingIssues: const [],
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    _snapshot = AppSnapshot(
      seq: ++_seq,
      sessionId: _snapshot.sessionId,
      phase: _snapshot.phase == ConnectionPhase.missingProfile && activate
          ? ConnectionPhase.disconnected
          : _snapshot.phase,
      reachability: _snapshot.reachability,
      core: _snapshot.core,
      activeProfileId: activate ? added.id : _snapshot.activeProfileId,
      portalProfileId: fromPortalLogin ? added.id : _snapshot.portalProfileId,
      profiles: [..._snapshot.profiles, added],
      activeGroup: _snapshot.activeGroup,
      activeNode: _snapshot.activeNode,
      preferredNode: _snapshot.preferredNode,
      activeProxyMode: _snapshot.activeProxyMode,
      activeRoutingMode: _snapshot.activeRoutingMode,
      activeLocalProxyPort: _snapshot.activeLocalProxyPort,
      activeBypassLocalAddresses: _snapshot.activeBypassLocalAddresses,
      activeIpRouting: _snapshot.activeIpRouting,
      activeAppRouting: _snapshot.activeAppRouting,
      activeMobileSettings: _snapshot.activeMobileSettings,
      systemProxyActive: _snapshot.systemProxyActive,
      controlApiHealthy: _snapshot.controlApiHealthy,
      connectedSinceMs: _snapshot.connectedSinceMs,
      elapsedSecs: _snapshot.elapsedSecs,
      downloadBps: _snapshot.downloadBps,
      uploadBps: _snapshot.uploadBps,
      downlinkTotal: _snapshot.downlinkTotal,
      uplinkTotal: _snapshot.uplinkTotal,
      proxyDownlinkTotal: _snapshot.proxyDownlinkTotal,
      proxyUplinkTotal: _snapshot.proxyUplinkTotal,
      connectionsIn: _snapshot.connectionsIn,
      connectionsOut: _snapshot.connectionsOut,
      memoryBytes: _snapshot.memoryBytes,
      goroutines: _snapshot.goroutines,
      outletIp: _snapshot.outletIp,
      outletCountryCode: _snapshot.outletCountryCode,
      trafficHistory: _snapshot.trafficHistory,
      logs: _snapshot.logs,
      recoveryItems: _snapshot.recoveryItems,
      preferences: _snapshot.preferences,
      capabilities: _snapshot.capabilities,
    );
    return added;
  }

  @override
  Future<ProfileSummary> savePreviewOnly(
    String previewId, {
    required String profileName,
  }) => commitProfile(previewId, profileName: profileName, activate: false);

  @override
  Future<ProfileSummary> renameProfile(String profileId, String newName) async {
    return _snapshot.profiles.first;
  }

  @override
  Future<AppSnapshot> activateProfile(
    String profileId, {
    required bool disconnectIfConnected,
  }) async {
    return _snapshot;
  }

  @override
  Future<ProfileSummary> rollbackProfile(
    String profileId, {
    int? expectedRevision,
    String? previousNode,
  }) async => _snapshot.profiles.first;

  @override
  Future<AppSnapshot> deleteProfile(String profileId) async {
    _snapshot = AppSnapshot(
      seq: ++_seq,
      sessionId: _snapshot.sessionId,
      phase: _snapshot.phase,
      reachability: _snapshot.reachability,
      core: _snapshot.core,
      activeProfileId: _snapshot.activeProfileId,
      portalProfileId: _snapshot.portalProfileId,
      profiles: _snapshot.profiles
          .where((p) => p.id != profileId)
          .toList(growable: false),
      activeGroup: _snapshot.activeGroup,
      activeNode: _snapshot.activeNode,
      preferredNode: _snapshot.preferredNode,
      activeProxyMode: _snapshot.activeProxyMode,
      activeRoutingMode: _snapshot.activeRoutingMode,
      activeLocalProxyPort: _snapshot.activeLocalProxyPort,
      activeBypassLocalAddresses: _snapshot.activeBypassLocalAddresses,
      activeIpRouting: _snapshot.activeIpRouting,
      activeAppRouting: _snapshot.activeAppRouting,
      activeMobileSettings: _snapshot.activeMobileSettings,
      systemProxyActive: _snapshot.systemProxyActive,
      controlApiHealthy: _snapshot.controlApiHealthy,
      connectedSinceMs: _snapshot.connectedSinceMs,
      elapsedSecs: _snapshot.elapsedSecs,
      downloadBps: _snapshot.downloadBps,
      uploadBps: _snapshot.uploadBps,
      downlinkTotal: _snapshot.downlinkTotal,
      uplinkTotal: _snapshot.uplinkTotal,
      proxyDownlinkTotal: _snapshot.proxyDownlinkTotal,
      proxyUplinkTotal: _snapshot.proxyUplinkTotal,
      connectionsIn: _snapshot.connectionsIn,
      connectionsOut: _snapshot.connectionsOut,
      memoryBytes: _snapshot.memoryBytes,
      goroutines: _snapshot.goroutines,
      outletIp: _snapshot.outletIp,
      outletCountryCode: _snapshot.outletCountryCode,
      trafficHistory: _snapshot.trafficHistory,
      logs: _snapshot.logs,
      recoveryItems: _snapshot.recoveryItems,
      preferences: _snapshot.preferences,
      capabilities: _snapshot.capabilities,
    );
    return _snapshot;
  }

  @override
  Future<String> connect(String profileId, int expectedRevision) async {
    connectCount++;
    _snapshot = createSampleConnectedSnapshot(
      phase: ConnectionPhase.connected,
      capabilities: _snapshot.capabilities,
      preferences: _snapshot.preferences,
    ).copyWith(seq: ++_seq);
    return 'op-fake';
  }

  @override
  Future<AppSnapshot> setRoutingMode(LocalProxyRoutingMode mode) async {
    final isMobileTun =
        !_snapshot.capabilities.supportsLocalProxy &&
        _snapshot.capabilities.supportsTun;
    if (!isMobileTun &&
        _snapshot.phase == ConnectionPhase.connected &&
        _snapshot.activeProxyMode != ProxyMode.localProxy) {
      throw const ClientError(
        code: 'validation_failed',
        stage: 'control_api',
        retryable: false,
        userMessage: '当前处于 TUN 模式，本地代理分流模式仅在本地代理模式下实时生效',
      );
    }
    final nextPrefs = _snapshot.preferences.copyWith(
      localProxyRoutingMode: mode,
    );
    _snapshot = AppSnapshot(
      seq: ++_seq,
      operationId: _snapshot.operationId,
      sessionId: _snapshot.sessionId,
      phase: _snapshot.phase,
      reachability: _snapshot.reachability,
      core: _snapshot.core,
      activeProfileId: _snapshot.activeProfileId,
      portalProfileId: _snapshot.portalProfileId,
      runningProfile: _snapshot.runningProfile,
      profiles: _snapshot.profiles,
      activeGroup: _snapshot.activeGroup,
      activeNode: _snapshot.activeNode,
      preferredNode: _snapshot.preferredNode,
      activeProxyMode: _snapshot.activeProxyMode,
      activeRoutingMode: _snapshot.phase == ConnectionPhase.connected
          ? mode
          : _snapshot.activeRoutingMode,
      activeLocalProxyPort: _snapshot.activeLocalProxyPort,
      activeBypassLocalAddresses: _snapshot.activeBypassLocalAddresses,
      activeIpRouting: _snapshot.activeIpRouting,
      activeAppRouting: _snapshot.activeAppRouting,
      activeMobileSettings: _snapshot.activeMobileSettings,
      systemProxyActive: _snapshot.systemProxyActive,
      controlApiHealthy: _snapshot.controlApiHealthy,
      connectedSinceMs: _snapshot.connectedSinceMs,
      elapsedSecs: _snapshot.elapsedSecs,
      downloadBps: _snapshot.downloadBps,
      uploadBps: _snapshot.uploadBps,
      downlinkTotal: _snapshot.downlinkTotal,
      uplinkTotal: _snapshot.uplinkTotal,
      proxyDownlinkTotal: _snapshot.proxyDownlinkTotal,
      proxyUplinkTotal: _snapshot.proxyUplinkTotal,
      connectionsIn: _snapshot.connectionsIn,
      connectionsOut: _snapshot.connectionsOut,
      memoryBytes: _snapshot.memoryBytes,
      goroutines: _snapshot.goroutines,
      outletIp: _snapshot.outletIp,
      outletCountryCode: _snapshot.outletCountryCode,
      trafficHistory: _snapshot.trafficHistory,
      logs: [
        LogEntry(
          seq: _seq,
          timestampMs: DateTime.now().millisecondsSinceEpoch,
          level: LogLevel.info,
          message: switch (mode) {
            LocalProxyRoutingMode.global => '本地代理已切换为全局模式并回读核实',
            LocalProxyRoutingMode.direct => '本地代理已切换为直连模式并回读核实',
            LocalProxyRoutingMode.rule => '本地代理已切换为规则模式并回读核实',
          },
        ),
        ..._snapshot.logs,
      ],
      recoveryItems: _snapshot.recoveryItems,
      preferences: nextPrefs,
      capabilities: _snapshot.capabilities,
    );
    return _snapshot;
  }

  @override
  Future<AppSnapshot> setSystemProxy(bool enabled) async {
    if (_snapshot.phase == ConnectionPhase.connected &&
        _snapshot.activeProxyMode != ProxyMode.localProxy) {
      throw const ClientError(
        code: 'validation_failed',
        stage: 'control_api',
        retryable: false,
        userMessage: '当前处于 TUN 模式，无需单独设置 Windows 系统代理',
      );
    }
    final nextPrefs = _snapshot.preferences.copyWith(
      autoSetSystemProxy: enabled,
    );
    _snapshot = AppSnapshot(
      seq: ++_seq,
      operationId: _snapshot.operationId,
      sessionId: _snapshot.sessionId,
      phase: _snapshot.phase,
      reachability: _snapshot.reachability,
      core: _snapshot.core,
      activeProfileId: _snapshot.activeProfileId,
      portalProfileId: _snapshot.portalProfileId,
      runningProfile: _snapshot.runningProfile,
      profiles: _snapshot.profiles,
      activeGroup: _snapshot.activeGroup,
      activeNode: _snapshot.activeNode,
      preferredNode: _snapshot.preferredNode,
      activeProxyMode: _snapshot.activeProxyMode,
      activeRoutingMode: _snapshot.activeRoutingMode,
      activeLocalProxyPort: _snapshot.activeLocalProxyPort,
      systemProxyActive: _snapshot.phase == ConnectionPhase.connected
          ? enabled
          : false,
      controlApiHealthy: _snapshot.controlApiHealthy,
      connectedSinceMs: _snapshot.connectedSinceMs,
      elapsedSecs: _snapshot.elapsedSecs,
      downloadBps: _snapshot.downloadBps,
      uploadBps: _snapshot.uploadBps,
      trafficHistory: _snapshot.trafficHistory,
      logs: [
        LogEntry(
          seq: _seq,
          timestampMs: DateTime.now().millisecondsSinceEpoch,
          level: LogLevel.info,
          message: enabled ? '已开启 Windows 系统代理' : '已关闭并恢复 Windows 系统代理',
        ),
        ..._snapshot.logs,
      ],
      recoveryItems: _snapshot.recoveryItems,
      preferences: nextPrefs,
      capabilities: _snapshot.capabilities,
    );
    return _snapshot;
  }

  @override
  Future<AppSnapshot> selectNode({
    String? sessionId,
    required String groupTag,
    required String memberTag,
  }) async {
    final activeProf = _snapshot.activeProfile;
    final updatedProfiles = _snapshot.profiles
        .map((p) {
          if (p.id != activeProf?.id) return p;
          return ProfileSummary(
            id: p.id,
            name: p.name,
            sourceKind: p.sourceKind,
            sourceHost: p.sourceHost,
            sourceIsHttp: p.sourceIsHttp,
            revision: p.revision,
            lastGoodRevision: p.lastGoodRevision,
            hasRollback: p.hasRollback,
            isActive: p.isActive,
            rawSha256: p.rawSha256,
            rulesReady: p.rulesReady,
            checkPassed: p.checkPassed,
            canActivate: p.canActivate,
            hasHttpRules: p.hasHttpRules,
            nodeCount: p.nodeCount,
            ruleSetCount: p.ruleSetCount,
            routeRuleCount: p.routeRuleCount,
            dnsServerCount: p.dnsServerCount,
            httpClientCount: p.httpClientCount,
            tunInterfaceName: p.tunInterfaceName,
            autoRoute: p.autoRoute,
            strictRoute: p.strictRoute,
            selectorTag: p.selectorTag,
            interruptExistConnections: p.interruptExistConnections,
            defaultNode: p.defaultNode,
            preferredNode: memberTag,
            nodes: p.nodes
                .map(
                  (n) => NodeSummary(
                    tag: n.tag,
                    protocol: n.protocol,
                    transportSummary: n.transportSummary,
                    isDefault: n.isDefault,
                    isSelected: n.tag == memberTag,
                    isActive:
                        _snapshot.phase == ConnectionPhase.connected &&
                        n.tag == memberTag,
                  ),
                )
                .toList(growable: false),
            ruleSources: p.ruleSources,
            strippedFields: p.strippedFields,
            warnings: p.warnings,
            blockingIssues: p.blockingIssues,
            updatedAtMs: p.updatedAtMs,
          );
        })
        .toList(growable: false);

    _snapshot = AppSnapshot(
      seq: ++_seq,
      sessionId: _snapshot.sessionId,
      phase: _snapshot.phase,
      reachability: _snapshot.reachability,
      core: _snapshot.core,
      activeProfileId: _snapshot.activeProfileId,
      portalProfileId: _snapshot.portalProfileId,
      profiles: updatedProfiles,
      activeGroup: _snapshot.activeGroup,
      activeNode: _snapshot.phase == ConnectionPhase.connected
          ? memberTag
          : null,
      preferredNode: memberTag,
      activeProxyMode: _snapshot.activeProxyMode,
      activeRoutingMode: _snapshot.activeRoutingMode,
      activeLocalProxyPort: _snapshot.activeLocalProxyPort,
      activeBypassLocalAddresses: _snapshot.activeBypassLocalAddresses,
      activeIpRouting: _snapshot.activeIpRouting,
      activeAppRouting: _snapshot.activeAppRouting,
      activeMobileSettings: _snapshot.activeMobileSettings,
      systemProxyActive: _snapshot.systemProxyActive,
      controlApiHealthy: _snapshot.controlApiHealthy,
      connectedSinceMs: _snapshot.connectedSinceMs,
      elapsedSecs: _snapshot.elapsedSecs,
      downloadBps: _snapshot.downloadBps,
      uploadBps: _snapshot.uploadBps,
      downlinkTotal: _snapshot.downlinkTotal,
      uplinkTotal: _snapshot.uplinkTotal,
      proxyDownlinkTotal: _snapshot.proxyDownlinkTotal,
      proxyUplinkTotal: _snapshot.proxyUplinkTotal,
      connectionsIn: _snapshot.connectionsIn,
      connectionsOut: _snapshot.connectionsOut,
      memoryBytes: _snapshot.memoryBytes,
      goroutines: _snapshot.goroutines,
      outletIp: _snapshot.outletIp,
      outletCountryCode: _snapshot.outletCountryCode,
      trafficHistory: _snapshot.trafficHistory,
      logs: [
        LogEntry(
          seq: _seq,
          timestampMs: DateTime.now().millisecondsSinceEpoch,
          level: LogLevel.info,
          message: '节点已切换至「$memberTag」（已回读核实）',
        ),
        ..._snapshot.logs,
      ],
      recoveryItems: _snapshot.recoveryItems,
      preferences: _snapshot.preferences,
      capabilities: _snapshot.capabilities,
    );
    return _snapshot;
  }

  @override
  Future<AppSnapshot> disconnect({String? sessionId}) async {
    _snapshot = createSampleConnectedSnapshot(
      phase: ConnectionPhase.disconnected,
      capabilities: _snapshot.capabilities,
      preferences: _snapshot.preferences,
    ).copyWith(seq: ++_seq, appUpdate: _snapshot.appUpdate);
    return _snapshot;
  }

  @override
  Future<AppSnapshot> cancelOperation(String operationId) => disconnect();

  @override
  Future<AppSnapshot> resyncSession() async => _snapshot;

  @override
  Future<AppSnapshot> recheckRecovery() async => _snapshot;

  @override
  Future<UserPreferences> updatePreferences(UserPreferences prefs) async {
    _snapshot = _snapshot.copyWith(preferences: prefs);
    return prefs;
  }

  int clearAllDataCount = 0;
  bool? lastClearCore;
  bool clearAllPortalRevoked = true;
  Object? clearAllError;

  @override
  Future<ClearAllDataResult> clearAllData({bool clearCore = false}) async {
    clearAllDataCount++;
    lastClearCore = clearCore;
    if (clearAllError != null) {
      throw clearAllError!;
    }
    final hadPortal = _snapshot.portalProfileId != null;
    final nextCore = clearCore
        ? CoreInfo(
            targetVersion: _snapshot.core.targetVersion,
            targetArch: _snapshot.core.targetArch,
            installed: false,
            verified: false,
            exeSha256: '',
            zipSha256: _snapshot.core.zipSha256,
            sourceUrl: _snapshot.core.sourceUrl,
            downloadSizeBytes: _snapshot.core.downloadSizeBytes,
            buildTags: const [],
          )
        : _snapshot.core;
    _snapshot = AppSnapshot(
      seq: ++_seq,
      phase: nextCore.verified
          ? ConnectionPhase.missingProfile
          : ConnectionPhase.missingCore,
      reachability: ReachabilityState.unchecked,
      core: nextCore,
      profiles: const [],
      controlApiHealthy: false,
      elapsedSecs: 0,
      trafficHistory: const [],
      logs: const [],
      startupDiagnostics: const [],
      recoveryItems: const [],
      appVersion: _snapshot.appVersion,
      appUpdate: AppUpdateInfo.idle(currentVersion: _snapshot.appVersion),
      preferences: const UserPreferences(),
      capabilities: _snapshot.capabilities,
    );
    return ClearAllDataResult(
      snapshot: _snapshot,
      hadPortalSession: hadPortal,
      portalRevoked: hadPortal ? clearAllPortalRevoked : true,
    );
  }

  @override
  Future<AppSnapshot> clearLogs() async {
    _snapshot = _snapshot.copyWith(
      logs: const [],
      startupDiagnostics: const [],
    );
    return _snapshot;
  }

  @override
  Future<String> exportSanitizedLogs() async => _snapshot.logs
      .map((e) => '${e.formattedTime} [${e.level.code}] ${e.message}')
      .join('\n');

  int updateCheckCount = 0;
  int updateDownloadCount = 0;
  int updateLaunchCount = 0;
  int openReleasePageCount = 0;
  AppUpdateInfo? nextUpdateResult;

  @override
  Future<AppUpdateInfo> checkAppUpdate() async {
    updateCheckCount++;
    final info =
        nextUpdateResult ??
        AppUpdateInfo(
          currentVersion: _snapshot.appVersion,
          status: UpdateCheckStatus.upToDate,
          checkedAtMs: DateTime.now().millisecondsSinceEpoch,
          message: '当前 v${_snapshot.appVersion} 已是最新版本',
        );
    _snapshot = _snapshot.copyWith(seq: ++_seq, appUpdate: info);
    return info;
  }

  @override
  Future<AppUpdateInfo> downloadAppUpdate() async {
    updateDownloadCount++;
    final cur = _snapshot.appUpdate;
    final downloaded = AppUpdateInfo(
      currentVersion: cur.currentVersion,
      status: UpdateCheckStatus.downloaded,
      checkedAtMs: cur.checkedAtMs,
      latestVersion: cur.latestVersion ?? '0.3.0',
      releaseTag: cur.releaseTag ?? 'v0.3.0',
      releaseName: cur.releaseName,
      releaseNotes: cur.releaseNotes,
      publishedAt: cur.publishedAt,
      releasePageUrl: cur.releasePageUrl,
      assetName: cur.assetName ?? 'Chengliu-0.3.0-x64.msi',
      assetDownloadUrl: cur.assetDownloadUrl,
      assetSizeBytes: cur.assetSizeBytes ?? 18 * 1024 * 1024,
      assetSha256: cur.assetSha256 ?? 'a' * 64,
      downloadedPath:
          r'C:\Users\demo\AppData\Local\Chengliu\staging\updates\Chengliu-0.3.0-x64.msi',
      message: '新版本 v${cur.latestVersion ?? '0.3.0'} 安装包已下载并校验通过',
    );
    _snapshot = _snapshot.copyWith(seq: ++_seq, appUpdate: downloaded);
    return downloaded;
  }

  @override
  Future<String> launchAppUpdateInstaller() async {
    updateLaunchCount++;
    return _snapshot.appUpdate.downloadedPath ?? '';
  }

  @override
  Future<String> openReleasePage() async {
    openReleasePageCount++;
    return _snapshot.appUpdate.releasePageUrl;
  }

  // Mobile-oriented fake telemetry, per-app, diagnostics, and system controls.
  bool? lastForeground;
  int resetNetworkCount = 0;
  final List<String> closedConnectionIds = [];
  int closedAllConnectionsCount = 0;
  int clearTrafficStatsCount = 0;
  int batteryOptimizeRequestCount = 0;
  int openAppSettingsCount = 0;
  bool? lastExcludeFromRecents;

  InstalledAppsResult installedAppsResult = const InstalledAppsResult(
    apps: [
      InstalledAppInfo(
        packageName: 'com.tencent.mm',
        appName: '微信',
        isSystem: false,
      ),
      InstalledAppInfo(
        packageName: 'com.openai.chatgpt',
        appName: 'ChatGPT',
        isSystem: false,
      ),
      InstalledAppInfo(
        packageName: 'com.android.settings',
        appName: '系统设置',
        isSystem: true,
      ),
    ],
    permissionRestricted: false,
  );

  List<LiveConnection> liveConnections = const [
    LiveConnection(
      id: 'conn-1',
      inbound: 'tun-in',
      network: 'tcp',
      source: '172.19.0.1:50000',
      destination: '104.18.32.7:443',
      domain: 'api.openai.com',
      protocol: 'tls',
      createdAtMs: 1700000010000,
      downlinkBps: 128000,
      uplinkBps: 16000,
      downlinkTotal: 2097152,
      uplinkTotal: 131072,
      rule: 'domain_suffix=openai.com',
      outbound: '香港 01',
      outboundType: 'tuic',
      chains: ['香港 01', 'pick'],
      packageName: 'com.openai.chatgpt',
      appName: 'ChatGPT',
    ),
    LiveConnection(
      id: 'conn-2',
      inbound: 'tun-in',
      network: 'tcp',
      source: '172.19.0.1:50001',
      destination: '101.91.42.10:443',
      domain: 'weixin.qq.com',
      protocol: 'tls',
      createdAtMs: 1700000005000,
      downlinkTotal: 524288,
      uplinkTotal: 65536,
      rule: 'rule_set=geosite-cn',
      outbound: 'direct',
      outboundType: 'direct',
      chains: ['direct'],
      packageName: 'com.tencent.mm',
      appName: '微信',
    ),
  ];

  TrafficStatsSnapshot trafficStatsSnapshot = const TrafficStatsSnapshot(
    enabled: true,
    retentionDays: 7,
    totalUploadBytes: 10485760,
    totalDownloadBytes: 52428800,
    proxyUploadBytes: 6291456,
    proxyDownloadBytes: 36700160,
    hourlyBuckets: [
      TrafficBucket(
        bucketKey: '2026-12-22T08',
        timestampMs: 1797926400000,
        uploadBytes: 4194304,
        downloadBytes: 20971520,
        proxyUploadBytes: 3145728,
        proxyDownloadBytes: 15728640,
      ),
      TrafficBucket(
        bucketKey: '2026-12-22T09',
        timestampMs: 1797930000000,
        uploadBytes: 6291456,
        downloadBytes: 31457280,
        proxyUploadBytes: 3145728,
        proxyDownloadBytes: 20971520,
      ),
    ],
    byApp: [
      TrafficEntityStat(
        key: 'com.openai.chatgpt',
        label: 'ChatGPT',
        uploadBytes: 6291456,
        downloadBytes: 36700160,
        hits: 18,
        proxyBytes: 42991616,
      ),
      TrafficEntityStat(
        key: 'com.tencent.mm',
        label: '微信',
        uploadBytes: 4194304,
        downloadBytes: 15728640,
        hits: 32,
        directBytes: 19922944,
      ),
    ],
    byRule: [
      TrafficEntityStat(
        key: 'domain_suffix=openai.com',
        label: 'domain_suffix=openai.com',
        uploadBytes: 6291456,
        downloadBytes: 36700160,
        hits: 18,
        proxyBytes: 42991616,
      ),
    ],
    byDomain: [
      TrafficEntityStat(
        key: 'openai.com',
        label: 'openai.com',
        uploadBytes: 6291456,
        downloadBytes: 36700160,
        hits: 18,
        proxyBytes: 42991616,
      ),
    ],
  );

  RouteDiagnosisResult? nextDiagnosisResult;
  OutletIpInfo? nextOutletIp = const OutletIpInfo(
    ip: '198.51.100.42',
    countryCode: 'HK',
  );
  MobileSystemStatus mobileSystemStatus = const MobileSystemStatus(
    ignoringBatteryOptimizations: false,
    activeWifiSsid: 'Office-5G',
    excludeFromRecents: false,
    androidSdkInt: 34,
    supported: true,
  );

  @override
  Future<void> setAppForeground(bool foreground) async {
    lastForeground = foreground;
  }

  @override
  Future<bool> resetNetworkConnections() async {
    resetNetworkCount++;
    return true;
  }

  @override
  Stream<List<LiveConnection>> watchLiveConnections() =>
      Stream.value(liveConnections);

  @override
  Future<List<LiveConnection>> getLiveConnections() async => liveConnections;

  @override
  Future<bool> closeLiveConnection(String id) async {
    closedConnectionIds.add(id);
    liveConnections = liveConnections
        .where((c) => c.id != id)
        .toList(growable: false);
    return true;
  }

  @override
  Future<bool> closeAllLiveConnections() async {
    closedAllConnectionsCount++;
    liveConnections = const [];
    return true;
  }

  List<WindowsAppEntry> windowsApps = const [
    WindowsAppEntry(
      processName: 'chrome.exe',
      processPath: r'C:\Program Files\Google\Chrome\Application\chrome.exe',
      displayName: 'Google Chrome',
      running: true,
      isSystem: false,
    ),
    WindowsAppEntry(
      processName: 'WeChat.exe',
      processPath: r'C:\Program Files\Tencent\WeChat\WeChat.exe',
      displayName: '微信',
      running: true,
      isSystem: false,
    ),
    WindowsAppEntry(
      processName: 'steam.exe',
      processPath: r'C:\Program Files (x86)\Steam\steam.exe',
      displayName: 'Steam',
      running: false,
      isSystem: false,
    ),
    WindowsAppEntry(
      processName: 'svchost.exe',
      processPath: r'C:\Windows\System32\svchost.exe',
      displayName: 'svchost',
      running: true,
      isSystem: true,
    ),
  ];

  @override
  Future<InstalledAppsResult> listInstalledApps() async => installedAppsResult;

  @override
  Future<List<WindowsAppEntry>> listWindowsApps() async => windowsApps;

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
  }) async {
    if (nextDiagnosisResult != null) return nextDiagnosisResult!;
    final host = domain?.trim() ?? '';
    return RouteDiagnosisResult(
      inputSummary: host.isNotEmpty ? host : (ip ?? '测试请求'),
      clashMode: _snapshot.effectiveRoutingMode.wire,
      matchedRule: host.endsWith('openai.com')
          ? '内置预设规则（AI 服务代理）'
          : '默认出站（final）',
      matchedDetail: host.isNotEmpty ? 'domain_suffix=$host' : 'final',
      outbound: host.endsWith('openai.com') ? 'pick' : 'direct',
      isFinalFallback: !host.endsWith('openai.com'),
    );
  }

  @override
  Future<OutletIpInfo?> refreshOutletIp() async {
    if (nextOutletIp != null) {
      _snapshot = _snapshot.copyWith(
        seq: ++_seq,
        outletIp: nextOutletIp!.ip,
        outletCountryCode: nextOutletIp!.countryCode,
        reachability: ReachabilityState.available,
      );
    }
    return nextOutletIp;
  }

  @override
  Future<TrafficStatsSnapshot> getTrafficStats() async => trafficStatsSnapshot;

  @override
  Future<void> clearTrafficStats() async {
    clearTrafficStatsCount++;
    trafficStatsSnapshot = const TrafficStatsSnapshot();
  }

  @override
  Future<MobileSystemStatus> getMobileSystemStatus() async =>
      mobileSystemStatus;

  @override
  Future<bool> setExcludeFromRecents(bool exclude) async {
    lastExcludeFromRecents = exclude;
    return true;
  }

  @override
  Future<bool> requestIgnoreBatteryOptimizations() async {
    batteryOptimizeRequestCount++;
    mobileSystemStatus = MobileSystemStatus(
      ignoringBatteryOptimizations: true,
      activeWifiSsid: mobileSystemStatus.activeWifiSsid,
      excludeFromRecents: mobileSystemStatus.excludeFromRecents,
      androidSdkInt: mobileSystemStatus.androidSdkInt,
      supported: mobileSystemStatus.supported,
    );
    return true;
  }

  @override
  Future<bool> openAppSettings() async {
    openAppSettingsCount++;
    return true;
  }
}
