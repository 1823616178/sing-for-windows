import 'package:flutter_test/flutter_test.dart';

import 'package:chengliu/bridge/android_vpn_bridge.dart';

void main() {
  test('Android VPN status keeps lifecycle and capability details', () {
    final status = AndroidVpnStatus.fromMap({
      'state': 'stopped',
      'message': '未找到 Android sing-box 核心',
      'coreAvailable': false,
      'vpnPermission': true,
      'runtimeAvailable': false,
    });

    expect(status.supported, isTrue);
    expect(status.state, 'stopped');
    expect(status.vpnPermission, isTrue);
    expect(status.coreAvailable, isFalse);
    expect(status.runtimeAvailable, isFalse);
    expect(status.canStart, isFalse);
  });

  test('unsupported platforms never advertise a startable VPN', () {
    const status = AndroidVpnStatus.unsupported();

    expect(status.supported, isFalse);
    expect(status.canStart, isFalse);
    expect(status.state, 'unsupported');
  });

  test('loaded runtime and granted permission advertise a startable VPN', () {
    final status = AndroidVpnStatus.fromMap({
      'state': 'stopped',
      'message': '已断开',
      'coreAvailable': true,
      'runtimeAvailable': true,
      'runtimeVersion': '1.14.10',
      'vpnPermission': true,
    });

    expect(status.runtimeVersion, '1.14.10');
    expect(status.canStart, isTrue);
  });
}
