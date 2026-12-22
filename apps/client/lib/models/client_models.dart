import 'dart:convert';
import 'dart:io';

import 'app_routing.dart';
import 'country_names.dart';
import 'ip_routing.dart';
import 'mobile_settings.dart';

export 'app_routing.dart';
export 'ip_routing.dart';
export 'mobile_settings.dart';
export 'mobile_telemetry.dart';

const int defaultLocalProxyPort = 3067;
const int minLocalProxyPort = 1024;
const int maxLocalProxyPort = 65535;
const String defaultPortalBaseUrl = 'http://rymaker.cn:46981';
const String defaultReleasePageUrl =
    'https://github.com/1823616178/sing-for-windows/releases';

enum UpdateCheckStatus {
  idle,
  upToDate,
  updateAvailable,
  downloaded,
  error;

  static UpdateCheckStatus fromWire(String value) => switch (value) {
    'up_to_date' => upToDate,
    'update_available' => updateAvailable,
    'downloaded' => downloaded,
    'error' => error,
    _ => idle,
  };

  String get label => switch (this) {
    idle => '未检查',
    upToDate => '已是最新',
    updateAvailable => '发现新版本',
    downloaded => '安装包已就绪',
    error => '检查失败',
  };
}

class AppUpdateInfo {
  const AppUpdateInfo({
    required this.currentVersion,
    this.status = UpdateCheckStatus.idle,
    this.checkedAtMs,
    this.latestVersion,
    this.releaseTag,
    this.releaseName,
    this.releaseNotes,
    this.publishedAt,
    this.releasePageUrl = defaultReleasePageUrl,
    this.assetName,
    this.assetDownloadUrl,
    this.assetSizeBytes,
    this.assetSha256,
    this.downloadedPath,
    this.message,
  });

  const AppUpdateInfo.idle({
    this.currentVersion = '0.2.0',
    this.releasePageUrl = defaultReleasePageUrl,
  }) : status = UpdateCheckStatus.idle,
       checkedAtMs = null,
       latestVersion = null,
       releaseTag = null,
       releaseName = null,
       releaseNotes = null,
       publishedAt = null,
       assetName = null,
       assetDownloadUrl = null,
       assetSizeBytes = null,
       assetSha256 = null,
       downloadedPath = null,
       message = null;

  final String currentVersion;
  final UpdateCheckStatus status;
  final int? checkedAtMs;
  final String? latestVersion;
  final String? releaseTag;
  final String? releaseName;
  final String? releaseNotes;
  final String? publishedAt;
  final String releasePageUrl;
  final String? assetName;
  final String? assetDownloadUrl;
  final int? assetSizeBytes;
  final String? assetSha256;
  final String? downloadedPath;
  final String? message;

  bool get hasUpdate =>
      status == UpdateCheckStatus.updateAvailable ||
      status == UpdateCheckStatus.downloaded;

  bool get isDownloaded =>
      status == UpdateCheckStatus.downloaded &&
      downloadedPath != null &&
      downloadedPath!.isNotEmpty;

  bool get canDownload =>
      status == UpdateCheckStatus.updateAvailable &&
      assetDownloadUrl != null &&
      assetDownloadUrl!.isNotEmpty;

  factory AppUpdateInfo.fromJson(Map<String, dynamic> j) => AppUpdateInfo(
    currentVersion: (j['current_version'] as String?) ?? '0.2.0',
    status: UpdateCheckStatus.fromWire((j['status'] as String?) ?? 'idle'),
    checkedAtMs: (j['checked_at_ms'] as num?)?.toInt(),
    latestVersion: j['latest_version'] as String?,
    releaseTag: j['release_tag'] as String?,
    releaseName: j['release_name'] as String?,
    releaseNotes: j['release_notes'] as String?,
    publishedAt: j['published_at'] as String?,
    releasePageUrl: (j['release_page_url'] as String?) ?? defaultReleasePageUrl,
    assetName: j['asset_name'] as String?,
    assetDownloadUrl: j['asset_download_url'] as String?,
    assetSizeBytes: (j['asset_size_bytes'] as num?)?.toInt(),
    assetSha256: j['asset_sha256'] as String?,
    downloadedPath: j['downloaded_path'] as String?,
    message: j['message'] as String?,
  );
}

enum ProxyMode {
  localProxy,
  tun;

  static ProxyMode fromWire(String value) => switch (value) {
    'tun' => tun,
    'local_proxy' => localProxy,
    _ => localProxy,
  };

  String get wire => switch (this) {
    localProxy => 'local_proxy',
    tun => 'tun',
  };

  String get label => switch (this) {
    localProxy => '本地代理',
    tun => '全局网卡（TUN）',
  };

  String get shortLabel => switch (this) {
    localProxy => '本地代理',
    tun => '全局网卡',
  };
}

enum LocalProxyRoutingMode {
  rule,
  global,
  direct;

  static LocalProxyRoutingMode fromWire(String value) => switch (value) {
    'global' => global,
    'direct' => direct,
    'rule' => rule,
    _ => rule,
  };

  String get wire => switch (this) {
    rule => 'rule',
    global => 'global',
    direct => 'direct',
  };

  String get label => switch (this) {
    rule => '规则模式',
    global => '全局模式',
    direct => '直连模式',
  };

  String get shortLabel => switch (this) {
    rule => '规则',
    global => '全局',
    direct => '直连',
  };
}

enum ConnectionPhase {
  missingCore,
  missingProfile,
  profileNeedsReview,
  disconnected,
  preparing,
  awaitingElevation,
  starting,
  connected,
  controlApiLost,
  disconnecting,
  failed,
  recoveryPending;

  static ConnectionPhase fromWire(String value) => switch (value) {
    'missing_core' => missingCore,
    'missing_profile' => missingProfile,
    'profile_needs_review' => profileNeedsReview,
    'disconnected' => disconnected,
    'preparing' => preparing,
    'awaiting_elevation' => awaitingElevation,
    'starting' => starting,
    'connected' => connected,
    'control_api_lost' => controlApiLost,
    'disconnecting' => disconnecting,
    'failed' => failed,
    'recovery_pending' => recoveryPending,
    _ => disconnected,
  };

  String get label => switch (this) {
    missingCore => '缺少代理核心',
    missingProfile => '未添加配置',
    profileNeedsReview => '配置待确认',
    disconnected => '已断开',
    preparing => '准备连接',
    awaitingElevation => Platform.isAndroid ? '等待 VPN 授权' : '等待管理员授权',
    starting => '正在连接',
    connected => '已连接',
    controlApiLost => '连接状态异常',
    disconnecting => '正在断开',
    failed => '连接失败',
    recoveryPending => '网络待恢复',
  };

  bool get isBusyStarting =>
      this == preparing || this == awaitingElevation || this == starting;

  bool get isConnectedOrDegraded => this == connected || this == controlApiLost;
}

enum ReachabilityState {
  unchecked,
  available,
  unreachable;

  static ReachabilityState fromWire(String value) => switch (value) {
    'available' => available,
    'unreachable' => unreachable,
    _ => unchecked,
  };

  String get label => switch (this) {
    unchecked => '外网未检测',
    available => '外网可用',
    unreachable => '外网不可达',
  };
}

enum LogLevel {
  info,
  warn,
  error;

  static LogLevel fromWire(String value) => switch (value) {
    'warn' => warn,
    'error' => error,
    _ => info,
  };

  String get code => switch (this) {
    info => 'INFO',
    warn => 'WARN',
    error => 'ERROR',
  };
}

class ClientError implements Exception {
  const ClientError({
    required this.code,
    required this.stage,
    this.fieldPath,
    required this.retryable,
    required this.userMessage,
  });

  final String code;
  final String stage;
  final String? fieldPath;
  final bool retryable;
  final String userMessage;

  factory ClientError.fromJson(Map<String, dynamic> j) => ClientError(
    code: (j['code'] as String?) ?? 'internal',
    stage: (j['stage'] as String?) ?? 'internal',
    fieldPath: j['field_path'] as String?,
    retryable: (j['retryable'] as bool?) ?? false,
    userMessage: (j['user_message'] as String?) ?? '操作未完成',
  );

  static ClientError parseFromBridge(Object err) {
    final text = err.toString();
    final jsonStart = text.indexOf('{');
    final jsonEnd = text.lastIndexOf('}');
    if (jsonStart >= 0 && jsonEnd > jsonStart) {
      try {
        final decoded = jsonDecode(text.substring(jsonStart, jsonEnd + 1));
        if (decoded is Map<String, dynamic>) {
          return ClientError.fromJson(decoded);
        }
      } catch (_) {}
    }
    return ClientError(
      code: 'internal',
      stage: 'internal',
      retryable: true,
      userMessage: '操作未能完成，请查看运行日志',
    );
  }

  @override
  String toString() => userMessage;
}

class LogEntry {
  const LogEntry({
    required this.seq,
    required this.timestampMs,
    required this.level,
    required this.message,
  });

  final int seq;
  final int timestampMs;
  final LogLevel level;
  final String message;

  factory LogEntry.fromJson(Map<String, dynamic> j) => LogEntry(
    seq: (j['seq'] as num?)?.toInt() ?? 0,
    timestampMs: (j['timestamp_ms'] as num?)?.toInt() ?? 0,
    level: LogLevel.fromWire((j['level'] as String?) ?? 'info'),
    message: (j['message'] as String?) ?? '',
  );

  String get formattedTime {
    final dt = DateTime.fromMillisecondsSinceEpoch(timestampMs);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(dt.hour)}:${two(dt.minute)}:${two(dt.second)}';
  }

  String get formattedDate => DateTime.fromMillisecondsSinceEpoch(
    timestampMs,
  ).toIso8601String().split('T').first;

  String get details =>
      '$formattedDate $formattedTime [${level.code}]\n$message';
}

class TrafficPoint {
  const TrafficPoint({
    required this.timestampMs,
    required this.downloadBps,
    required this.uploadBps,
  });

  final int timestampMs;
  final int downloadBps;
  final int uploadBps;

  factory TrafficPoint.fromJson(Map<String, dynamic> j) => TrafficPoint(
    timestampMs: (j['timestamp_ms'] as num?)?.toInt() ?? 0,
    downloadBps: (j['download_bps'] as num?)?.toInt() ?? 0,
    uploadBps: (j['upload_bps'] as num?)?.toInt() ?? 0,
  );
}

class CoreInfo {
  const CoreInfo({
    required this.targetVersion,
    required this.targetArch,
    required this.installed,
    required this.verified,
    this.bundled = false,
    this.installedVersion,
    this.installedArch,
    required this.exeSha256,
    required this.zipSha256,
    required this.sourceUrl,
    required this.downloadSizeBytes,
    required this.buildTags,
  });

  final String targetVersion;
  final String targetArch;
  final bool installed;
  final bool verified;
  final bool bundled;
  final String? installedVersion;
  final String? installedArch;
  final String exeSha256;
  final String zipSha256;
  final String sourceUrl;
  final int downloadSizeBytes;
  final List<String> buildTags;

  factory CoreInfo.fromJson(Map<String, dynamic> j) => CoreInfo(
    targetVersion: (j['target_version'] as String?) ?? '1.14.10',
    targetArch: (j['target_arch'] as String?) ?? 'windows/amd64',
    installed: (j['installed'] as bool?) ?? false,
    verified: (j['verified'] as bool?) ?? false,
    bundled: (j['bundled'] as bool?) ?? false,
    installedVersion: j['installed_version'] as String?,
    installedArch: j['installed_arch'] as String?,
    exeSha256: (j['exe_sha256'] as String?) ?? '',
    zipSha256: (j['zip_sha256'] as String?) ?? '',
    sourceUrl: (j['source_url'] as String?) ?? '',
    downloadSizeBytes: (j['download_size_bytes'] as num?)?.toInt() ?? 0,
    buildTags: ((j['build_tags'] as List?) ?? const [])
        .map((e) => e.toString())
        .toList(growable: false),
  );
}

class NodeMeasurement {
  const NodeMeasurement(this.ms, {this.countryCode});

  final int? ms;
  final String? countryCode;
  String? get country => countryNames[countryCode];

  static List<NodeMeasurement> parseBatch(Map<String, dynamic> json) {
    final delays = (json['delays'] as List).cast<int?>();
    // Older bridges only return delays.
    final codes = json['countries'] as List? ?? const [];
    return [
      for (final (i, ms) in delays.indexed)
        NodeMeasurement(
          ms,
          countryCode: i < codes.length ? codes[i] as String? : null,
        ),
    ];
  }
}

class NodeSummary {
  const NodeSummary({
    this.portalProfileId,
    this.portalDisplayName,
    required this.tag,
    required this.protocol,
    required this.transportSummary,
    required this.isDefault,
    required this.isSelected,
    required this.isActive,
  });

  final String? portalProfileId, portalDisplayName;
  String get displayName => portalDisplayName ?? tag;
  String get key => portalProfileId == null ? tag : 'profile:$portalProfileId';
  final String tag;
  final String protocol;
  final String transportSummary;
  final bool isDefault;
  final bool isSelected;
  final bool isActive;

  factory NodeSummary.fromJson(Map<String, dynamic> j) => NodeSummary(
    portalProfileId: j['portal']?['profile_id'] as String?,
    portalDisplayName: j['portal']?['display_name'] as String?,
    tag: (j['tag'] as String?) ?? '',
    protocol: (j['protocol'] as String?) ?? '',
    transportSummary: (j['transport_summary'] as String?) ?? '',
    isDefault: (j['is_default'] as bool?) ?? false,
    isSelected: (j['is_selected'] as bool?) ?? false,
    isActive: (j['is_active'] as bool?) ?? false,
  );
}

class RuleSourceSummary {
  const RuleSourceSummary({
    required this.tag,
    required this.format,
    required this.isRemote,
    required this.isHttp,
    this.host,
    this.urlRedacted,
    this.httpClient,
    required this.canStageEquivalently,
    this.sha256,
    this.sizeBytes,
    required this.status,
  });

  final String tag;
  final String format;
  final bool isRemote;
  final bool isHttp;
  final String? host;
  final String? urlRedacted;
  final String? httpClient;
  final bool canStageEquivalently;
  final String? sha256;
  final int? sizeBytes;
  final String status;

  factory RuleSourceSummary.fromJson(Map<String, dynamic> j) =>
      RuleSourceSummary(
        tag: (j['tag'] as String?) ?? '',
        format: (j['format'] as String?) ?? 'binary',
        isRemote: (j['is_remote'] as bool?) ?? true,
        isHttp: (j['is_http'] as bool?) ?? false,
        host: j['host'] as String?,
        urlRedacted: j['url_redacted'] as String?,
        httpClient: j['http_client'] as String?,
        canStageEquivalently: (j['can_stage_equivalently'] as bool?) ?? false,
        sha256: j['sha256'] as String?,
        sizeBytes: (j['size_bytes'] as num?)?.toInt(),
        status: (j['status'] as String?) ?? 'pending',
      );
}

class ValidationIssue {
  const ValidationIssue({
    required this.fieldPath,
    required this.blocking,
    required this.message,
  });

  final String fieldPath;
  final bool blocking;
  final String message;

  factory ValidationIssue.fromJson(Map<String, dynamic> j) => ValidationIssue(
    fieldPath: (j['field_path'] as String?) ?? '',
    blocking: (j['blocking'] as bool?) ?? true,
    message: (j['message'] as String?) ?? '',
  );
}

class ProfileSummary {
  const ProfileSummary({
    required this.id,
    required this.name,
    required this.sourceKind,
    this.sourceHost,
    required this.sourceIsHttp,
    required this.revision,
    this.lastGoodRevision,
    required this.hasRollback,
    required this.isActive,
    required this.rawSha256,
    required this.rulesReady,
    required this.checkPassed,
    required this.canActivate,
    required this.hasHttpRules,
    required this.nodeCount,
    required this.ruleSetCount,
    required this.routeRuleCount,
    required this.dnsServerCount,
    required this.httpClientCount,
    this.tunInterfaceName,
    required this.autoRoute,
    required this.strictRoute,
    this.selectorTag,
    required this.interruptExistConnections,
    this.defaultNode,
    this.preferredNode,
    this.requiresNodeSelection = false,
    required this.nodes,
    required this.ruleSources,
    required this.strippedFields,
    required this.warnings,
    required this.blockingIssues,
    required this.updatedAtMs,
  });

  final String id;
  final String name;
  final String sourceKind;
  final String? sourceHost;
  final bool sourceIsHttp;
  final int revision;
  final int? lastGoodRevision;
  final bool hasRollback;
  final bool isActive;
  final String rawSha256;
  final bool rulesReady;
  final bool checkPassed;
  final bool canActivate;
  final bool hasHttpRules;
  final int nodeCount;
  final int ruleSetCount;
  final int routeRuleCount;
  final int dnsServerCount;
  final int httpClientCount;
  final String? tunInterfaceName;
  final bool autoRoute;
  final bool strictRoute;
  final String? selectorTag;
  final bool interruptExistConnections;
  final String? defaultNode;
  final String? preferredNode;
  final bool requiresNodeSelection;
  final List<NodeSummary> nodes;

  String nodeLabel(String? tag) =>
      nodes.where((n) => n.tag == tag).firstOrNull?.displayName ?? tag ?? '—';

  final List<RuleSourceSummary> ruleSources;
  final List<String> strippedFields;
  final List<String> warnings;
  final List<ValidationIssue> blockingIssues;
  final int updatedAtMs;

  int get stagedRuleCount =>
      ruleSources.where((r) => r.status == 'staged').length;

  factory ProfileSummary.fromJson(Map<String, dynamic> j) => ProfileSummary(
    id: (j['id'] as String?) ?? '',
    name: (j['name'] as String?) ?? '',
    sourceKind: (j['source_kind'] as String?) ?? 'local_file',
    sourceHost: j['source_host'] as String?,
    sourceIsHttp: (j['source_is_http'] as bool?) ?? false,
    revision: (j['revision'] as num?)?.toInt() ?? 0,
    lastGoodRevision: (j['last_good_revision'] as num?)?.toInt(),
    hasRollback: (j['has_rollback'] as bool?) ?? false,
    isActive: (j['is_active'] as bool?) ?? false,
    rawSha256: (j['raw_sha256'] as String?) ?? '',
    rulesReady: (j['rules_ready'] as bool?) ?? false,
    checkPassed: (j['check_passed'] as bool?) ?? false,
    canActivate: (j['can_activate'] as bool?) ?? false,
    hasHttpRules: (j['has_http_rules'] as bool?) ?? false,
    nodeCount: (j['node_count'] as num?)?.toInt() ?? 0,
    ruleSetCount: (j['rule_set_count'] as num?)?.toInt() ?? 0,
    routeRuleCount: (j['route_rule_count'] as num?)?.toInt() ?? 0,
    dnsServerCount: (j['dns_server_count'] as num?)?.toInt() ?? 0,
    httpClientCount: (j['http_client_count'] as num?)?.toInt() ?? 0,
    tunInterfaceName: j['tun_interface_name'] as String?,
    autoRoute: (j['auto_route'] as bool?) ?? false,
    strictRoute: (j['strict_route'] as bool?) ?? false,
    selectorTag: j['selector_tag'] as String?,
    interruptExistConnections:
        (j['interrupt_exist_connections'] as bool?) ?? false,
    defaultNode: j['default_node'] as String?,
    preferredNode: j['preferred_node'] as String?,
    requiresNodeSelection: j['requires_node_selection'] as bool? ?? false,
    nodes: ((j['nodes'] as List?) ?? const [])
        .map((e) => NodeSummary.fromJson(e as Map<String, dynamic>))
        .toList(growable: false),
    ruleSources: ((j['rule_sources'] as List?) ?? const [])
        .map((e) => RuleSourceSummary.fromJson(e as Map<String, dynamic>))
        .toList(growable: false),
    strippedFields: ((j['stripped_fields'] as List?) ?? const [])
        .map((e) => e.toString())
        .toList(growable: false),
    warnings: ((j['warnings'] as List?) ?? const [])
        .map((e) => e.toString())
        .toList(growable: false),
    blockingIssues: ((j['blocking_issues'] as List?) ?? const [])
        .map((e) => ValidationIssue.fromJson(e as Map<String, dynamic>))
        .toList(growable: false),
    updatedAtMs: (j['updated_at_ms'] as num?)?.toInt() ?? 0,
  );
}

sealed class PortalLoginStep {
  const PortalLoginStep();

  String get candidateId;

  factory PortalLoginStep.fromJson(Map<String, dynamic> json) =>
      json['waiting_id'] == null
      ? ImportPreview.fromJson(json)
      : LoginWaiting.fromJson(json);
}

class LoginWaiting extends PortalLoginStep {
  LoginWaiting.fromJson(Map<String, dynamic> json)
    : candidateId = json['waiting_id'] as String,
      applied = json['applied'] as int,
      enabled = json['enabled'] as int,
      reason = json['reason'] as String,
      servers = (json['servers'] as Map).cast<String, String>();

  @override
  final String candidateId;
  final int applied, enabled;
  final String reason;
  final Map<String, String> servers;
}

class ImportPreview extends PortalLoginStep {
  const ImportPreview({
    required this.previewId,
    required this.suggestedName,
    required this.sourceKind,
    required this.sourceIsHttp,
    required this.rawSha256,
    required this.summary,
    required this.risks,
    required this.canStageRules,
  });

  final String previewId;
  @override
  String get candidateId => previewId;
  final String suggestedName;
  final String sourceKind;
  final bool sourceIsHttp;
  final String rawSha256;
  final ProfileSummary summary;
  final List<String> risks;
  final bool canStageRules;

  factory ImportPreview.fromJson(Map<String, dynamic> j) => ImportPreview(
    previewId: (j['preview_id'] as String?) ?? '',
    suggestedName: (j['suggested_name'] as String?) ?? '新配置',
    sourceKind: (j['source_kind'] as String?) ?? 'local_file',
    sourceIsHttp: (j['source_is_http'] as bool?) ?? false,
    rawSha256: (j['raw_sha256'] as String?) ?? '',
    summary: ProfileSummary.fromJson(j['summary'] as Map<String, dynamic>),
    risks: ((j['risks'] as List?) ?? const [])
        .map((e) => e.toString())
        .toList(growable: false),
    canStageRules: (j['can_stage_rules'] as bool?) ?? false,
  );
}

class StageResult {
  const StageResult({
    required this.stagedId,
    required this.previewId,
    required this.rawSha256,
    required this.stagedCount,
    required this.totalCount,
    required this.changedRules,
    required this.kernelCheckPassed,
    required this.kernelCheckMessage,
    required this.diffSummary,
  });

  final String stagedId;
  final String previewId;
  final String rawSha256;
  final int stagedCount;
  final int totalCount;
  final List<String> changedRules;
  final bool kernelCheckPassed;
  final String kernelCheckMessage;
  final List<String> diffSummary;

  factory StageResult.fromJson(Map<String, dynamic> j) => StageResult(
    stagedId: (j['staged_id'] as String?) ?? '',
    previewId: (j['preview_id'] as String?) ?? '',
    rawSha256: (j['raw_sha256'] as String?) ?? '',
    stagedCount: (j['staged_count'] as num?)?.toInt() ?? 0,
    totalCount: (j['total_count'] as num?)?.toInt() ?? 0,
    changedRules: ((j['changed_rules'] as List?) ?? const [])
        .map((e) => e.toString())
        .toList(growable: false),
    kernelCheckPassed: (j['kernel_check_passed'] as bool?) ?? false,
    kernelCheckMessage: (j['kernel_check_message'] as String?) ?? '',
    diffSummary: ((j['diff_summary'] as List?) ?? const [])
        .map((e) => e.toString())
        .toList(growable: false),
  );
}

class RecoveryItem {
  const RecoveryItem({
    required this.category,
    required this.identifier,
    required this.description,
    required this.ownedBySession,
    required this.modifiedExternally,
  });

  final String category;
  final String identifier;
  final String description;
  final bool ownedBySession;
  final bool modifiedExternally;

  factory RecoveryItem.fromJson(Map<String, dynamic> j) => RecoveryItem(
    category: (j['category'] as String?) ?? '',
    identifier: (j['identifier'] as String?) ?? '',
    description: (j['description'] as String?) ?? '',
    ownedBySession: (j['owned_by_session'] as bool?) ?? false,
    modifiedExternally: (j['modified_externally'] as bool?) ?? false,
  );
}

class UserPreferences {
  const UserPreferences({
    this.highContrast = false,
    this.sidebarWidth = 244.0,
    this.sidebarCollapsed = false,
    this.closeToTray = true,
    this.closeNoticeShown = false,
    this.portalAutoSave = false,
    this.portalBaseUrl = defaultPortalBaseUrl,
    this.autoReconnect = false,
    this.autoApplyConfig = true,
    this.proxyMode = ProxyMode.localProxy,
    this.localProxyRoutingMode = LocalProxyRoutingMode.rule,
    this.localProxyPort = defaultLocalProxyPort,
    this.autoSetSystemProxy = true,
    this.bypassLocalAddresses = true,
    this.ipRouting = const IpRouting(),
    this.appRouting = const AppRouting(),
    this.mobile = const MobileProxySettings(),
    this.autoCheckUpdates = true,
    this.dismissedPublicAnnouncements = const [],
  });

  final bool highContrast;
  final double sidebarWidth;
  final bool sidebarCollapsed;
  final bool closeToTray;
  final bool closeNoticeShown;
  final bool portalAutoSave;
  final String portalBaseUrl;
  final bool autoReconnect;
  final bool autoApplyConfig;
  final ProxyMode proxyMode;
  final LocalProxyRoutingMode localProxyRoutingMode;
  final int localProxyPort;
  final bool autoSetSystemProxy;
  final bool bypassLocalAddresses;
  final IpRouting ipRouting;
  final AppRouting appRouting;
  final MobileProxySettings mobile;
  final bool autoCheckUpdates;
  final List<String> dismissedPublicAnnouncements;

  UserPreferences copyWith({
    bool? highContrast,
    double? sidebarWidth,
    bool? sidebarCollapsed,
    bool? closeToTray,
    bool? closeNoticeShown,
    bool? portalAutoSave,
    String? portalBaseUrl,
    bool? autoReconnect,
    bool? autoApplyConfig,
    ProxyMode? proxyMode,
    LocalProxyRoutingMode? localProxyRoutingMode,
    int? localProxyPort,
    bool? autoSetSystemProxy,
    bool? bypassLocalAddresses,
    IpRouting? ipRouting,
    AppRouting? appRouting,
    MobileProxySettings? mobile,
    bool? autoCheckUpdates,
    List<String>? dismissedPublicAnnouncements,
  }) => UserPreferences(
    highContrast: highContrast ?? this.highContrast,
    sidebarWidth: sidebarWidth ?? this.sidebarWidth,
    sidebarCollapsed: sidebarCollapsed ?? this.sidebarCollapsed,
    closeToTray: closeToTray ?? this.closeToTray,
    closeNoticeShown: closeNoticeShown ?? this.closeNoticeShown,
    portalAutoSave: portalAutoSave ?? this.portalAutoSave,
    portalBaseUrl: portalBaseUrl ?? this.portalBaseUrl,
    autoReconnect: autoReconnect ?? this.autoReconnect,
    autoApplyConfig: autoApplyConfig ?? this.autoApplyConfig,
    proxyMode: proxyMode ?? this.proxyMode,
    localProxyRoutingMode: localProxyRoutingMode ?? this.localProxyRoutingMode,
    localProxyPort: localProxyPort ?? this.localProxyPort,
    autoSetSystemProxy: autoSetSystemProxy ?? this.autoSetSystemProxy,
    bypassLocalAddresses: bypassLocalAddresses ?? this.bypassLocalAddresses,
    ipRouting: ipRouting ?? this.ipRouting,
    appRouting: appRouting ?? this.appRouting,
    mobile: mobile ?? this.mobile,
    autoCheckUpdates: autoCheckUpdates ?? this.autoCheckUpdates,
    dismissedPublicAnnouncements:
        dismissedPublicAnnouncements ?? this.dismissedPublicAnnouncements,
  );

  Map<String, dynamic> toJson() => {
    'high_contrast': highContrast,
    'sidebar_width': sidebarWidth,
    'sidebar_collapsed': sidebarCollapsed,
    'close_to_tray': closeToTray,
    'close_notice_shown': closeNoticeShown,
    'portal_auto_save': portalAutoSave,
    'portal_base_url': portalBaseUrl == defaultPortalBaseUrl
        ? null
        : portalBaseUrl,
    'auto_reconnect': autoReconnect,
    'auto_apply_config': autoApplyConfig,
    'proxy_mode': proxyMode.wire,
    'local_proxy_routing_mode': localProxyRoutingMode.wire,
    'local_proxy_port': localProxyPort,
    'auto_set_system_proxy': autoSetSystemProxy,
    'bypass_local_addresses': bypassLocalAddresses,
    'ip_routing': ipRouting.toJson(),
    'app_routing': appRouting.toJson(),
    if (mobile != const MobileProxySettings()) 'mobile': mobile.toJson(),
    'auto_check_updates': autoCheckUpdates,
    'dismissed_public_announcements': dismissedPublicAnnouncements,
  };

  factory UserPreferences.fromJson(Map<String, dynamic> j) => UserPreferences(
    highContrast: (j['high_contrast'] as bool?) ?? false,
    sidebarWidth: (j['sidebar_width'] as num?)?.toDouble() ?? 244.0,
    sidebarCollapsed: (j['sidebar_collapsed'] as bool?) ?? false,
    closeToTray: (j['close_to_tray'] as bool?) ?? true,
    closeNoticeShown: (j['close_notice_shown'] as bool?) ?? false,
    portalAutoSave: (j['portal_auto_save'] as bool?) ?? false,
    portalBaseUrl: (j['portal_base_url'] as String?) ?? defaultPortalBaseUrl,
    autoReconnect: (j['auto_reconnect'] as bool?) ?? false,
    autoApplyConfig: (j['auto_apply_config'] as bool?) ?? true,
    proxyMode: ProxyMode.fromWire(
      (j['proxy_mode'] as String?) ?? 'local_proxy',
    ),
    localProxyRoutingMode: LocalProxyRoutingMode.fromWire(
      (j['local_proxy_routing_mode'] as String?) ?? 'rule',
    ),
    localProxyPort:
        (j['local_proxy_port'] as num?)?.toInt() ?? defaultLocalProxyPort,
    autoSetSystemProxy: (j['auto_set_system_proxy'] as bool?) ?? true,
    bypassLocalAddresses: (j['bypass_local_addresses'] as bool?) ?? true,
    ipRouting: IpRouting.fromJson(j['ip_routing'] ?? const <String, dynamic>{}),
    appRouting: AppRouting.fromJson(
      j['app_routing'] is Map<String, dynamic>
          ? j['app_routing'] as Map<String, dynamic>
          : const <String, dynamic>{},
    ),
    mobile: j['mobile'] is Map<String, dynamic>
        ? MobileProxySettings.fromJson(j['mobile'] as Map<String, dynamic>)
        : const MobileProxySettings(),
    autoCheckUpdates: (j['auto_check_updates'] as bool?) ?? true,
    dismissedPublicAnnouncements:
        ((j['dismissed_public_announcements'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
  );
}

class PlatformCapabilities {
  const PlatformCapabilities({
    this.supportsTun = true,
    this.supportsLocalProxy = true,
    this.supportsLiveSelect = true,
    this.supportsTraffic = true,
    this.canInstallCore = true,
    this.supportsTray = true,
    this.tunServiceInstalled = false,
  });

  final bool supportsTun;
  final bool supportsLocalProxy;
  final bool supportsLiveSelect;
  final bool supportsTraffic;
  final bool canInstallCore;
  final bool supportsTray;
  final bool tunServiceInstalled;

  factory PlatformCapabilities.fromJson(Map<String, dynamic> j) =>
      PlatformCapabilities(
        supportsTun: (j['supports_tun'] as bool?) ?? true,
        supportsLocalProxy: (j['supports_local_proxy'] as bool?) ?? true,
        supportsLiveSelect: (j['supports_live_select'] as bool?) ?? true,
        supportsTraffic: (j['supports_traffic'] as bool?) ?? true,
        canInstallCore: (j['can_install_core'] as bool?) ?? true,
        supportsTray: (j['supports_tray'] as bool?) ?? true,
        tunServiceInstalled: (j['tun_service_installed'] as bool?) ?? false,
      );
}

class AppSnapshot {
  const AppSnapshot({
    required this.seq,
    this.operationId,
    this.sessionId,
    required this.phase,
    required this.reachability,
    required this.core,
    this.activeProfileId,
    this.portalProfileId,
    this.runningProfile,
    required this.profiles,
    this.activeGroup,
    this.activeNode,
    this.preferredNode,
    this.activeProxyMode,
    this.activeRoutingMode,
    this.activeLocalProxyPort,
    this.activeBypassLocalAddresses,
    this.activeIpRouting,
    this.activeAppRouting,
    this.activeMobileSettings,
    this.cleanupRequired = false,
    this.systemProxyActive = false,
    required this.controlApiHealthy,
    this.connectedSinceMs,
    required this.elapsedSecs,
    this.downloadBps,
    this.uploadBps,
    this.downlinkTotal,
    this.uplinkTotal,
    this.proxyDownlinkTotal,
    this.proxyUplinkTotal,
    this.connectionsIn,
    this.connectionsOut,
    this.memoryBytes,
    this.goroutines,
    this.outletIp,
    this.outletCountryCode,
    required this.trafficHistory,
    required this.logs,
    this.startupDiagnostics = const [],
    this.lastError,
    required this.recoveryItems,
    this.recoveryCheckedAtMs,
    this.appVersion = '0.2.0',
    this.appUpdate = const AppUpdateInfo.idle(),
    required this.preferences,
    required this.capabilities,
  });

  final int seq;
  final String? operationId;
  final String? sessionId;
  final ConnectionPhase phase;
  final ReachabilityState reachability;
  final CoreInfo core;
  final String? activeProfileId;
  final String? portalProfileId;
  final ProfileSummary? runningProfile;
  final List<ProfileSummary> profiles;
  final String? activeGroup;
  final String? activeNode;
  final String? preferredNode;
  final ProxyMode? activeProxyMode;
  final LocalProxyRoutingMode? activeRoutingMode;
  final int? activeLocalProxyPort;
  final bool? activeBypassLocalAddresses;
  final IpRouting? activeIpRouting;
  final AppRouting? activeAppRouting;
  final MobileProxySettings? activeMobileSettings;
  final bool cleanupRequired;
  final bool systemProxyActive;
  final bool controlApiHealthy;
  final int? connectedSinceMs;
  final int elapsedSecs;
  final int? downloadBps;
  final int? uploadBps;
  final int? downlinkTotal;
  final int? uplinkTotal;
  final int? proxyDownlinkTotal;
  final int? proxyUplinkTotal;
  final int? connectionsIn;
  final int? connectionsOut;
  final int? memoryBytes;
  final int? goroutines;
  final String? outletIp;
  final String? outletCountryCode;
  final List<TrafficPoint> trafficHistory;
  final List<LogEntry> logs;
  final List<LogEntry> startupDiagnostics;
  final ClientError? lastError;
  final List<RecoveryItem> recoveryItems;
  final int? recoveryCheckedAtMs;
  final String appVersion;
  final AppUpdateInfo appUpdate;
  final UserPreferences preferences;
  final PlatformCapabilities capabilities;

  ProxyMode get effectiveProxyMode =>
      activeProxyMode ??
      (capabilities.supportsLocalProxy ? preferences.proxyMode : ProxyMode.tun);

  LocalProxyRoutingMode get effectiveRoutingMode =>
      activeRoutingMode ?? preferences.localProxyRoutingMode;

  int get effectiveLocalProxyPort =>
      activeLocalProxyPort ?? preferences.localProxyPort;

  bool get readyToExit =>
      !phase.isBusyStarting &&
      !phase.isConnectedOrDegraded &&
      phase != ConnectionPhase.disconnecting &&
      phase != ConnectionPhase.recoveryPending &&
      sessionId == null &&
      operationId == null &&
      runningProfile == null &&
      !cleanupRequired &&
      !systemProxyActive &&
      recoveryItems.isEmpty;

  String get exitBlockReason => recoveryItems.isNotEmpty
      ? recoveryItems.map((item) => '· ${item.description}').join('\n')
      : '网络设置仍在还原中，现在强行退出可能导致网页打不开或系统代理未关闭。';

  bool get hasPendingConfig =>
      phase == ConnectionPhase.connected &&
      (runningProfile != null ||
          (activeIpRouting != null &&
              activeIpRouting != preferences.ipRouting) ||
          (activeAppRouting != null &&
              activeAppRouting != preferences.appRouting) ||
          (activeMobileSettings != null &&
              activeMobileSettings!.requiresTunnelRestart(
                preferences.mobile,
              )) ||
          (effectiveProxyMode == ProxyMode.localProxy &&
              (effectiveLocalProxyPort != preferences.localProxyPort ||
                  (activeBypassLocalAddresses != null &&
                      activeBypassLocalAddresses !=
                          preferences.bypassLocalAddresses))));

  bool get needsTunConsent =>
      effectiveProxyMode == ProxyMode.tun && !capabilities.tunServiceInstalled;

  String get modeBadgeText => switch (effectiveProxyMode) {
    ProxyMode.tun => '全局网卡（TUN）',
    ProxyMode.localProxy =>
      '本地代理 · ${effectiveRoutingMode.shortLabel} :$effectiveLocalProxyPort',
  };

  ProfileSummary? get portalProfile {
    final portal = profiles.where((p) => p.sourceKind == 'sbm_portal');
    // Keep logout reachable when a file or subscription drives the proxy.
    return portal.where((p) => p.id == portalProfileId).firstOrNull ??
        portal.where((p) => p.id == activeProfileId).firstOrNull ??
        portal.lastOrNull;
  }

  ProfileSummary? get activeProfile => runningProfile ?? savedProfile;

  ProfileSummary? get savedProfile {
    if (activeProfileId == null) return null;
    for (final p in profiles) {
      if (p.id == activeProfileId) return p;
    }
    return null;
  }

  String get displayNodeName {
    final profile = activeProfile;
    if (activeNode == null && profile?.requiresNodeSelection == true) {
      return '请重新选择节点';
    }
    final tag = activeNode ?? preferredNode ?? profile?.defaultNode;
    return profile?.nodeLabel(tag) ?? tag ?? '—';
  }

  String get formattedElapsed {
    if (!phase.isConnectedOrDegraded) return '—';
    final h = elapsedSecs ~/ 3600;
    final m = (elapsedSecs % 3600) ~/ 60;
    final s = elapsedSecs % 60;
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(h)}:${two(m)}:${two(s)}';
  }

  AppSnapshot copyWith({
    int? seq,
    int? elapsedSecs,
    int? downloadBps,
    int? uploadBps,
    int? downlinkTotal,
    int? uplinkTotal,
    int? proxyDownlinkTotal,
    int? proxyUplinkTotal,
    int? connectionsIn,
    int? connectionsOut,
    int? memoryBytes,
    int? goroutines,
    String? outletIp,
    String? outletCountryCode,
    ReachabilityState? reachability,
    List<TrafficPoint>? trafficHistory,
    List<LogEntry>? logs,
    List<LogEntry>? startupDiagnostics,
    AppUpdateInfo? appUpdate,
    UserPreferences? preferences,
  }) => AppSnapshot(
    seq: seq ?? this.seq,
    operationId: operationId,
    sessionId: sessionId,
    phase: phase,
    reachability: reachability ?? this.reachability,
    core: core,
    activeProfileId: activeProfileId,
    portalProfileId: portalProfileId,
    runningProfile: runningProfile,
    profiles: profiles,
    activeGroup: activeGroup,
    activeNode: activeNode,
    preferredNode: preferredNode,
    activeProxyMode: activeProxyMode,
    activeRoutingMode: activeRoutingMode,
    activeLocalProxyPort: activeLocalProxyPort,
    activeBypassLocalAddresses: activeBypassLocalAddresses,
    activeIpRouting: activeIpRouting,
    activeAppRouting: activeAppRouting,
    activeMobileSettings: activeMobileSettings,
    cleanupRequired: cleanupRequired,
    systemProxyActive: systemProxyActive,
    controlApiHealthy: controlApiHealthy,
    connectedSinceMs: connectedSinceMs,
    elapsedSecs: elapsedSecs ?? this.elapsedSecs,
    downloadBps: downloadBps ?? this.downloadBps,
    uploadBps: uploadBps ?? this.uploadBps,
    downlinkTotal: downlinkTotal ?? this.downlinkTotal,
    uplinkTotal: uplinkTotal ?? this.uplinkTotal,
    proxyDownlinkTotal: proxyDownlinkTotal ?? this.proxyDownlinkTotal,
    proxyUplinkTotal: proxyUplinkTotal ?? this.proxyUplinkTotal,
    connectionsIn: connectionsIn ?? this.connectionsIn,
    connectionsOut: connectionsOut ?? this.connectionsOut,
    memoryBytes: memoryBytes ?? this.memoryBytes,
    goroutines: goroutines ?? this.goroutines,
    outletIp: outletIp ?? this.outletIp,
    outletCountryCode: outletCountryCode ?? this.outletCountryCode,
    trafficHistory: trafficHistory ?? this.trafficHistory,
    logs: logs ?? this.logs,
    startupDiagnostics: startupDiagnostics ?? this.startupDiagnostics,
    lastError: lastError,
    recoveryItems: recoveryItems,
    recoveryCheckedAtMs: recoveryCheckedAtMs,
    appVersion: appVersion,
    appUpdate: appUpdate ?? this.appUpdate,
    preferences: preferences ?? this.preferences,
    capabilities: capabilities,
  );

  factory AppSnapshot.fromJson(Map<String, dynamic> j) => AppSnapshot(
    seq: (j['seq'] as num?)?.toInt() ?? 0,
    operationId: j['operation_id'] as String?,
    sessionId: j['session_id'] as String?,
    phase: ConnectionPhase.fromWire((j['phase'] as String?) ?? 'disconnected'),
    reachability: ReachabilityState.fromWire(
      (j['reachability'] as String?) ?? 'unchecked',
    ),
    core: CoreInfo.fromJson(j['core'] as Map<String, dynamic>),
    activeProfileId: j['active_profile_id'] as String?,
    portalProfileId: j['portal_profile_id'] as String?,
    runningProfile: j['running_profile'] is Map<String, dynamic>
        ? ProfileSummary.fromJson(j['running_profile'] as Map<String, dynamic>)
        : null,
    profiles: ((j['profiles'] as List?) ?? const [])
        .map((e) => ProfileSummary.fromJson(e as Map<String, dynamic>))
        .toList(growable: false),
    activeGroup: j['active_group'] as String?,
    activeNode: j['active_node'] as String?,
    preferredNode: j['preferred_node'] as String?,
    activeProxyMode: j['active_proxy_mode'] is String
        ? ProxyMode.fromWire(j['active_proxy_mode'] as String)
        : null,
    activeRoutingMode: j['active_routing_mode'] is String
        ? LocalProxyRoutingMode.fromWire(j['active_routing_mode'] as String)
        : null,
    activeLocalProxyPort: (j['active_local_proxy_port'] as num?)?.toInt(),
    activeBypassLocalAddresses: j['active_bypass_local_addresses'] as bool?,
    activeIpRouting: j['active_ip_routing'] == null
        ? null
        : IpRouting.fromJson(j['active_ip_routing']),
    activeAppRouting: j['active_app_routing'] is Map<String, dynamic>
        ? AppRouting.fromJson(j['active_app_routing'] as Map<String, dynamic>)
        : null,
    activeMobileSettings: j['active_mobile_settings'] is Map<String, dynamic>
        ? MobileProxySettings.fromJson(
            j['active_mobile_settings'] as Map<String, dynamic>,
          )
        : null,
    cleanupRequired: (j['cleanup_required'] as bool?) ?? false,
    systemProxyActive: (j['system_proxy_active'] as bool?) ?? false,
    controlApiHealthy: (j['control_api_healthy'] as bool?) ?? false,
    connectedSinceMs: (j['connected_since_ms'] as num?)?.toInt(),
    elapsedSecs: (j['elapsed_secs'] as num?)?.toInt() ?? 0,
    downloadBps: (j['download_bps'] as num?)?.toInt(),
    uploadBps: (j['upload_bps'] as num?)?.toInt(),
    downlinkTotal: (j['downlink_total'] as num?)?.toInt(),
    uplinkTotal: (j['uplink_total'] as num?)?.toInt(),
    proxyDownlinkTotal: (j['proxy_downlink_total'] as num?)?.toInt(),
    proxyUplinkTotal: (j['proxy_uplink_total'] as num?)?.toInt(),
    connectionsIn: (j['connections_in'] as num?)?.toInt(),
    connectionsOut: (j['connections_out'] as num?)?.toInt(),
    memoryBytes: (j['memory_bytes'] as num?)?.toInt(),
    goroutines: (j['goroutines'] as num?)?.toInt(),
    outletIp: j['outlet_ip'] as String?,
    outletCountryCode: j['outlet_country_code'] as String?,
    trafficHistory: ((j['traffic_history'] as List?) ?? const [])
        .map((e) => TrafficPoint.fromJson(e as Map<String, dynamic>))
        .toList(growable: false),
    logs: ((j['logs'] as List?) ?? const [])
        .map((e) => LogEntry.fromJson(e as Map<String, dynamic>))
        .toList(growable: false),
    startupDiagnostics: ((j['startup_diagnostics'] as List?) ?? const [])
        .map((e) => LogEntry.fromJson(e as Map<String, dynamic>))
        .toList(growable: false),
    lastError: j['last_error'] is Map<String, dynamic>
        ? ClientError.fromJson(j['last_error'] as Map<String, dynamic>)
        : null,
    recoveryItems: ((j['recovery_items'] as List?) ?? const [])
        .map((e) => RecoveryItem.fromJson(e as Map<String, dynamic>))
        .toList(growable: false),
    recoveryCheckedAtMs: (j['recovery_checked_at_ms'] as num?)?.toInt(),
    appVersion: (j['app_version'] as String?) ?? '0.2.0',
    appUpdate: j['app_update'] is Map<String, dynamic>
        ? AppUpdateInfo.fromJson(j['app_update'] as Map<String, dynamic>)
        : AppUpdateInfo.idle(
            currentVersion: (j['app_version'] as String?) ?? '0.2.0',
          ),
    preferences: j['preferences'] is Map<String, dynamic>
        ? UserPreferences.fromJson(j['preferences'] as Map<String, dynamic>)
        : const UserPreferences(),
    capabilities: j['capabilities'] is Map<String, dynamic>
        ? PlatformCapabilities.fromJson(
            j['capabilities'] as Map<String, dynamic>,
          )
        : const PlatformCapabilities(),
  );

  factory AppSnapshot.empty() => const AppSnapshot(
    seq: 0,
    phase: ConnectionPhase.missingCore,
    reachability: ReachabilityState.unchecked,
    core: CoreInfo(
      targetVersion: '1.14.10',
      targetArch: 'windows/amd64',
      installed: false,
      verified: false,
      bundled: false,
      exeSha256: '',
      zipSha256:
          'd7511909646e200c4e37ca518755d9c111d890eb41db7314e88c92c5f8005a77',
      sourceUrl:
          'https://github.com/SagerNet/sing-box/releases/download/v1.14.10/sing-box-1.14.10-windows-amd64.zip',
      downloadSizeBytes: 31424990,
      buildTags: [],
    ),
    profiles: [],
    controlApiHealthy: false,
    elapsedSecs: 0,
    trafficHistory: [],
    logs: [],
    recoveryItems: [],
    preferences: UserPreferences(),
    capabilities: PlatformCapabilities(),
  );

  /// Snapshot used by generated Android/macOS shells until a platform VPN
  /// service and a portable Rust runtime are linked into the application.
  factory AppSnapshot.mobileUnavailable({
    required String platformLabel,
    String appVersion = '0.4.10',
  }) => AppSnapshot(
    seq: 0,
    phase: ConnectionPhase.disconnected,
    reachability: ReachabilityState.unchecked,
    core: CoreInfo(
      targetVersion: '—',
      targetArch: platformLabel,
      installed: false,
      verified: false,
      bundled: false,
      exeSha256: '',
      zipSha256: '',
      sourceUrl: '',
      downloadSizeBytes: 0,
      buildTags: const [],
    ),
    profiles: const [],
    controlApiHealthy: false,
    elapsedSecs: 0,
    trafficHistory: const [],
    logs: const [],
    recoveryItems: const [],
    appVersion: appVersion,
    appUpdate: AppUpdateInfo.idle(currentVersion: appVersion),
    preferences: const UserPreferences(
      closeToTray: false,
      autoSetSystemProxy: false,
    ),
    capabilities: const PlatformCapabilities(
      supportsTun: false,
      supportsLocalProxy: false,
      supportsLiveSelect: false,
      supportsTraffic: false,
      canInstallCore: false,
      supportsTray: false,
      tunServiceInstalled: false,
    ),
  );
}

class ClearAllDataResult {
  const ClearAllDataResult({
    required this.snapshot,
    required this.hadPortalSession,
    required this.portalRevoked,
  });

  final AppSnapshot snapshot;
  final bool hadPortalSession;
  final bool portalRevoked;

  factory ClearAllDataResult.fromJson(Map<String, dynamic> j) =>
      ClearAllDataResult(
        snapshot: AppSnapshot.fromJson(j['snapshot'] as Map<String, dynamic>),
        hadPortalSession: (j['had_portal_session'] as bool?) ?? false,
        portalRevoked: (j['portal_revoked'] as bool?) ?? true,
      );
}
