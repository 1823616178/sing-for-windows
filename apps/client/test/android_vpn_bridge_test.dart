import 'package:flutter_test/flutter_test.dart';

import 'package:chengliu/bridge/android_vpn_bridge.dart';

void main() {
  test('Android VPN status keeps lifecycle, ABI, telemetry, and version details', () {
    final status = AndroidVpnStatus.fromMap({
      'state': 'stopped',
      'message': '未找到 Android sing-box 核心',
      'coreAvailable': false,
      'vpnPermission': true,
      'notificationPermission': false,
      'runtimeAvailable': false,
      'appVersion': '1.0.1',
      'supportedAbis': ['arm64-v8a', 'x86_64'],
    });

    expect(status.supported, isTrue);
    expect(status.state, 'stopped');
    expect(status.vpnPermission, isTrue);
    expect(status.notificationPermission, isFalse);
    expect(status.coreAvailable, isFalse);
    expect(status.runtimeAvailable, isFalse);
    expect(status.appVersion, '1.0.1');
    expect(status.supportedAbis, ['arm64-v8a', 'x86_64']);
    expect(status.physicalIpv6Available, isTrue);
    expect(status.canStart, isFalse);

    final v4Only = AndroidVpnStatus.fromMap({
      'state': 'stopped',
      'physicalIpv6Available': false,
    });
    expect(v4Only.physicalIpv6Available, isFalse);
  });

  test('unsupported platforms never advertise a startable VPN', () {
    const status = AndroidVpnStatus.unsupported();

    expect(status.supported, isFalse);
    expect(status.canStart, isFalse);
    expect(status.state, 'unsupported');
  });

  test('loaded runtime and granted permission advertise a startable VPN with live stats', () {
    final status = AndroidVpnStatus.fromMap({
      'state': 'running',
      'message': '代理服务运行中',
      'coreAvailable': true,
      'runtimeAvailable': true,
      'runtimeVersion': '1.14.10',
      'vpnPermission': true,
      'activeGroup': 'proxy',
      'activeNode': '香港 01',
      'clashMode': 'global',
      'downloadBps': 102400,
      'uploadBps': 4096,
      'downlinkTotal': 1048576,
      'uplinkTotal': 262144,
      'connectionsIn': 12,
      'connectionsOut': 9,
      'memoryBytes': 25165824,
      'goroutines': 58,
      'trafficAvailable': true,
      'logs': [
        {
          'seq': 1,
          'timestampMs': 1700000000000,
          'level': 'info',
          'message': 'started',
        },
      ],
    });

    expect(status.runtimeVersion, '1.14.10');
    expect(status.canStart, isTrue);
    expect(status.activeGroup, 'proxy');
    expect(status.activeNode, '香港 01');
    expect(status.clashMode, 'global');
    expect(status.downloadBps, 102400);
    expect(status.uploadBps, 4096);
    expect(status.downlinkTotal, 1048576);
    expect(status.uplinkTotal, 262144);
    expect(status.connectionsIn, 12);
    expect(status.connectionsOut, 9);
    expect(status.memoryBytes, 25165824);
    expect(status.goroutines, 58);
    expect(status.trafficAvailable, isTrue);
    expect(status.logs.single.message, 'started');
  });
}
