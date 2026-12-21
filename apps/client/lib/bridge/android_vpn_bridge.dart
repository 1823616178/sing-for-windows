import 'dart:io';

import 'package:flutter/services.dart';

/// Small, typed boundary for Android's VpnService.
///
/// The channel is intentionally independent from the Rust bridge. Android
/// owns the VPN permission dialog and the foreground-service lifecycle, while
/// Rust remains responsible for portable config validation and core control.
class AndroidVpnBridge {
  AndroidVpnBridge({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(_channelName);

  static const _channelName = 'dev.chengliu.chengliu/vpn';
  final MethodChannel _channel;

  bool get isSupported => Platform.isAndroid;

  Future<AndroidVpnStatus> status() async {
    if (!isSupported) return const AndroidVpnStatus.unsupported();
    final raw = await _channel.invokeMapMethod<String, dynamic>('status');
    return AndroidVpnStatus.fromMap(raw ?? const {});
  }

  Future<bool> requestPermission() async {
    if (!isSupported) return false;
    return (await _channel.invokeMethod<bool>('requestPermission')) ?? false;
  }

  Future<AndroidVpnStatus> start({String? configPath}) async {
    if (!isSupported) return const AndroidVpnStatus.unsupported();
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'start',
      <String, dynamic>{'configPath': configPath},
    );
    return AndroidVpnStatus.fromMap(raw ?? const {});
  }

  Future<AndroidVpnStatus> stop() async {
    if (!isSupported) return const AndroidVpnStatus.unsupported();
    final raw = await _channel.invokeMapMethod<String, dynamic>('stop');
    return AndroidVpnStatus.fromMap(raw ?? const {});
  }
}

class AndroidVpnStatus {
  const AndroidVpnStatus({
    required this.state,
    required this.message,
    required this.coreAvailable,
    required this.vpnPermission,
    required this.supported,
  });

  const AndroidVpnStatus.unsupported()
    : state = 'unsupported',
      message = '当前平台不支持 Android VPN',
      coreAvailable = false,
      vpnPermission = false,
      supported = false;

  factory AndroidVpnStatus.fromMap(Map<String, dynamic> map) => AndroidVpnStatus(
    state: map['state'] as String? ?? 'unknown',
    message: map['message'] as String? ?? '',
    coreAvailable: map['coreAvailable'] as bool? ?? false,
    vpnPermission: map['vpnPermission'] as bool? ?? false,
    supported: true,
  );

  final String state;
  final String message;
  final bool coreAvailable;
  final bool vpnPermission;
  final bool supported;

  bool get canStart => supported && coreAvailable && vpnPermission;
}
