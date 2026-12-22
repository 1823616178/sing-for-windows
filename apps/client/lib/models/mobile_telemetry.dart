import 'dart:typed_data';

import 'country_names.dart';

/// Metadata for an installed Android application used in Per-App Proxy and rules.
class InstalledAppInfo {
  const InstalledAppInfo({
    required this.packageName,
    required this.appName,
    required this.isSystem,
    this.isRemoved = false,
  });

  final String packageName;
  final String appName;
  final bool isSystem;
  final bool isRemoved;

  factory InstalledAppInfo.fromMap(Map<Object?, Object?> map) =>
      InstalledAppInfo(
        packageName: map['packageName']?.toString() ?? '',
        appName: map['appName']?.toString() ?? '',
        isSystem: map['isSystem'] == true,
      );
}

class InstalledAppsResult {
  const InstalledAppsResult({
    required this.apps,
    required this.permissionRestricted,
  });

  final List<InstalledAppInfo> apps;
  final bool permissionRestricted;
}

/// A real-time connection reported by libbox CommandConnections or Clash API.
class LiveConnection {
  const LiveConnection({
    required this.id,
    this.inbound = '',
    this.network = 'tcp',
    this.source = '',
    this.destination = '',
    this.domain = '',
    this.protocol = '',
    this.createdAtMs = 0,
    this.closedAtMs = 0,
    this.uplinkBps = 0,
    this.downlinkBps = 0,
    this.uplinkTotal = 0,
    this.downlinkTotal = 0,
    this.rule = '',
    this.outbound = '',
    this.outboundType = '',
    this.chains = const [],
    this.packageName = '',
    this.appName = '',
    this.uid = -1,
  });

  final String id;
  final String inbound;
  final String network;
  final String source;
  final String destination;
  final String domain;
  final String protocol;
  final int createdAtMs;
  final int closedAtMs;
  final int uplinkBps;
  final int downlinkBps;
  final int uplinkTotal;
  final int downlinkTotal;
  final String rule;
  final String outbound;
  final String outboundType;
  final List<String> chains;
  final String packageName;
  final String appName;
  final int uid;

  bool get isActive => closedAtMs == 0;

  bool get isDirect =>
      outboundType.toLowerCase() == 'direct' ||
      outbound.toLowerCase().contains('direct') ||
      chains.any((c) => c.toLowerCase() == 'direct');

  bool get isBlocked =>
      outboundType.toLowerCase() == 'block' ||
      outbound.toLowerCase() == 'reject' ||
      outbound.toLowerCase() == 'block';

  String get displayHost {
    if (domain.isNotEmpty) return domain;
    return destinationHost;
  }

  String get destinationHost {
    if (destination.isEmpty) return '';
    if (destination.startsWith('[')) {
      final end = destination.indexOf(']');
      if (end > 1) return destination.substring(1, end);
    }
    final colon = destination.lastIndexOf(':');
    if (colon > 0 && !destination.substring(0, colon).contains(':')) {
      return destination.substring(0, colon);
    }
    return destination;
  }

  int? get destinationPort {
    final colon = destination.lastIndexOf(':');
    if (colon < 0 || colon >= destination.length - 1) return null;
    return int.tryParse(destination.substring(colon + 1));
  }

  String get displayTarget {
    final port = destinationPort;
    final host = displayHost;
    if (host.isEmpty) return destination;
    return port == null ? host : '$host:$port';
  }

  String get chainSummary =>
      chains.isEmpty ? outbound : chains.reversed.join(' → ');

  factory LiveConnection.fromMap(Map<Object?, Object?> map) => LiveConnection(
    id: map['id']?.toString() ?? '',
    inbound: map['inbound']?.toString() ?? '',
    network: map['network']?.toString() ?? 'tcp',
    source: map['source']?.toString() ?? '',
    destination: map['destination']?.toString() ?? '',
    domain: map['domain']?.toString() ?? '',
    protocol: map['protocol']?.toString() ?? '',
    createdAtMs: (map['createdAtMs'] as num?)?.toInt() ?? 0,
    closedAtMs: (map['closedAtMs'] as num?)?.toInt() ?? 0,
    uplinkBps: (map['uplinkBps'] as num?)?.toInt() ?? 0,
    downlinkBps: (map['downlinkBps'] as num?)?.toInt() ?? 0,
    uplinkTotal: (map['uplinkTotal'] as num?)?.toInt() ?? 0,
    downlinkTotal: (map['downlinkTotal'] as num?)?.toInt() ?? 0,
    rule: map['rule']?.toString() ?? '',
    outbound: map['outbound']?.toString() ?? '',
    outboundType: map['outboundType']?.toString() ?? '',
    chains: ((map['chains'] as List?) ?? const [])
        .map((e) => e.toString())
        .where((e) => e.isNotEmpty)
        .toList(growable: false),
    packageName: map['packageName']?.toString() ?? '',
    appName: map['appName']?.toString() ?? '',
    uid: (map['uid'] as num?)?.toInt() ?? -1,
  );

  /// Parses a Clash API `/connections` entry.
  factory LiveConnection.fromClashApi(Map<String, dynamic> map) {
    final meta = map['metadata'] is Map
        ? Map<String, dynamic>.from(map['metadata'] as Map)
        : const <String, dynamic>{};
    final destIp = meta['destinationIP']?.toString() ?? '';
    final destPort = meta['destinationPort']?.toString() ?? '';
    final srcIp = meta['sourceIP']?.toString() ?? '';
    final srcPort = meta['sourcePort']?.toString() ?? '';
    final chains = ((map['chains'] as List?) ?? const [])
        .map((e) => e.toString())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
    final rawRule = map['rule']?.toString() ?? '';
    final payload = map['rulePayload']?.toString() ?? '';
    final ruleLabel = payload.isNotEmpty && !rawRule.contains(payload)
        ? '$rawRule($payload)'
        : rawRule;
    final startStr = map['start']?.toString() ?? '';
    final createdAtMs =
        DateTime.tryParse(startStr)?.millisecondsSinceEpoch ?? 0;
    final pkg = (meta['packageName']?.toString().isNotEmpty == true)
        ? meta['packageName'].toString()
        : (meta['processPath']?.toString() ?? '');
    return LiveConnection(
      id: map['id']?.toString() ?? '',
      inbound: meta['type']?.toString() ?? '',
      network: meta['network']?.toString() ?? 'tcp',
      source: srcPort.isNotEmpty ? '$srcIp:$srcPort' : srcIp,
      destination: destPort.isNotEmpty ? '$destIp:$destPort' : destIp,
      domain: meta['host']?.toString() ?? '',
      protocol: meta['dnsMode']?.toString() ?? '',
      createdAtMs: createdAtMs,
      closedAtMs: 0,
      uplinkTotal: (map['upload'] as num?)?.toInt() ?? 0,
      downlinkTotal: (map['download'] as num?)?.toInt() ?? 0,
      rule: ruleLabel,
      outbound: chains.isNotEmpty ? chains.first : '',
      chains: chains,
      packageName: pkg,
    );
  }
}

/// Offline / live route diagnosis result for testing how a request will be routed.
class RouteDiagnosisResult {
  const RouteDiagnosisResult({
    required this.inputSummary,
    required this.clashMode,
    required this.matchedRule,
    required this.matchedDetail,
    required this.outbound,
    required this.isFinalFallback,
    this.notes = const [],
  });

  final String inputSummary;
  final String clashMode;
  final String matchedRule;
  final String matchedDetail;
  final String outbound;
  final bool isFinalFallback;
  final List<String> notes;
}

/// Aggregated traffic bucket for historical statistics charts.
class TrafficBucket {
  const TrafficBucket({
    required this.bucketKey,
    required this.timestampMs,
    this.uploadBytes = 0,
    this.downloadBytes = 0,
    this.proxyUploadBytes = 0,
    this.proxyDownloadBytes = 0,
    this.peakDownloadBps = 0,
    this.peakUploadBps = 0,
  });

  final String bucketKey;
  final int timestampMs;
  final int uploadBytes;
  final int downloadBytes;
  final int proxyUploadBytes;
  final int proxyDownloadBytes;
  final int peakDownloadBps;
  final int peakUploadBps;

  int get totalBytes => uploadBytes + downloadBytes;
  int get proxyTotalBytes => proxyUploadBytes + proxyDownloadBytes;
  int get directTotalBytes =>
      (totalBytes - proxyTotalBytes).clamp(0, totalBytes);

  Map<String, dynamic> toJson() => {
    'bucket_key': bucketKey,
    'timestamp_ms': timestampMs,
    'upload_bytes': uploadBytes,
    'download_bytes': downloadBytes,
    'proxy_upload_bytes': proxyUploadBytes,
    'proxy_download_bytes': proxyDownloadBytes,
    'peak_download_bps': peakDownloadBps,
    'peak_upload_bps': peakUploadBps,
  };

  factory TrafficBucket.fromJson(Map<String, dynamic> j) => TrafficBucket(
    bucketKey: (j['bucket_key'] as String?) ?? '',
    timestampMs: (j['timestamp_ms'] as num?)?.toInt() ?? 0,
    uploadBytes: (j['upload_bytes'] as num?)?.toInt() ?? 0,
    downloadBytes: (j['download_bytes'] as num?)?.toInt() ?? 0,
    proxyUploadBytes: (j['proxy_upload_bytes'] as num?)?.toInt() ?? 0,
    proxyDownloadBytes: (j['proxy_download_bytes'] as num?)?.toInt() ?? 0,
    peakDownloadBps: (j['peak_download_bps'] as num?)?.toInt() ?? 0,
    peakUploadBps: (j['peak_upload_bps'] as num?)?.toInt() ?? 0,
  );
}

class TrafficEntityStat {
  const TrafficEntityStat({
    required this.key,
    required this.label,
    this.uploadBytes = 0,
    this.downloadBytes = 0,
    this.hits = 0,
    this.proxyBytes = 0,
    this.directBytes = 0,
    this.lastSeenMs = 0,
  });

  final String key;
  final String label;
  final int uploadBytes;
  final int downloadBytes;
  final int hits;
  final int proxyBytes;
  final int directBytes;
  final int lastSeenMs;

  int get totalBytes => uploadBytes + downloadBytes;

  Map<String, dynamic> toJson() => {
    'key': key,
    'label': label,
    'upload_bytes': uploadBytes,
    'download_bytes': downloadBytes,
    'hits': hits,
    'proxy_bytes': proxyBytes,
    'direct_bytes': directBytes,
    'last_seen_ms': lastSeenMs,
  };

  factory TrafficEntityStat.fromJson(Map<String, dynamic> j) =>
      TrafficEntityStat(
        key: (j['key'] as String?) ?? '',
        label: (j['label'] as String?) ?? '',
        uploadBytes: (j['upload_bytes'] as num?)?.toInt() ?? 0,
        downloadBytes: (j['download_bytes'] as num?)?.toInt() ?? 0,
        hits: (j['hits'] as num?)?.toInt() ?? 0,
        proxyBytes: (j['proxy_bytes'] as num?)?.toInt() ?? 0,
        directBytes: (j['direct_bytes'] as num?)?.toInt() ?? 0,
        lastSeenMs: (j['last_seen_ms'] as num?)?.toInt() ?? 0,
      );
}

class TrafficStatsSnapshot {
  const TrafficStatsSnapshot({
    this.enabled = true,
    this.retentionDays = 7,
    this.totalUploadBytes = 0,
    this.totalDownloadBytes = 0,
    this.proxyUploadBytes = 0,
    this.proxyDownloadBytes = 0,
    this.hourlyBuckets = const [],
    this.byApp = const [],
    this.byRule = const [],
    this.byDomain = const [],
    this.updatedAtMs = 0,
  });

  final bool enabled;
  final int retentionDays;
  final int totalUploadBytes;
  final int totalDownloadBytes;
  final int proxyUploadBytes;
  final int proxyDownloadBytes;
  final List<TrafficBucket> hourlyBuckets;
  final List<TrafficEntityStat> byApp;
  final List<TrafficEntityStat> byRule;
  final List<TrafficEntityStat> byDomain;
  final int updatedAtMs;

  int get totalBytes => totalUploadBytes + totalDownloadBytes;
  int get proxyTotalBytes => proxyUploadBytes + proxyDownloadBytes;
  int get directTotalBytes =>
      (totalBytes - proxyTotalBytes).clamp(0, totalBytes);
}

class MobileSystemStatus {
  const MobileSystemStatus({
    this.ignoringBatteryOptimizations = true,
    this.activeWifiSsid = '',
    this.excludeFromRecents = false,
    this.androidSdkInt = 0,
    this.supported = false,
  });

  final bool ignoringBatteryOptimizations;
  final String activeWifiSsid;
  final bool excludeFromRecents;
  final int androidSdkInt;
  final bool supported;

  factory MobileSystemStatus.fromMap(Map<String, dynamic> map) =>
      MobileSystemStatus(
        ignoringBatteryOptimizations:
            map['ignoringBatteryOptimizations'] == true,
        activeWifiSsid: map['activeWifiSsid']?.toString() ?? '',
        excludeFromRecents: map['excludeFromRecents'] == true,
        androidSdkInt: (map['androidSdkInt'] as num?)?.toInt() ?? 0,
        supported: true,
      );
}

class OutletIpInfo {
  const OutletIpInfo({required this.ip, this.countryCode});

  final String ip;
  final String? countryCode;

  String? get countryName =>
      countryCode == null ? null : countryNames[countryCode!.toUpperCase()];

  String get displayLabel {
    final cn = countryName;
    if (cn != null && cn.isNotEmpty) return '$cn · $ip';
    if (countryCode != null && countryCode!.isNotEmpty) {
      return '${countryCode!.toUpperCase()} · $ip';
    }
    return ip;
  }
}

/// Formats a byte count into human-readable B / KiB / MiB / GiB.
String formatByteSize(int? bytes) {
  if (bytes == null) return '—';
  const kib = 1024.0;
  const mib = kib * 1024.0;
  const gib = mib * 1024.0;
  if (bytes >= gib) return '${(bytes / gib).toStringAsFixed(2)} GiB';
  if (bytes >= mib) return '${(bytes / mib).toStringAsFixed(1)} MiB';
  if (bytes >= kib) return '${(bytes / kib).toStringAsFixed(1)} KiB';
  return '$bytes B';
}

typedef AppIconBytes = Uint8List;
