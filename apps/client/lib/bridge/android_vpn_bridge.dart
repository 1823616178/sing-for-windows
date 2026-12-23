import 'dart:io';

import 'package:flutter/services.dart';

import '../models/mobile_telemetry.dart';

/// Typed boundary for Android's VpnService, libbox telemetry, Per-App Proxy,
/// live connections, Quick Settings sync, and OS power/task helpers.
class AndroidVpnBridge {
  AndroidVpnBridge({MethodChannel? channel, EventChannel? eventChannel})
    : _channel = channel ?? const MethodChannel(_channelName),
      _eventChannel = eventChannel ?? const EventChannel(_eventChannelName);

  static const _channelName = 'dev.chengliu.chengliu/vpn';
  static const _eventChannelName = 'dev.chengliu.chengliu/vpn_events';

  final MethodChannel _channel;
  final EventChannel _eventChannel;

  bool get isSupported => Platform.isAndroid;

  Stream<Map<String, dynamic>> events() {
    if (!isSupported) return const Stream.empty();
    return _eventChannel.receiveBroadcastStream().map((raw) {
      if (raw is Map) {
        return raw.map((key, value) => MapEntry(key.toString(), value));
      }
      return const <String, dynamic>{};
    });
  }

  Future<AndroidVpnStatus> status() async {
    if (!isSupported) return const AndroidVpnStatus.unsupported();
    final raw = await _channel.invokeMapMethod<String, dynamic>('status');
    return AndroidVpnStatus.fromMap(raw ?? const {});
  }

  Future<bool> requestPermission() async {
    if (!isSupported) return false;
    return (await _channel.invokeMethod<bool>('requestPermission')) ?? false;
  }

  Future<bool> requestNotificationPermission() async {
    if (!isSupported) return true;
    return (await _channel.invokeMethod<bool>(
          'requestNotificationPermission',
        )) ??
        true;
  }

  Future<AndroidVpnStatus> start({
    String? configPath,
    String? profileName,
    String? activeNode,
    String? routingMode,
    bool allowBypass = false,
    bool excludeSelf = true,
    bool wakeLock = false,
    bool showNotificationSpeed = true,
    bool autoConnectAtBoot = false,
    List<String> allowedAutomationPackages = const [],
  }) async {
    if (!isSupported) return const AndroidVpnStatus.unsupported();
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'start',
      <String, dynamic>{
        'configPath': configPath,
        'profileName': profileName,
        'activeNode': activeNode,
        'routingMode': routingMode,
        'allowBypass': allowBypass,
        'excludeSelf': excludeSelf,
        'wakeLock': wakeLock,
        'showNotificationSpeed': showNotificationSpeed,
        'autoConnectAtBoot': autoConnectAtBoot,
        'allowedAutomationPackages': allowedAutomationPackages,
      },
    );
    return AndroidVpnStatus.fromMap(raw ?? const {});
  }

  Future<AndroidVpnStatus> stop() async {
    if (!isSupported) return const AndroidVpnStatus.unsupported();
    final raw = await _channel.invokeMapMethod<String, dynamic>('stop');
    return AndroidVpnStatus.fromMap(raw ?? const {});
  }

  Future<({bool ok, String? selected, String? message})> selectOutbound({
    required String groupTag,
    required String outboundTag,
  }) async {
    if (!isSupported) {
      return (ok: false, selected: null, message: '当前平台不支持 Android VPN');
    }
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'selectOutbound',
      <String, dynamic>{'groupTag': groupTag, 'outboundTag': outboundTag},
    );
    final map = raw ?? const <String, dynamic>{};
    return (
      ok: map['ok'] == true,
      selected: map['selected'] as String?,
      message: map['message'] as String?,
    );
  }

  Future<({bool ok, String? mode, String? message})> setClashMode(
    String mode,
  ) async {
    if (!isSupported) {
      return (ok: false, mode: null, message: '当前平台不支持 Android VPN');
    }
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'setClashMode',
      <String, dynamic>{'mode': mode},
    );
    final map = raw ?? const <String, dynamic>{};
    return (
      ok: map['ok'] == true,
      mode: map['mode'] as String?,
      message: map['message'] as String?,
    );
  }

  Future<({bool ok, String? message})> resetNetwork() async {
    if (!isSupported) {
      return (ok: false, message: '当前平台不支持 Android VPN');
    }
    final raw = await _channel.invokeMapMethod<String, dynamic>('resetNetwork');
    final map = raw ?? const <String, dynamic>{};
    return (ok: map['ok'] == true, message: map['message'] as String?);
  }

  Future<bool> closeConnection(String id) async {
    if (!isSupported) return false;
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'closeConnection',
      <String, dynamic>{'id': id},
    );
    return raw?['ok'] == true;
  }

  Future<bool> closeAllConnections() async {
    if (!isSupported) return false;
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'closeAllConnections',
    );
    return raw?['ok'] == true;
  }

  Future<void> setAppInForeground(bool foreground) async {
    if (!isSupported) return;
    await _channel.invokeMethod<bool>('setAppInForeground', <String, dynamic>{
      'foreground': foreground,
    });
  }

  Future<void> setConnectionsWatching(bool watching) async {
    if (!isSupported) return;
    await _channel.invokeMethod<bool>(
      'setConnectionsWatching',
      <String, dynamic>{'watching': watching},
    );
  }

  Future<List<LiveConnection>> getConnectionsSnapshot() async {
    if (!isSupported) return const [];
    final raw = await _channel.invokeListMethod<dynamic>(
      'getConnectionsSnapshot',
    );
    if (raw == null) return const [];
    return raw
        .whereType<Map>()
        .map(LiveConnection.fromMap)
        .toList(growable: false);
  }

  Future<InstalledAppsResult> listInstalledApps() async {
    if (!isSupported) {
      return const InstalledAppsResult(apps: [], permissionRestricted: false);
    }
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'listInstalledApps',
    );
    final map = raw ?? const <String, dynamic>{};
    final apps = ((map['apps'] as List?) ?? const [])
        .whereType<Map>()
        .map(InstalledAppInfo.fromMap)
        .where((a) => a.packageName.isNotEmpty)
        .toList(growable: false);
    return InstalledAppsResult(
      apps: apps,
      permissionRestricted: map['permissionRestricted'] == true,
    );
  }

  Future<Uint8List?> getAppIcon(String packageName) async {
    if (!isSupported || packageName.isEmpty) return null;
    return _channel.invokeMethod<Uint8List>('getAppIcon', <String, dynamic>{
      'packageName': packageName,
    });
  }

  Future<MobileSystemStatus> getSystemStatus() async {
    if (!isSupported) return const MobileSystemStatus();
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'getSystemStatus',
    );
    return MobileSystemStatus.fromMap(raw ?? const {});
  }

  Future<bool> setExcludeFromRecents(bool exclude) async {
    if (!isSupported) return false;
    return (await _channel.invokeMethod<bool>(
          'setExcludeFromRecents',
          <String, dynamic>{'exclude': exclude},
        )) ??
        false;
  }

  Future<bool> requestIgnoreBatteryOptimizations() async {
    if (!isSupported) return false;
    return (await _channel.invokeMethod<bool>(
          'requestIgnoreBatteryOptimizations',
        )) ??
        false;
  }

  Future<bool> openAppSettings() async {
    if (!isSupported) return false;
    return (await _channel.invokeMethod<bool>('openAppSettings')) ?? false;
  }

  Future<void> updateAutomationConfig({
    required bool autoConnectAtBoot,
    required List<String> allowedAutomationPackages,
  }) async {
    if (!isSupported) return;
    await _channel.invokeMethod<bool>(
      'updateAutomationConfig',
      <String, dynamic>{
        'autoConnectAtBoot': autoConnectAtBoot,
        'allowedAutomationPackages': allowedAutomationPackages,
      },
    );
  }

  Future<void> clearLogs() async {
    if (!isSupported) return;
    await _channel.invokeMethod<bool>('clearLogs');
  }

  Future<({bool ok, String? message})> checkConfig(String configJson) async {
    if (!isSupported) return (ok: true, message: null);
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'checkConfig',
      <String, dynamic>{'configJson': configJson},
    );
    final map = raw ?? const <String, dynamic>{};
    return (ok: map['ok'] == true, message: map['message'] as String?);
  }

  Future<OutletIpInfo?> probeOutletIp() async {
    if (!isSupported) return null;
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'probeOutletIp',
    );
    if (raw == null || raw['ok'] != true) return null;
    final ip = raw['ip']?.toString().trim() ?? '';
    if (ip.isEmpty) return null;
    final country = raw['countryCode']?.toString().trim();
    return OutletIpInfo(
      ip: ip,
      countryCode: (country == null || country.isEmpty) ? null : country,
    );
  }

  Future<bool> openUrl(String url) async {
    if (!isSupported) return false;
    return (await _channel.invokeMethod<bool>('openUrl', <String, dynamic>{
          'url': url,
        })) ??
        false;
  }

  Future<({bool launched, bool needsPermission, String? message})> installApk(
    String apkPath,
  ) async {
    if (!isSupported) {
      return (launched: false, needsPermission: false, message: '当前平台不支持安装 APK');
    }
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'installApk',
      <String, dynamic>{'apkPath': apkPath},
    );
    final map = raw ?? const <String, dynamic>{};
    return (
      launched: map['launched'] == true,
      needsPermission: map['needsPermission'] == true,
      message: map['message'] as String?,
    );
  }

  Future<bool> saveTextFile({
    required String suggestedName,
    required String content,
  }) async {
    if (!isSupported) return false;
    return (await _channel.invokeMethod<bool>(
          'saveTextFile',
          <String, dynamic>{'suggestedName': suggestedName, 'content': content},
        )) ??
        false;
  }
}

class AndroidNativeLogEntry {
  const AndroidNativeLogEntry({
    required this.seq,
    required this.timestampMs,
    required this.level,
    required this.message,
  });

  factory AndroidNativeLogEntry.fromMap(Map<Object?, Object?> map) =>
      AndroidNativeLogEntry(
        seq: (map['seq'] as num?)?.toInt() ?? 0,
        timestampMs: (map['timestampMs'] as num?)?.toInt() ?? 0,
        level: map['level']?.toString() ?? 'info',
        message: map['message']?.toString() ?? '',
      );

  final int seq;
  final int timestampMs;
  final String level;
  final String message;
}

class AndroidVpnStatus {
  const AndroidVpnStatus({
    required this.state,
    required this.message,
    required this.coreAvailable,
    required this.vpnPermission,
    this.notificationPermission = true,
    this.physicalIpv6Available = true,
    required this.supported,
    required this.runtimeAvailable,
    required this.runtimeVersion,
    this.appVersion = '',
    this.supportedAbis = const [],
    this.activeGroup = '',
    this.activeNode = '',
    this.clashMode = 'rule',
    this.startedAtMs = 0,
    this.downloadBps = 0,
    this.uploadBps = 0,
    this.downlinkTotal = 0,
    this.uplinkTotal = 0,
    this.connectionsIn = 0,
    this.connectionsOut = 0,
    this.memoryBytes = 0,
    this.goroutines = 0,
    this.trafficAvailable = false,
    this.logs = const [],
  });

  const AndroidVpnStatus.unsupported()
    : state = 'unsupported',
      message = '当前平台不支持 Android VPN',
      coreAvailable = false,
      vpnPermission = false,
      notificationPermission = true,
      physicalIpv6Available = false,
      supported = false,
      runtimeAvailable = false,
      runtimeVersion = '',
      appVersion = '',
      supportedAbis = const [],
      activeGroup = '',
      activeNode = '',
      clashMode = 'rule',
      startedAtMs = 0,
      downloadBps = 0,
      uploadBps = 0,
      downlinkTotal = 0,
      uplinkTotal = 0,
      connectionsIn = 0,
      connectionsOut = 0,
      memoryBytes = 0,
      goroutines = 0,
      trafficAvailable = false,
      logs = const [];

  factory AndroidVpnStatus.fromMap(Map<String, dynamic> map) =>
      AndroidVpnStatus(
        state: map['state'] as String? ?? 'unknown',
        message: map['message'] as String? ?? '',
        coreAvailable: map['coreAvailable'] as bool? ?? false,
        vpnPermission: map['vpnPermission'] as bool? ?? false,
        notificationPermission: map['notificationPermission'] as bool? ?? true,
        physicalIpv6Available: (map['physicalIpv6Available'] as bool?) ?? true,
        supported: true,
        runtimeAvailable: map['runtimeAvailable'] as bool? ?? false,
        runtimeVersion: map['runtimeVersion'] as String? ?? '',
        appVersion: map['appVersion'] as String? ?? '',
        supportedAbis: ((map['supportedAbis'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
        activeGroup: map['activeGroup'] as String? ?? '',
        activeNode: map['activeNode'] as String? ?? '',
        clashMode: map['clashMode'] as String? ?? 'rule',
        startedAtMs: (map['startedAtMs'] as num?)?.toInt() ?? 0,
        downloadBps: (map['downloadBps'] as num?)?.toInt() ?? 0,
        uploadBps: (map['uploadBps'] as num?)?.toInt() ?? 0,
        downlinkTotal: (map['downlinkTotal'] as num?)?.toInt() ?? 0,
        uplinkTotal: (map['uplinkTotal'] as num?)?.toInt() ?? 0,
        connectionsIn: (map['connectionsIn'] as num?)?.toInt() ?? 0,
        connectionsOut: (map['connectionsOut'] as num?)?.toInt() ?? 0,
        memoryBytes: (map['memoryBytes'] as num?)?.toInt() ?? 0,
        goroutines: (map['goroutines'] as num?)?.toInt() ?? 0,
        trafficAvailable: map['trafficAvailable'] as bool? ?? false,
        logs: ((map['logs'] as List?) ?? const [])
            .whereType<Map>()
            .map(AndroidNativeLogEntry.fromMap)
            .toList(growable: false),
      );

  final String state;
  final String message;
  final bool coreAvailable;
  final bool vpnPermission;
  final bool notificationPermission;
  final bool physicalIpv6Available;
  final bool supported;
  final bool runtimeAvailable;
  final String runtimeVersion;
  final String appVersion;
  final List<String> supportedAbis;
  final String activeGroup;
  final String activeNode;
  final String clashMode;
  final int startedAtMs;
  final int downloadBps;
  final int uploadBps;
  final int downlinkTotal;
  final int uplinkTotal;
  final int connectionsIn;
  final int connectionsOut;
  final int memoryBytes;
  final int goroutines;
  final bool trafficAvailable;
  final List<AndroidNativeLogEntry> logs;

  bool get canStart => supported && runtimeAvailable && vpnPermission;
}
