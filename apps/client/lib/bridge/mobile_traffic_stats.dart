import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../models/mobile_telemetry.dart';

/// Pure-Dart persistent local traffic & request statistics store for mobile.
///
/// Tracks hourly traffic buckets (total vs proxy/direct and peak speeds) plus
/// per-app, per-rule, and per-domain usage with optional privacy desensitization
/// and retention-day pruning.
class MobileTrafficStatsStore {
  MobileTrafficStatsStore(this.file);

  final File file;

  static const int _maxEntityEntries = 200;
  static const int _maxHourlyBuckets = 24 * 30;

  final Map<String, TrafficBucket> _buckets = {};
  final Map<String, TrafficEntityStat> _byApp = {};
  final Map<String, TrafficEntityStat> _byRule = {};
  final Map<String, TrafficEntityStat> _byDomain = {};

  // Per-session high-water marks to compute exact incremental byte deltas.
  int _lastSessionDownTotal = 0;
  int _lastSessionUpTotal = 0;
  final Map<String, ({int up, int down, bool direct})> _seenConnectionBytes = {};

  bool _dirty = false;
  DateTime _lastPersistedAt = DateTime.fromMillisecondsSinceEpoch(0);
  Future<void>? _saving;
  int _updatedAtMs = 0;

  Future<void> load({int retentionDays = 7}) async {
    try {
      if (!file.existsSync()) return;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) return;
      _buckets.clear();
      _byApp.clear();
      _byRule.clear();
      _byDomain.clear();
      for (final item in (decoded['buckets'] as List?) ?? const []) {
        if (item is Map<String, dynamic>) {
          final b = TrafficBucket.fromJson(item);
          if (b.bucketKey.isNotEmpty) _buckets[b.bucketKey] = b;
        }
      }
      for (final item in (decoded['by_app'] as List?) ?? const []) {
        if (item is Map<String, dynamic>) {
          final e = TrafficEntityStat.fromJson(item);
          if (e.key.isNotEmpty) _byApp[e.key] = e;
        }
      }
      for (final item in (decoded['by_rule'] as List?) ?? const []) {
        if (item is Map<String, dynamic>) {
          final e = TrafficEntityStat.fromJson(item);
          if (e.key.isNotEmpty) _byRule[e.key] = e;
        }
      }
      for (final item in (decoded['by_domain'] as List?) ?? const []) {
        if (item is Map<String, dynamic>) {
          final e = TrafficEntityStat.fromJson(item);
          if (e.key.isNotEmpty) _byDomain[e.key] = e;
        }
      }
      _updatedAtMs = (decoded['updated_at_ms'] as num?)?.toInt() ?? 0;
      prune(retentionDays: retentionDays);
    } catch (_) {
      _buckets.clear();
      _byApp.clear();
      _byRule.clear();
      _byDomain.clear();
    }
  }

  void resetSessionCounters() {
    _lastSessionDownTotal = 0;
    _lastSessionUpTotal = 0;
    _seenConnectionBytes.clear();
  }

  /// Records a 1Hz traffic sample from `StatusMessage`.
  void recordTrafficSample({
    required int timestampMs,
    required int downloadBps,
    required int uploadBps,
    required int downlinkTotal,
    required int uplinkTotal,
    required bool enabled,
    required int retentionDays,
  }) {
    if (!enabled) return;
    final deltaDown = downlinkTotal >= _lastSessionDownTotal
        ? downlinkTotal - _lastSessionDownTotal
        : downlinkTotal;
    final deltaUp = uplinkTotal >= _lastSessionUpTotal
        ? uplinkTotal - _lastSessionUpTotal
        : uplinkTotal;
    _lastSessionDownTotal = downlinkTotal;
    _lastSessionUpTotal = uplinkTotal;

    if (deltaDown <= 0 && deltaUp <= 0 && downloadBps <= 0 && uploadBps <= 0) {
      return;
    }

    final dt = DateTime.fromMillisecondsSinceEpoch(timestampMs);
    final hourStart = DateTime(dt.year, dt.month, dt.day, dt.hour);
    final key = _hourKey(hourStart);
    final prev = _buckets[key];
    _buckets[key] = TrafficBucket(
      bucketKey: key,
      timestampMs: hourStart.millisecondsSinceEpoch,
      uploadBytes: (prev?.uploadBytes ?? 0) + deltaUp,
      downloadBytes: (prev?.downloadBytes ?? 0) + deltaDown,
      proxyUploadBytes: prev?.proxyUploadBytes ?? 0,
      proxyDownloadBytes: prev?.proxyDownloadBytes ?? 0,
      peakDownloadBps: math.max(prev?.peakDownloadBps ?? 0, downloadBps),
      peakUploadBps: math.max(prev?.peakUploadBps ?? 0, uploadBps),
    );
    _updatedAtMs = timestampMs;
    _dirty = true;
    prune(retentionDays: retentionDays, nowMs: timestampMs);
    _maybeScheduleSave();
  }

  /// Records incremental byte deltas from live connection snapshots so per-App,
  /// per-Rule, per-Domain, and proxy-vs-direct usage stay accurate.
  ({int proxyUpDelta, int proxyDownDelta}) recordConnections({
    required List<LiveConnection> connections,
    required int timestampMs,
    required bool enabled,
    required bool desensitize,
    required int retentionDays,
  }) {
    if (!enabled || connections.isEmpty) {
      return (proxyUpDelta: 0, proxyDownDelta: 0);
    }

    var proxyUpDelta = 0;
    var proxyDownDelta = 0;
    final activeIds = <String>{};

    for (final conn in connections) {
      if (conn.id.isEmpty) continue;
      activeIds.add(conn.id);
      final prev = _seenConnectionBytes[conn.id];
      final isNew = prev == null;
      final upDelta = prev == null
          ? conn.uplinkTotal
          : (conn.uplinkTotal >= prev.up ? conn.uplinkTotal - prev.up : 0);
      final downDelta = prev == null
          ? conn.downlinkTotal
          : (conn.downlinkTotal >= prev.down
                ? conn.downlinkTotal - prev.down
                : 0);
      _seenConnectionBytes[conn.id] = (
        up: conn.uplinkTotal,
        down: conn.downlinkTotal,
        direct: conn.isDirect,
      );

      if (!isNew && upDelta == 0 && downDelta == 0) continue;

      final bytes = upDelta + downDelta;
      final isDirect = conn.isDirect;
      if (!isDirect) {
        proxyUpDelta += upDelta;
        proxyDownDelta += downDelta;
      }

      final appKey = conn.packageName.isNotEmpty ? conn.packageName : 'system';
      final appLabel = conn.appName.isNotEmpty
          ? conn.appName
          : (conn.packageName.isNotEmpty ? conn.packageName : '系统 / 未知应用');
      _accumulate(
        _byApp,
        key: appKey,
        label: appLabel,
        upDelta: upDelta,
        downDelta: downDelta,
        hitDelta: isNew ? 1 : 0,
        proxyDelta: isDirect ? 0 : bytes,
        directDelta: isDirect ? bytes : 0,
        timestampMs: timestampMs,
      );

      final ruleKey = conn.rule.isNotEmpty
          ? conn.rule
          : (conn.outbound.isNotEmpty ? 'final:${conn.outbound}' : 'final');
      _accumulate(
        _byRule,
        key: ruleKey,
        label: ruleKey,
        upDelta: upDelta,
        downDelta: downDelta,
        hitDelta: isNew ? 1 : 0,
        proxyDelta: isDirect ? 0 : bytes,
        directDelta: isDirect ? bytes : 0,
        timestampMs: timestampMs,
      );

      final rawHost = conn.displayHost;
      if (rawHost.isNotEmpty) {
        final hostKey = desensitize ? desensitizeHost(rawHost) : rawHost;
        _accumulate(
          _byDomain,
          key: hostKey,
          label: hostKey,
          upDelta: upDelta,
          downDelta: downDelta,
          hitDelta: isNew ? 1 : 0,
          proxyDelta: isDirect ? 0 : bytes,
          directDelta: isDirect ? bytes : 0,
          timestampMs: timestampMs,
        );
      }
      _dirty = true;
    }

    // Keep high-water map bounded.
    if (_seenConnectionBytes.length > 1000) {
      _seenConnectionBytes.removeWhere((k, _) => !activeIds.contains(k));
    }

    if (proxyUpDelta > 0 || proxyDownDelta > 0) {
      final dt = DateTime.fromMillisecondsSinceEpoch(timestampMs);
      final hourStart = DateTime(dt.year, dt.month, dt.day, dt.hour);
      final key = _hourKey(hourStart);
      final prev = _buckets[key];
      final nextUp = (prev?.uploadBytes ?? 0);
      final nextDown = (prev?.downloadBytes ?? 0);
      final nextProxyUp = math.min(
        math.max(nextUp, (prev?.proxyUploadBytes ?? 0) + proxyUpDelta),
        (prev?.proxyUploadBytes ?? 0) + proxyUpDelta,
      );
      final nextProxyDown = math.min(
        math.max(nextDown, (prev?.proxyDownloadBytes ?? 0) + proxyDownDelta),
        (prev?.proxyDownloadBytes ?? 0) + proxyDownDelta,
      );
      _buckets[key] = TrafficBucket(
        bucketKey: key,
        timestampMs: hourStart.millisecondsSinceEpoch,
        uploadBytes: math.max(nextUp, nextProxyUp),
        downloadBytes: math.max(nextDown, nextProxyDown),
        proxyUploadBytes: nextProxyUp,
        proxyDownloadBytes: nextProxyDown,
        peakDownloadBps: prev?.peakDownloadBps ?? 0,
        peakUploadBps: prev?.peakUploadBps ?? 0,
      );
      _updatedAtMs = timestampMs;
      _dirty = true;
    }

    if (_dirty) {
      prune(retentionDays: retentionDays, nowMs: timestampMs);
      _maybeScheduleSave();
    }
    return (proxyUpDelta: proxyUpDelta, proxyDownDelta: proxyDownDelta);
  }

  /// Masks subdomains/host octets for privacy when `desensitizeStats` is on.
  static String desensitizeHost(String host) {
    final trimmed = host.trim().toLowerCase();
    final ip = InternetAddress.tryParse(trimmed);
    if (ip != null) {
      if (ip.type == InternetAddressType.IPv4) {
        final parts = trimmed.split('.');
        if (parts.length == 4) return '${parts[0]}.${parts[1]}.*.*';
      } else {
        final parts = trimmed.split(':');
        if (parts.length >= 2) return '${parts[0]}:${parts[1]}::*';
      }
      return '*';
    }
    final labels = trimmed.split('.');
    if (labels.length <= 2) return trimmed;
    return '*.${labels[labels.length - 2]}.${labels[labels.length - 1]}';
  }

  void _accumulate(
    Map<String, TrafficEntityStat> table, {
    required String key,
    required String label,
    required int upDelta,
    required int downDelta,
    required int hitDelta,
    required int proxyDelta,
    required int directDelta,
    required int timestampMs,
  }) {
    final prev = table[key];
    table[key] = TrafficEntityStat(
      key: key,
      label: prev?.label.isNotEmpty == true ? prev!.label : label,
      uploadBytes: (prev?.uploadBytes ?? 0) + upDelta,
      downloadBytes: (prev?.downloadBytes ?? 0) + downDelta,
      hits: (prev?.hits ?? 0) + hitDelta,
      proxyBytes: (prev?.proxyBytes ?? 0) + proxyDelta,
      directBytes: (prev?.directBytes ?? 0) + directDelta,
      lastSeenMs: timestampMs,
    );
  }

  void prune({required int retentionDays, int? nowMs}) {
    final cutoff =
        (nowMs ?? DateTime.now().millisecondsSinceEpoch) -
        retentionDays.clamp(1, 30) * 86400 * 1000;
    _buckets.removeWhere((_, b) => b.timestampMs < cutoff);
    if (_buckets.length > _maxHourlyBuckets) {
      final sorted = _buckets.values.toList()
        ..sort((a, b) => a.timestampMs.compareTo(b.timestampMs));
      for (var i = 0; i < sorted.length - _maxHourlyBuckets; i++) {
        _buckets.remove(sorted[i].bucketKey);
      }
    }
    _trimEntityMap(_byApp, cutoff);
    _trimEntityMap(_byRule, cutoff);
    _trimEntityMap(_byDomain, cutoff);
  }

  void _trimEntityMap(Map<String, TrafficEntityStat> table, int cutoffMs) {
    table.removeWhere((_, e) => e.lastSeenMs > 0 && e.lastSeenMs < cutoffMs);
    if (table.length <= _maxEntityEntries) return;
    final sorted = table.values.toList()
      ..sort((a, b) => b.totalBytes.compareTo(a.totalBytes));
    table
      ..clear()
      ..addEntries(
        sorted.take(_maxEntityEntries).map((e) => MapEntry(e.key, e)),
      );
  }

  TrafficStatsSnapshot snapshot({
    required bool enabled,
    required int retentionDays,
  }) {
    final buckets = _buckets.values.toList()
      ..sort((a, b) => a.timestampMs.compareTo(b.timestampMs));
    var totalUp = 0;
    var totalDown = 0;
    var proxyUp = 0;
    var proxyDown = 0;
    for (final b in buckets) {
      totalUp += b.uploadBytes;
      totalDown += b.downloadBytes;
      proxyUp += b.proxyUploadBytes;
      proxyDown += b.proxyDownloadBytes;
    }
    List<TrafficEntityStat> top(Map<String, TrafficEntityStat> map) {
      final list = map.values.toList()
        ..sort((a, b) => b.totalBytes.compareTo(a.totalBytes));
      return List<TrafficEntityStat>.unmodifiable(list.take(50));
    }

    return TrafficStatsSnapshot(
      enabled: enabled,
      retentionDays: retentionDays,
      totalUploadBytes: totalUp,
      totalDownloadBytes: totalDown,
      proxyUploadBytes: proxyUp,
      proxyDownloadBytes: proxyDown,
      hourlyBuckets: List<TrafficBucket>.unmodifiable(buckets),
      byApp: top(_byApp),
      byRule: top(_byRule),
      byDomain: top(_byDomain),
      updatedAtMs: _updatedAtMs,
    );
  }

  void _maybeScheduleSave() {
    final now = DateTime.now();
    if (now.difference(_lastPersistedAt) < const Duration(seconds: 15)) return;
    _lastPersistedAt = now;
    unawaited(save());
  }

  Future<void> save() async {
    final inFlight = _saving;
    if (inFlight != null) await inFlight;
    if (!_dirty) return;
    _dirty = false;
    final work = _writeToDisk();
    _saving = work;
    try {
      await work;
    } finally {
      if (identical(_saving, work)) _saving = null;
    }
  }

  Future<void> _writeToDisk() async {
    try {
      await file.parent.create(recursive: true);
      final payload = {
        'updated_at_ms': _updatedAtMs,
        'buckets': [for (final b in _buckets.values) b.toJson()],
        'by_app': [for (final e in _byApp.values) e.toJson()],
        'by_rule': [for (final e in _byRule.values) e.toJson()],
        'by_domain': [for (final e in _byDomain.values) e.toJson()],
      };
      await file.writeAsString(jsonEncode(payload), flush: true);
    } catch (_) {}
  }

  Future<void> clear() async {
    final inFlight = _saving;
    if (inFlight != null) await inFlight;
    _buckets.clear();
    _byApp.clear();
    _byRule.clear();
    _byDomain.clear();
    resetSessionCounters();
    _updatedAtMs = 0;
    _dirty = false;
    try {
      if (file.existsSync()) await file.delete();
    } catch (_) {}
  }

  String _hourKey(DateTime dt) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${dt.year}-${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}';
  }
}
