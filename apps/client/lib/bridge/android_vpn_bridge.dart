import 'dart:io';

import 'package:flutter/services.dart';

/// Typed boundary for Android's VpnService, libbox telemetry, and OS helpers.
///
/// The channels are intentionally independent from the Windows Rust bridge.
/// Android owns the VPN permission dialog, foreground service, and libbox
/// CommandServer/CommandClient lifecycle, while Flutter handles profile
/// storage, portal APIs, and UI rendering.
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
  }) async {
    if (!isSupported) return const AndroidVpnStatus.unsupported();
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'start',
      <String, dynamic>{
        'configPath': configPath,
        'profileName': profileName,
        'activeNode': activeNode,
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
    required this.supported,
    required this.runtimeAvailable,
    required this.runtimeVersion,
    this.appVersion = '',
    this.supportedAbis = const [],
    this.activeGroup = '',
    this.activeNode = '',
    this.startedAtMs = 0,
    this.downloadBps = 0,
    this.uploadBps = 0,
    this.trafficAvailable = false,
    this.logs = const [],
  });

  const AndroidVpnStatus.unsupported()
    : state = 'unsupported',
      message = '当前平台不支持 Android VPN',
      coreAvailable = false,
      vpnPermission = false,
      notificationPermission = true,
      supported = false,
      runtimeAvailable = false,
      runtimeVersion = '',
      appVersion = '',
      supportedAbis = const [],
      activeGroup = '',
      activeNode = '',
      startedAtMs = 0,
      downloadBps = 0,
      uploadBps = 0,
      trafficAvailable = false,
      logs = const [];

  factory AndroidVpnStatus.fromMap(Map<String, dynamic> map) =>
      AndroidVpnStatus(
        state: map['state'] as String? ?? 'unknown',
        message: map['message'] as String? ?? '',
        coreAvailable: map['coreAvailable'] as bool? ?? false,
        vpnPermission: map['vpnPermission'] as bool? ?? false,
        notificationPermission: map['notificationPermission'] as bool? ?? true,
        supported: true,
        runtimeAvailable: map['runtimeAvailable'] as bool? ?? false,
        runtimeVersion: map['runtimeVersion'] as String? ?? '',
        appVersion: map['appVersion'] as String? ?? '',
        supportedAbis: ((map['supportedAbis'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
        activeGroup: map['activeGroup'] as String? ?? '',
        activeNode: map['activeNode'] as String? ?? '',
        startedAtMs: (map['startedAtMs'] as num?)?.toInt() ?? 0,
        downloadBps: (map['downloadBps'] as num?)?.toInt() ?? 0,
        uploadBps: (map['uploadBps'] as num?)?.toInt() ?? 0,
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
  final bool supported;
  final bool runtimeAvailable;
  final String runtimeVersion;
  final String appVersion;
  final List<String> supportedAbis;
  final String activeGroup;
  final String activeNode;
  final int startedAtMs;
  final int downloadBps;
  final int uploadBps;
  final bool trafficAvailable;
  final List<AndroidNativeLogEntry> logs;

  bool get canStart => supported && runtimeAvailable && vpnPermission;
}
