import 'package:chengliu/main.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/models/portal.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:chengliu/state/portal_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_client_backend.dart';

class _CloudBackend extends FakeClientBackend {
  _CloudBackend()
    : super(
        initial: FakeClientBackend.createSampleConnectedSnapshot(portal: true),
      );
  String version = '0';

  @override
  Future<PortalOverview> portalOverview(String profileId) async =>
      PortalOverview.fromJson({
        'account': {
          'user_name': 'alice',
          'display_name': 'Alice',
          'groups': [],
          'limit_bytes': '0',
          'used_bytes': '0',
          'config_ready': true,
          'dns_whitelist_revision': version,
        },
        'nodes': [
          {
            'server_id': 'hk',
            'protocol': 'tuic',
            'status': 'applied',
            'enabled': true,
          },
        ],
      });
}

void main() {
  testWidgets(
    'Cloud rules are validated, reloaded, conflict protected and cleared',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final backend = _CloudBackend();
      final id = (await backend.getSnapshot()).portalProfileId!;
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
      }

      await tap(find.byTooltip('设置'));
      await tap(find.text('管理白名单'));
      final fields = find.descendant(
        of: find.byType(Dialog),
        matching: find.byType(TextField),
      );
      expect(fields, findsNWidgets(2));
      await tester.enterText(fields.first, 'https://example.com');
      await tap(find.text('保存并同步'));
      expect(find.textContaining('域名无效'), findsOneWidget);
      await tester.enterText(fields.first, 'Example.COM\nexample.com\n例子.测试');
      await tester.enterText(fields.last, '192.0.2.1/24');
      await tap(find.text('保存并同步'));
      expect(find.textContaining('网段无效'), findsOneWidget);
      expect(backend.whitelists, isEmpty);
      await tester.enterText(fields.last, '192.0.2.1\n2001:db8::/32');
      await tap(find.text('保存并同步'));
      expect(backend.whitelists[id]!.domains, ['example.com', '例子.测试']);
      expect(backend.whitelists[id]!.ipCidrs, [
        '192.0.2.1/32',
        '2001:db8::/32',
      ]);
      expect(backend.commitCount, 1);
      expect(
        (await backend.getSnapshot()).preferences.ipRouting,
        const IpRouting(),
      );
      await tap(find.text('管理白名单'));
      expect(
        tester.widget<TextField>(fields.first).controller!.text,
        'example.com\n例子.测试',
      );
      backend.whitelists[id] = const DnsWhitelist(
        revision: '2',
        domains: ['other.example'],
        ipCidrs: [],
      );
      await tap(find.text('保存并同步'));
      expect(find.textContaining('其他设备'), findsOneWidget);
      expect(backend.commitCount, 1);
      await tap(find.text('放弃草稿并重新读取'));
      expect(
        tester.widget<TextField>(fields.first).controller!.text,
        'other.example',
      );
      await tester.enterText(fields.first, '');
      await tap(find.text('保存并同步'));
      expect(backend.whitelists[id]!.domains, isEmpty);
      expect(backend.whitelists[id]!.ipCidrs, isEmpty);
      expect(backend.commitCount, 2);
    },
  );

  testWidgets(
    'Different profile is rejected and a new cloud version triggers a single sync',
    (tester) async {
      final backend = _CloudBackend();
      final client = ClientController(backend);
      addTearDown(client.dispose);
      await client.initialize();
      final id = client.currentSnapshot.portalProfileId!;
      final portal = PortalController(backend, client, id, 1, connected: true);
      addTearDown(portal.dispose);
      await tester.pump();
      await expectLater(
        portal.dnsWhitelist(
          'other',
          update: const DnsWhitelist(revision: '0', domains: [], ipCidrs: []),
        ),
        throwsStateError,
      );
      expect(backend.whitelists, isEmpty);
      expect(backend.syncCount, 1);
      backend.version = '1';
      await tester.pump(const Duration(seconds: 15));
      expect(backend.syncCount, 2);
      await tester.pump(const Duration(seconds: 15));
      expect(backend.syncCount, 2);
    },
  );
}
