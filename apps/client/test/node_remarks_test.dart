import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/models/portal.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:chengliu/state/portal_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_client_backend.dart';

Map<String, dynamic> node(String id, String name, String? tag) => {
  'profile_id': id,
  'server_id': 'hk',
  'server_name': '香港一号',
  'inbound_tag': 'in-$id',
  'protocol': 'tuic',
  'enabled': true,
  'status': 'applied',
  'client_name': name,
  'outbound_tag': tag,
};

PortalOverview overview(List<Map<String, dynamic>> items) =>
    PortalOverview.fromJson({
      'account': {
        'user_name': 'alice',
        'display_name': '',
        'groups': [],
        'limit_bytes': '0',
        'used_bytes': '0',
        'config_ready': true,
        'recommended_server': 'hk',
      },
      'nodes': items,
    });

class _RemarksBackend extends FakeClientBackend {
  String name = '日常';
  String tag = '日常 (2)';

  @override
  Future<PortalOverview> portalOverview(String profileId) async =>
      overview([node('b', name, tag)]);
}

void main() {
  test(
    'Public labels preserve the exact export and the first ready recommendation',
    () {
      final a = node('a', '香港 · 日常', '香港 · 日常');
      final b = node('b', '香港 · 日常', '香港 · 日常 (2)');
      final data = overview([
        node('x', '', null)..['enabled'] = false,
        node('y', '', null)..['status'] = 'pending',
        a,
        b,
      ]);
      expect(data.recommendedNode?.profileId, 'a');
      expect(data.nodes.last.displayName, '香港 · 日常 (2)');
      expect(data.nodes.last.matches('香港 · 日常 (2)', 'b'), isTrue);
      expect(data.nodes.last.matches('香港 · 日常 (2)', 'a'), isFalse);
      expect(data.nodes.last.matches('香港 · 日常', 'b'), isFalse);
      expect(overview([b, a]).nodeNamesChanged(overview([a, b])), isFalse);
      expect(
        PortalNode.fromJson(node('d', ' direct ', 'direct (2)')).displayName,
        'direct (2)',
      );
      expect(PortalNode.fromJson(node('d', '  示例  ', null)).displayName, '示例');
      expect(
        PortalNode.fromJson(node('e', '  ', 'private-tag')).displayName,
        '香港一号 · in-e',
      );
      final legacy = node('z', '', null)
        ..remove('client_name')
        ..remove('outbound_tag')
        ..remove('server_name')
        ..remove('profile_id');
      expect(PortalNode.fromJson(legacy).displayName, 'hk · in-z');
    },
  );

  test(
    'Local node keeps a stable ID separate from its label and selector tag',
    () {
      final n = NodeSummary.fromJson({
        'tag': 'hk-tuic-alice',
        'portal': {'profile_id': 'a', 'display_name': '香港一号 · tuic-in'},
      });
      expect(n.key, 'profile:a');
      expect(n.tag, 'hk-tuic-alice');
      expect(n.displayName, '香港一号 · tuic-in');
      expect(NodeSummary.fromJson({'tag': 'legacy'}).displayName, 'legacy');
    },
  );

  testWidgets(
    'Readiness refreshes config for renumbering and clearing without revision changes',
    (tester) async {
      final backend = _RemarksBackend();
      final client = ClientController(backend);
      final portal = PortalController(
        backend,
        client,
        'id',
        1,
        connected: true,
      );
      addTearDown(client.dispose);
      addTearDown(portal.dispose);
      portal.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      expect(backend.syncCount, 1);
      backend.tag = '日常 (3)';
      await tester.pump(const Duration(seconds: 15));
      expect(backend.syncCount, 2);
      backend.name = '';
      await tester.pump(const Duration(seconds: 15));
      expect(backend.syncCount, 3);
      expect(portal.state.data!.nodes.single.displayName, '香港一号 · in-b');
      await tester.pump(const Duration(seconds: 15));
      expect(backend.syncCount, 3);
    },
  );
}
