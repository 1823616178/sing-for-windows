import 'package:chengliu/main.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_client_backend.dart';

void main() {
  test('IP addresses are canonical and invalid networks are rejected', () {
    expect(normalizeIpCidr(' 203.0.113.10 '), '203.0.113.10/32');
    expect(normalizeIpCidr('2001:0DB8::1'), '2001:db8::1/128');
    expect(normalizeIpCidr('2001:db8::/32'), '2001:db8::/32');
    expect(normalizeIpCidr('0.0.0.0/0'), '0.0.0.0/0');
    expect(normalizeIpCidr('::/0'), '::/0');
    for (final invalid in [
      '127.1',
      '1.1.1.256',
      '203.0.113.10/24',
      '::1/64',
      '::/129',
      '::/+1',
      'example.com',
      'fe80::1%2',
      '1.2.3.4/',
      '::/1/2',
    ]) {
      expect(normalizeIpCidr(invalid), isNull, reason: invalid);
    }
    expect(UserPreferences.fromJson({}).ipRouting, const IpRouting());
  });

  testWidgets('IP editor validates, orders, edits and saves TUN rules', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final backend = FakeClientBackend(
      initial: FakeClientBackend.createSampleConnectedSnapshot(
        preferences: const UserPreferences(
          proxyMode: ProxyMode.tun,
          autoApplyConfig: false,
        ),
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [clientBackendProvider.overrideWithValue(backend)],
        child: const ChengliuApp(enableDesktopHost: false),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> tap(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.tap(finder);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 300));
    }

    final field = find.byKey(const Key('ip-address'));
    await tap(find.byTooltip('设置'));
    await tap(find.text('管理规则'));
    await tester.enterText(field, '203.0.113.10');
    await tap(find.text('添加规则'));
    await tester.enterText(field, '203.0.113.10/32');
    await tap(find.text('保存规则'));
    expect(find.textContaining('重复'), findsOneWidget);
    await tester.enterText(field, '2001:db8::/32');
    await tap(find.text('代理').first);
    await tap(find.text('添加规则'));
    await tap(find.byTooltip('上移').last);
    await tap(find.byTooltip('编辑规则').first);
    await tester.enterText(field, '2001:db8:1::/48');
    await tap(find.text('确认修改'));
    await tap(find.text('其余直连'));
    expect(find.textContaining('拦截规则将被跳过'), findsOneWidget);
    await tap(find.text('保存规则'));
    final snap = await backend.getSnapshot();
    const expected = IpRouting(
      rules: [
        (cidr: '2001:db8:1::/48', target: IpTarget.proxy),
        (cidr: '203.0.113.10/32', target: IpTarget.direct),
      ],
      fallback: IpTarget.direct,
    );
    expect(snap.preferences.ipRouting, expected);
    expect(snap.hasPendingConfig, isTrue);
    expect(backend.connectCount, 0);
    await tap(find.text('管理规则'));
    await tap(find.byTooltip('删除规则').first);
    await tap(find.text('取消'));
    expect((await backend.getSnapshot()).preferences.ipRouting, expected);
    await tap(find.text('管理规则'));
    await tap(find.byTooltip('删除规则').last);
    await tap(find.byTooltip('删除规则').first);
    await tap(find.text('保存规则'));
    expect(
      (await backend.getSnapshot()).preferences.ipRouting,
      const IpRouting(),
    );
    expect((await backend.getSnapshot()).hasPendingConfig, isFalse);
  });
}
