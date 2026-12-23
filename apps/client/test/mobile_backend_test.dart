import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:chengliu/bridge/android_vpn_bridge.dart';
import 'package:chengliu/bridge/mobile_client_backend.dart';
import 'package:chengliu/bridge/mobile_config_materializer.dart';
import 'package:chengliu/bridge/mobile_traffic_stats.dart';
import 'package:chengliu/bridge/mobile_updater.dart';
import 'package:chengliu/models/client_models.dart';

void main() {
  test('mobile backend exposes full Android TUN capabilities and version', () async {
    final storage = await Directory.systemTemp.createTemp('chengliu-mobile-');
    addTearDown(() => storage.delete(recursive: true));
    final bridge = _FakeAndroidVpnBridge(appVersion: '1.0.2');
    final backend = MobileClientBackend(
      platformLabel: 'Android',
      vpnBridge: bridge,
      storageDirectory: storage,
    );
    final snapshot = await backend.initApp();

    expect(snapshot.capabilities.supportsTun, isTrue);
    expect(snapshot.capabilities.supportsLiveSelect, isTrue);
    expect(snapshot.capabilities.supportsTraffic, isTrue);
    expect(snapshot.capabilities.supportsLocalProxy, isFalse);
    expect(snapshot.capabilities.canInstallCore, isFalse);
    expect(snapshot.core.targetArch, 'Android');
    expect(snapshot.core.verified, isTrue);
    expect(snapshot.appVersion, '1.0.2');
    expect(snapshot.phase, ConnectionPhase.disconnected);
  });

  test(
    'mobile backend persists UI preferences without touching Windows APIs',
    () async {
      final storage = await Directory.systemTemp.createTemp('chengliu-macos-');
      addTearDown(() => storage.delete(recursive: true));
      final backend = MobileClientBackend(
        platformLabel: 'macOS',
        storageDirectory: storage,
      );
      final prefs = (await backend.initApp()).preferences.copyWith(
        highContrast: true,
      );

      await backend.updatePreferences(prefs);
      expect((await backend.getSnapshot()).preferences.highContrast, isTrue);
      expect((await backend.getSnapshot()).capabilities.supportsTray, isFalse);
    },
  );

  test(
    'mobile URL import blocks local SSRF targets before network access',
    () async {
      final storage = await Directory.systemTemp.createTemp('chengliu-mobile-');
      addTearDown(() => storage.delete(recursive: true));
      final backend = MobileClientBackend(
        platformLabel: 'Android',
        storageDirectory: storage,
      );
      await backend.initApp();

      for (final url in [
        'http://127.0.0.1/config.json',
        'https://[::1]/config.json',
        'https://user:password@example.com/config.json',
        'https://service.local/config.json',
      ]) {
        expect(
          () => backend.previewImportUrl(url, allowHttp: true),
          throwsA(
            isA<ClientError>().having(
              (error) => error.code,
              'code',
              anyOf('url_ssrf_blocked', 'url_userinfo_forbidden'),
            ),
          ),
        );
      }
    },
  );

  test(
    'materializeAndroidRuntimeConfig strips Linux TUN fields, injects DNS hijack, IP routing and Clash API',
    () {
      final raw = <String, dynamic>{
        'log': {'level': 'info', 'output': '/tmp/bad.log', 'disabled': true},
        'inbounds': [
          {
            'type': 'tun',
            'tag': 'tun-in',
            'address': ['172.27.88.1/30'],
            'iproute2_table_index': 2022,
            'auto_redirect': true,
            'auto_route': true,
            'strict_route': true,
          },
          {'type': 'mixed', 'tag': 'desktop-mixed', 'listen_port': 3067},
        ],
        'dns': {
          'servers': [
            {'tag': 'remote', 'type': 'udp', 'server': '1.1.1.1'},
          ],
        },
        'outbounds': [
          {
            'type': 'selector',
            'tag': '节点 选择',
            'outbounds': ['香港 01', '香港 02'],
            'default': '香港 01',
          },
          {'type': 'tuic', 'tag': '香港 01'},
          {'type': 'vless', 'tag': '香港 02'},
          {'type': 'direct', 'tag': 'direct'},
        ],
        'route': {
          'rules': [
            {'action': 'sniff'},
            {'ip_is_private': true, 'outbound': 'direct'},
          ],
          'rule_set': [
            {
              'tag': 'geosite-cn',
              'type': 'remote',
              'format': 'binary',
              'url': 'https://example.com/geosite-cn.srs',
            },
          ],
          'final': '节点 选择',
        },
      };

      final mat = materializeAndroidRuntimeConfig(
        raw,
        cacheDbPath: '/data/cache.db',
        clashApiPort: 19999,
        clashApiSecret: 'secret123',
        ruleLocalPaths: const {'geosite-cn': '/data/rules/abc.srs'},
        preferredNode: '香港 02',
        ipRouting: const IpRouting(
          rules: [(cidr: '203.0.113.0/24', target: IpTarget.direct)],
          fallback: IpTarget.proxy,
        ),
      );

      final cfg = mat.config;
      expect(cfg['log']['output'], isNull);
      expect(cfg['log']['disabled'], isFalse);

      final inbounds = cfg['inbounds'] as List;
      expect(inbounds, hasLength(1));
      final tun = inbounds.single as Map;
      expect(tun['iproute2_table_index'], isNull);
      expect(tun['auto_redirect'], isNull);
      // Default mobile strategy is ipv4_only + strict_route=false for instant startup reliability.
      expect(tun['address'], ['172.27.88.1/30']);
      expect(tun['strict_route'], isFalse);
      // Android TUN must never exclude its own subnet/DNS (172.27.88.0/30, 172.27.88.2),
      // while still excluding non-overlapping private LANs (192.168.0.0/16, 172.16.x.x).
      final excludes = (tun['route_exclude_address'] as List).cast<String>();
      expect(excludes, isNot(contains('172.27.88.0/30')));
      expect(excludes, contains('192.168.0.0/16'));
      expect(
        diagnoseMaterializedRoute(cfg, ip: '172.27.88.2').matchedRule,
        isNot(contains('路由排除')),
      );
      expect(
        diagnoseMaterializedRoute(cfg, ip: '172.16.1.1').matchedRule,
        contains('路由排除'),
      );
      expect(cfg['dns']['strategy'], 'ipv4_only');
      expect(cfg['route']['default_domain_resolver'], 'remote');

      final rules = (cfg['route']['rules'] as List).cast<Map>();
      expect(rules[0]['action'], 'sniff');
      expect(rules[1]['action'], 'hijack-dns');
      expect(rules[2]['ip_is_private'], isTrue);
      expect(
        rules.any((r) => r['clash_mode'] == 'global' && r['outbound'] == '节点 选择'),
        isTrue,
      );
      expect(
        rules.any((r) => r['clash_mode'] == 'direct' && r['outbound'] == 'direct'),
        isTrue,
      );
      expect(
        rules.any(
          (r) =>
              r['ip_cidr'] is List &&
              (r['ip_cidr'] as List).contains('203.0.113.0/24') &&
              r['outbound'] == 'direct',
        ),
        isTrue,
      );
      expect(cfg['route']['final'], '节点 选择');
      expect(cfg['route']['auto_detect_interface'], isTrue);

      final rs = (cfg['route']['rule_set'] as List).single as Map;
      expect(rs['type'], 'local');
      expect(rs['path'], '/data/rules/abc.srs');
      expect(rs['url'], isNull);

      expect(mat.effectiveDefaultNode, '香港 02');
      expect(cfg['experimental']['clash_api']['external_controller'], '127.0.0.1:19999');
      expect(cfg['experimental']['clash_api']['secret'], 'secret123');
      expect(cfg['experimental']['cache_file']['path'], '/data/cache.db');
    },
  );

  test(
    'mobile backend connects, streams live traffic & logs, live-switches nodes, and rolls back revisions',
    () async {
      final storage = await Directory.systemTemp.createTemp('chengliu-mobile-');
      addTearDown(() => storage.delete(recursive: true));
      final bridge = _FakeAndroidVpnBridge();
      final backend = MobileClientBackend(
        platformLabel: 'Android',
        vpnBridge: bridge,
        storageDirectory: storage,
      );
      await backend.initApp();
      final fixture = p.normalize(
        p.join(
          Directory.current.path,
          '..',
          '..',
          'tests',
          'fixtures',
          'valid_minimal.json',
        ),
      );
      final preview = await backend.previewImportFile(fixture);
      final staged = await backend.stageRules(
        preview.previewId,
        consentRawSha256: preview.rawSha256,
        consentHttpRules: true,
      );
      final saved = await backend.commitProfile(
        staged.stagedId,
        profileName: '可连接配置',
        activate: true,
      );

      final receivedEvents = <Map<String, dynamic>>[];
      final sub = backend.subscribeEvents().listen(receivedEvents.add);
      addTearDown(sub.cancel);

      final session = await backend.connect(saved.id, saved.revision);
      expect(session, startsWith('android-'));
      expect(bridge.requestCount, 1);

      final connectedSnap = await backend.getSnapshot();
      expect(connectedSnap.phase, ConnectionPhase.connected);
      // Running revision == saved revision -> hasPendingConfig must be FALSE!
      expect(connectedSnap.hasPendingConfig, isFalse);
      expect(connectedSnap.activeNode, '香港 01');

      // Verify materialized runtime config stripped Linux TUN fields.
      final runtimeText = await File(bridge.lastStartedConfigPath!).readAsString();
      final runtimeMap = jsonDecode(runtimeText) as Map<String, dynamic>;
      expect((runtimeMap['inbounds'] as List).first['iproute2_table_index'], isNull);

      // Push native traffic + log events and verify event stream delivery.
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      bridge.emitNativeEvent({
        'kind': 'traffic',
        'downloadBps': 204800,
        'uploadBps': 16384,
        'trafficAvailable': true,
        'timestampMs': nowMs,
      });
      bridge.emitNativeEvent({
        'kind': 'log',
        'entries': [
          {
            'seq': 1,
            'timestampMs': nowMs,
            'level': 'info',
            'message': 'inbound/tun: started',
          },
        ],
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        receivedEvents.any(
          (e) => e['kind'] == 'traffic_tick' && e['download_bps'] == 204800,
        ),
        isTrue,
      );
      expect(
        receivedEvents.any((e) => e['kind'] == 'log_appended'),
        isTrue,
      );
      expect((await backend.getSnapshot()).logs.any((l) => l.message.contains('inbound/tun')), isTrue);

      // Live node selection uses native CommandClient without bumping revision.
      final afterSwitch = await backend.selectNode(
        sessionId: session,
        groupTag: '节点 选择',
        memberTag: '香港 02',
      );
      expect(bridge.lastSelectedGroup, '节点 选择');
      expect(bridge.lastSelectedNode, '香港 02');
      expect(afterSwitch.activeNode, '香港 02');
      expect(afterSwitch.hasPendingConfig, isFalse);
      expect(afterSwitch.savedProfile!.revision, 1);

      // Commit a v2 update -> hasPendingConfig becomes true, rollback restores v1.
      final preview2 = await backend.refreshProfilePreview(
        saved.id,
        allowHttp: true,
      );
      final staged2 = await backend.stageRules(
        preview2.previewId,
        consentRawSha256: preview2.rawSha256,
        consentHttpRules: true,
      );
      final v2 = await backend.commitProfile(
        staged2.stagedId,
        profileName: '可连接配置',
        expectedRevision: 1,
        activate: true,
      );
      expect(v2.revision, 2);
      expect(v2.hasRollback, isTrue);
      expect((await backend.getSnapshot()).hasPendingConfig, isTrue);

      final rolled = await backend.rollbackProfile(saved.id, expectedRevision: 2);
      expect(rolled.revision, 1);
      expect((await backend.getSnapshot()).hasPendingConfig, isFalse);

      await backend.disconnect(sessionId: session);
      expect((await backend.getSnapshot()).phase, ConnectionPhase.disconnected);

      final exported = await backend.exportSanitizedLogs();
      expect(exported, contains('inbound/tun: started'));
    },
  );

  test('MobileClashApiClient probes delays over loopback with bearer auth', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((req) async {
      expect(req.headers.value(HttpHeaders.authorizationHeader), 'Bearer topsecret');
      final path = req.uri.path;
      if (path.contains(Uri.encodeComponent('香港 01'))) {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'delay': 42}));
      } else {
        req.response.statusCode = 504;
      }
      await req.response.close();
    });

    final client = MobileClashApiClient(port: server.port, secret: 'topsecret');
    final results = await client.probeNodes(['香港 01', '超时节点']);
    expect(results, hasLength(2));
    expect(results[0].ms, 42);
    expect(results[1].ms, isNull);
  });

  test('MobileClientBackend executes full SBM portal flow including waiting, quota block, and logout', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final baseUrl = 'http://127.0.0.1:${server.port}';
    final token = 'sbm_ut_${'a' * 43}';
    final futureTs = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 86400 * 30;
    var nodeApplied = false;
    var quotaBlocked = false;
    var loggedOut = false;

    final sampleConfig = jsonEncode({
      'inbounds': [
        {
          'type': 'tun',
          'tag': 'tun-in',
          'address': ['172.19.0.1/30'],
          'auto_route': true,
          'strict_route': true,
        },
      ],
      'outbounds': [
        {
          'type': 'selector',
          'tag': 'proxy',
          'outbounds': ['香港 · 主力'],
          'default': '香港 · 主力',
        },
        {'type': 'tuic', 'tag': '香港 · 主力', 'server': '192.0.2.10', 'server_port': 443},
        {'type': 'direct', 'tag': 'direct'},
      ],
      'route': {'final': 'proxy'},
    });
    final sampleSha = sha256.convert(utf8.encode(sampleConfig)).toString();

    server.listen((req) async {
      final path = req.uri.path;
      void sendJson(Object payload, {int status = 200, Map<String, String>? headers}) {
        req.response.statusCode = status;
        req.response.headers.contentType = ContentType.json;
        headers?.forEach(req.response.headers.set);
        req.response.write(jsonEncode(payload));
      }

      if (path == '/healthz' || path == '/readyz') {
        sendJson({'ok': true});
      } else if (path == '/api/v1/portal/status') {
        sendJson({
          'enabled': true,
          'auth_modes': ['bearer'],
          'config_formats': ['windows-tun'],
        });
      } else if (path == '/api/v1/portal/announcements/public') {
        sendJson({
          'items': [
            {
              'id': 'pub-1',
              'title': '维护通知',
              'content': '全节点已升级',
              'level': 'info',
              'pinned': true,
              'popup': false,
              'updated_ts': 1700000000,
            },
          ],
        });
      } else if (path == '/api/v1/portal/login') {
        sendJson({
          'authenticated': true,
          'auth_mode': 'bearer',
          'user_name': 'alice',
          'access_token': token,
          'expires_ts': futureTs,
        });
      } else if (path == '/api/v1/portal/me') {
        sendJson({
          'user_name': 'alice',
          'display_name': '爱丽丝',
          'groups': ['vip'],
          'limit_bytes': '10737418240',
          'used_bytes': '1073741824',
          'remaining_bytes': '9663676416',
          'config_ready': !quotaBlocked && nodeApplied,
          'config_blocked_reason': quotaBlocked
              ? 'quota'
              : (nodeApplied ? null : 'node_pending'),
          'routing': 'cn',
          'rules_ready': true,
        });
      } else if (path == '/api/v1/portal/nodes') {
        sendJson({
          'config_ready': !quotaBlocked && nodeApplied,
          'config_blocked_reason': quotaBlocked
              ? 'quota'
              : (nodeApplied ? null : 'node_pending'),
          'items': [
            {
              'profile_id': 'prof-hk-1',
              'client_name': '香港 · 主力',
              'outbound_tag': '香港 · 主力',
              'server_id': 'hk1',
              'server_name': '香港一号',
              'inbound_tag': 'tuic-in',
              'protocol': 'tuic',
              'enabled': true,
              'status': nodeApplied ? 'applied' : 'pending',
            },
          ],
        });
      } else if (path == '/api/v1/portal/config') {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..headers.set('X-Config-Sha256', sampleSha)
          ..write(sampleConfig);
      } else if (path == '/api/v1/portal/announcements') {
        sendJson({
          'items': [
            {
              'id': 'ann-1',
              'title': '节点上新',
              'content': '新增香港线路',
              'level': 'info',
              'audience': 'all',
              'read': false,
              'updated_ts': 1700000001,
            },
          ],
          'unread_count': 1,
        });
      } else if (path == '/api/v1/portal/announcements/read') {
        sendJson({'ok': true, 'unread_count': 0});
      } else if (path == '/api/v1/portal/dns-whitelist') {
        sendJson({
          'revision': '2',
          'domains': ['example.com'],
          'ip_cidrs': ['192.0.2.8/32'],
        });
      } else if (path == '/api/v1/portal/logout') {
        loggedOut = true;
        sendJson({'ok': true});
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });

    final storage = await Directory.systemTemp.createTemp('chengliu-portal-');
    addTearDown(() => storage.delete(recursive: true));
    final bridge = _FakeAndroidVpnBridge();
    final backend = MobileClientBackend(
      platformLabel: 'Android',
      vpnBridge: bridge,
      storageDirectory: storage,
      allowLoopbackForTests: true,
    );
    await backend.initApp();

    // 1. Health + Public announcements
    expect(await backend.portalHealth(baseUrl), contains('服务器在线'));
    final pubAnn = await backend.portalPublicAnnouncements(baseUrl);
    expect(pubAnn.items.single.title, '维护通知');

    // 2. Login hits LoginWaiting first while node is pending, then resolves on resume.
    final step1 = await backend.previewPortalLogin(
      baseUrl: baseUrl,
      userName: 'alice',
      password: 'password123',
    );
    expect(step1, isA<LoginWaiting>());
    final waiting = step1 as LoginWaiting;
    expect(waiting.reason, 'node_pending');

    nodeApplied = true;
    final step2 = await backend.resumePortalLogin(waiting.candidateId, null);
    expect(step2, isA<ImportPreview>());
    final preview = step2 as ImportPreview;

    final staged = await backend.stageRules(
      preview.previewId,
      consentRawSha256: preview.rawSha256,
      consentHttpRules: true,
    );
    final saved = await backend.commitProfile(
      staged.stagedId,
      profileName: preview.suggestedName,
      activate: true,
    );
    expect(saved.sourceKind, 'sbm_portal');
    expect(saved.nodes.single.portalProfileId, 'prof-hk-1');
    expect((await backend.getSnapshot()).portalProfileId, saved.id);

    // 3. Overview, announcements, DNS whitelist
    final ov = await backend.portalOverview(saved.id);
    expect(ov.user, 'alice');
    final anns = await backend.portalAnnouncements(saved.id);
    expect(anns.unreadCount, 1);
    expect(await backend.portalMarkAnnouncementsRead(saved.id, ids: ['ann-1']), 0);
    final wl = await backend.portalDnsWhitelist(saved.id);
    expect(wl.domains, ['example.com']);

    // 4. Connect, then trigger quota block -> auto-disconnects and blocks reconnect!
    await backend.connect(saved.id, saved.revision);
    expect((await backend.getSnapshot()).phase, ConnectionPhase.connected);

    quotaBlocked = true;
    await backend.portalReadiness(saved.id);
    expect((await backend.getSnapshot()).phase, ConnectionPhase.disconnected);
    expect(
      () => backend.connect(saved.id, saved.revision),
      throwsA(isA<ClientError>().having((e) => e.code, 'code', 'account_blocked')),
    );

    // 5. Logout clears local portal profile & notifies server
    expect(await backend.portalLogout(saved.id), isTrue);
    expect(loggedOut, isTrue);
    expect((await backend.getSnapshot()).portalProfileId, isNull);
    expect((await backend.getSnapshot()).profiles, isEmpty);
  });

  test('MobileUpdater checks release, verifies APK SHA-256, and hands off installer', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final baseUrl = 'http://127.0.0.1:${server.port}';
    final fakeApkBytes = [0x50, 0x4B, 0x03, 0x04, ...utf8.encode('fake-apk-payload')];
    final fakeSha = sha256.convert(fakeApkBytes).toString();

    server.listen((req) async {
      if (req.uri.path == '/releases/latest') {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'tag_name': 'v1.2.0',
              'name': 'Chengliu v1.2.0',
              'body': '移动端完善升级',
              'published_at': '2026-12-21T12:00:00Z',
              'html_url': '$baseUrl/releases/tag/v1.2.0',
              'assets': [
                {
                  'name': 'Chengliu-1.2.0-android-arm64-v8a.apk',
                  'size': fakeApkBytes.length,
                  'browser_download_url': '$baseUrl/download/arm64.apk',
                },
                {
                  'name': 'Chengliu-1.2.0-android-SHA256SUMS.txt',
                  'size': 128,
                  'browser_download_url': '$baseUrl/download/SHA256SUMS.txt',
                },
              ],
            }),
          );
      } else if (req.uri.path == '/download/SHA256SUMS.txt') {
        req.response
          ..statusCode = 200
          ..write('$fakeSha  Chengliu-1.2.0-android-arm64-v8a.apk\n');
      } else if (req.uri.path == '/download/arm64.apk') {
        req.response
          ..statusCode = 200
          ..contentLength = fakeApkBytes.length
          ..add(fakeApkBytes);
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });

    final storage = await Directory.systemTemp.createTemp('chengliu-update-');
    addTearDown(() => storage.delete(recursive: true));
    final bridge = _FakeAndroidVpnBridge(appVersion: '1.0.1');
    final backend = MobileClientBackend(
      platformLabel: 'Android',
      vpnBridge: bridge,
      storageDirectory: storage,
      updater: MobileUpdater(repoApiBaseUrl: baseUrl, allowHttpForTests: true),
    );
    await backend.initApp();

    final checked = await backend.checkAppUpdate();
    expect(checked.status, UpdateCheckStatus.updateAvailable);
    expect(checked.latestVersion, '1.2.0');
    expect(checked.assetName, 'Chengliu-1.2.0-android-arm64-v8a.apk');
    expect(checked.assetSha256, fakeSha);

    final downloaded = await backend.downloadAppUpdate();
    expect(downloaded.status, UpdateCheckStatus.downloaded);
    expect(downloaded.downloadedPath, isNotNull);
    expect(File(downloaded.downloadedPath!).existsSync(), isTrue);

    final launched = await backend.launchAppUpdateInstaller();
    expect(launched, downloaded.downloadedPath);
    expect(bridge.lastInstalledApk, downloaded.downloadedPath);
  });

  test(
    'connect requests VPN permission on demand, recovers cleanly on denial, and succeeds on retry',
    () async {
      final storage = await Directory.systemTemp.createTemp('chengliu-perm-');
      addTearDown(() => storage.delete(recursive: true));
      final bridge = _FakeAndroidVpnBridge()..denyNextPermission = true;
      final backend = MobileClientBackend(
        platformLabel: 'Android',
        vpnBridge: bridge,
        storageDirectory: storage,
      );
      await backend.initApp();

      final fixture = p.normalize(
        p.join(
          Directory.current.path,
          '..',
          '..',
          'tests',
          'fixtures',
          'valid_minimal.json',
        ),
      );
      final preview = await backend.previewImportFile(fixture);
      final staged = await backend.stageRules(
        preview.previewId,
        consentRawSha256: preview.rawSha256,
        consentHttpRules: true,
      );
      final saved = await backend.commitProfile(
        staged.stagedId,
        profileName: '按需授权测试',
        activate: true,
      );

      // Permission must not have been requested before the user taps Connect.
      expect(bridge.requestCount, 0);

      // First Connect triggers permission prompt; user denies -> cleanly disconnected.
      await expectLater(
        backend.connect(saved.id, saved.revision),
        throwsA(
          isA<ClientError>().having(
            (e) => e.code,
            'code',
            'vpn_permission_required',
          ),
        ),
      );
      expect(bridge.requestCount, 1);
      final afterDeny = await backend.getSnapshot();
      expect(afterDeny.phase, ConnectionPhase.disconnected);
      expect(afterDeny.lastError?.code, 'vpn_permission_required');

      // Second Connect prompts again; user approves -> connects immediately.
      final session = await backend.connect(saved.id, saved.revision);
      expect(session, startsWith('android-'));
      expect(bridge.requestCount, 2);
      final connected = await backend.getSnapshot();
      expect(connected.phase, ConnectionPhase.connected);
    },
  );

  test(
    'MobileProxySettings round-trips JSON and detects tunnel-restart-requiring changes',
    () {
      const base = MobileProxySettings();
      final uiOnly = base.copyWith(
        perApp: base.perApp.copyWith(hideSystemApps: false, hideAppIcons: true),
        system: base.system.copyWith(
          excludeFromRecents: true,
          desensitizeStats: false,
          statsRetentionDays: 14,
        ),
      );
      expect(base.requiresTunnelRestart(uiOnly), isFalse);

      final tunnelChanged = base.copyWith(
        perApp: const PerAppSettings(
          mode: PerAppMode.exclude,
          packages: ['com.tencent.mm'],
        ),
        localWhitelistDomains: const ['corp.example.com'],
        localWhitelistIps: const ['198.51.100.0/24'],
        enabledPresets: const ['ai_proxy', 'ad_block'],
        presetActions: const {'ad_block': MobileRuleAction.block},
        tun: const MobileTunSettings(
          stack: MobileTunStack.system,
          mtu: 1400,
          strictRoute: true,
          ipStrategy: MobileIpStrategy.ipv4Only,
          allowBypass: true,
          enableLanShare: true,
          lanSharePort: 8899,
          lanShareUsername: 'alice',
          lanSharePassword: 'secret',
        ),
        customRules: const [
          MobileCustomRule(
            id: 'r1',
            name: 'Office Wi-Fi Direct',
            action: MobileRuleAction.direct,
            wifiSsids: ['Office-5G'],
            networkTypes: ['wifi'],
            packages: ['com.example.work'],
          ),
        ],
      );
      expect(base.requiresTunnelRestart(tunnelChanged), isTrue);

      final decoded = MobileProxySettings.fromJson(tunnelChanged.toJson());
      expect(decoded, tunnelChanged);
    },
  );

  test(
    'materializeAndroidRuntimeConfig applies Per-App, TUN stack/MTU/IPv4/LAN share, local whitelist, presets, and custom rules',
    () {
      final raw = <String, dynamic>{
        'inbounds': [
          {
            'type': 'tun',
            'tag': 'tun-in',
            'address': ['172.27.88.1/30', 'fdfe:dcba:9876::1/126'],
            'auto_route': true,
            'strict_route': true,
          },
        ],
        'dns': {
          'servers': [
            {'tag': 'remote', 'type': 'https', 'server': '1.1.1.1'},
            {'tag': 'local', 'type': 'udp', 'server': '223.5.5.5'},
          ],
          'rules': [],
          'final': 'remote',
        },
        'outbounds': [
          {
            'type': 'selector',
            'tag': 'proxy',
            'outbounds': ['HK-1', 'JP-1'],
            'default': 'HK-1',
          },
          {'type': 'tuic', 'tag': 'HK-1'},
          {'type': 'vless', 'tag': 'JP-1'},
          {'type': 'direct', 'tag': 'direct'},
        ],
        'route': {
          'rules': [
            {'action': 'sniff'},
            {'ip_is_private': true, 'outbound': 'direct'},
          ],
          'final': 'proxy',
        },
      };

      const settings = MobileProxySettings(
        privateDirect: true,
        localWhitelistDomains: ['internal.corp.com'],
        localWhitelistIps: ['203.0.113.10/32'],
        perApp: PerAppSettings(
          mode: PerAppMode.include,
          packages: ['com.openai.chatgpt', chengliuAndroidPackageId],
        ),
        tun: MobileTunSettings(
          stack: MobileTunStack.gvisor,
          mtu: 1400,
          strictRoute: true,
          ipStrategy: MobileIpStrategy.ipv4Only,
          excludeLanRoutes: true,
          excludeMulticast: true,
          customExcludeCidrs: ['100.64.0.0/10'],
          appendHttpProxy: true,
          enableLanShare: true,
          lanSharePort: 8899,
          lanShareUsername: 'u1',
          lanSharePassword: 'p1',
        ),
        enabledPresets: ['ad_block', 'ai_proxy'],
        customRules: [
          MobileCustomRule(
            id: 'c1',
            name: 'JP for Work App on Wi-Fi',
            action: MobileRuleAction.node,
            outboundTag: 'JP-1',
            packages: ['com.example.work'],
            wifiSsids: ['Office-5G'],
            networkTypes: ['wifi'],
          ),
        ],
      );

      final mat = materializeAndroidRuntimeConfig(
        raw,
        cacheDbPath: '/data/cache.db',
        clashApiPort: 19999,
        clashApiSecret: 'sec',
        ruleLocalPaths: const {},
        routingMode: LocalProxyRoutingMode.rule,
        mobileSettings: settings,
        ipRouting: const IpRouting(
          rules: [(cidr: '192.168.50.0/24', target: IpTarget.proxy)],
        ),
      );

      final cfg = mat.config;
      final inbounds = (cfg['inbounds'] as List).cast<Map>();
      expect(inbounds, hasLength(2));
      final tun = inbounds.firstWhere((e) => e['type'] == 'tun');
      expect(tun['stack'], 'gvisor');
      expect(tun['mtu'], 1400);
      // strict_route is automatically relaxed when LAN share is enabled.
      expect(tun['strict_route'], isFalse);
      // IPv4-only strips IPv6 TUN address.
      expect(tun['address'], ['172.27.88.1/30']);
      // Self package must be filtered out of include_package.
      expect(tun['include_package'], ['com.openai.chatgpt']);
      // route_exclude_address excludes custom + multicast, but skips 192.168.0.0/16 due to proxy rule overlap!
      final excluded = (tun['route_exclude_address'] as List).cast<String>();
      expect(excluded, contains('100.64.0.0/10'));
      expect(excluded, contains('224.0.0.0/4'));
      expect(excluded, isNot(contains('192.168.0.0/16')));
      // platform.http_proxy wired to mixed inbound.
      expect(tun['platform']['http_proxy']['enabled'], isTrue);
      expect(tun['platform']['http_proxy']['server_port'], 8899);

      final mixed = inbounds.firstWhere((e) => e['type'] == 'mixed');
      expect(mixed['listen'], '0.0.0.0');
      expect(mixed['listen_port'], 8899);
      expect((mixed['users'] as List).single['username'], 'u1');

      final rules = (cfg['route']['rules'] as List).cast<Map>();
      // Local direct whitelist rule present
      expect(
        rules.any(
          (r) =>
              r['domain_suffix'] is List &&
              (r['domain_suffix'] as List).contains('internal.corp.com') &&
              r['outbound'] == 'direct',
        ),
        isTrue,
      );
      // Custom rule with node target, package, wifi_ssid, network_type
      expect(
        rules.any(
          (r) =>
              r['outbound'] == 'JP-1' &&
              (r['package_name'] as List?)?.contains('com.example.work') == true &&
              (r['wifi_ssid'] as List?)?.contains('Office-5G') == true &&
              (r['network_type'] as List?)?.contains('wifi') == true,
        ),
        isTrue,
      );
      // Built-in preset block rule uses action: reject
      expect(
        rules.any(
          (r) =>
              r['action'] == 'reject' &&
              (r['domain_suffix'] as List?)?.contains('doubleclick.net') == true,
        ),
        isTrue,
      );
      // DNS rules include local whitelist direct resolution + clash_mode rules
      final dnsRules = (cfg['dns']['rules'] as List).cast<Map>();
      expect(
        dnsRules.any(
          (r) =>
              (r['domain_suffix'] as List?)?.contains('internal.corp.com') == true &&
              r['server'] == 'local',
        ),
        isTrue,
      );
      expect(
        dnsRules.any((r) => r['clash_mode'] == 'direct' && r['server'] == 'local'),
        isTrue,
      );

      // Route diagnosis verifies per-app bypass, TUN exclude, whitelist, custom rule, and global mode!
      final bypassDiag = diagnoseMaterializedRoute(
        cfg,
        clashMode: 'rule',
        domain: 'api.openai.com',
        packageName: 'com.tencent.mm',
      );
      expect(bypassDiag.outbound, contains('direct'));
      expect(bypassDiag.matchedRule, contains('应用白名单'));

      final wlDiag = diagnoseMaterializedRoute(
        cfg,
        clashMode: 'rule',
        domain: 'sub.internal.corp.com',
        packageName: 'com.openai.chatgpt',
      );
      expect(wlDiag.outbound, 'direct');

      final excludeDiag = diagnoseMaterializedRoute(
        cfg,
        clashMode: 'rule',
        ip: '100.64.1.5',
        packageName: 'com.openai.chatgpt',
      );
      expect(excludeDiag.outbound, contains('direct'));
      expect(excludeDiag.matchedRule, contains('路由排除'));

      final globalDiag = diagnoseMaterializedRoute(
        cfg,
        clashMode: 'global',
        domain: 'anything.example.org',
        packageName: 'com.openai.chatgpt',
      );
      expect(globalDiag.outbound, 'proxy');
      expect(
        diagnoseMaterializedRoute(
          cfg,
          clashMode: 'global',
          domain: 'sub.internal.corp.com',
        ).outbound,
        'direct',
      );
      expect(
        diagnoseMaterializedRoute(
          cfg,
          clashMode: 'global',
          ip: '203.0.113.10',
        ).outbound,
        'direct',
      );
      expect(dnsRules.first['domain_suffix'], contains('internal.corp.com'));
      expect(dnsRules.first['server'], 'local');
      expect(dnsRules[1]['clash_mode'], 'global');
      expect(dnsRules[1]['server'], 'remote');
      expect(
        diagnoseMaterializedRoute(
          cfg,
          clashMode: 'global',
          domain: 'doubleclick.net',
        ).outbound,
        'proxy',
      );
    },
  );

  test(
    'MobileTrafficStatsStore aggregates samples & connections, desensitizes hosts, persists, and clears',
    () async {
      final storage = await Directory.systemTemp.createTemp('chengliu-stats-');
      addTearDown(() => storage.delete(recursive: true));
      final statsFile = File(p.join(storage.path, 'traffic_stats.json'));

      expect(
        MobileTrafficStatsStore.desensitizeHost('api.v2.openai.com'),
        '*.openai.com',
      );
      expect(
        MobileTrafficStatsStore.desensitizeHost('192.168.1.5'),
        '192.168.*.*',
      );

      final store = MobileTrafficStatsStore(statsFile);
      await store.load();

      final now = DateTime.now().millisecondsSinceEpoch;
      store.recordTrafficSample(
        timestampMs: now,
        downloadBps: 2000,
        uploadBps: 500,
        downlinkTotal: 4000,
        uplinkTotal: 1000,
        enabled: true,
        retentionDays: 7,
      );
      store.recordConnections(
        connections: const [
          LiveConnection(
            id: 'c1',
            domain: 'api.v2.openai.com',
            destination: '104.18.32.7:443',
            uplinkTotal: 2000,
            downlinkTotal: 8000,
            rule: 'ai_proxy',
            outbound: 'HK-1',
            outboundType: 'tuic',
            packageName: 'com.openai.chatgpt',
            appName: 'ChatGPT',
          ),
          LiveConnection(
            id: 'c2',
            domain: 'weixin.qq.com',
            destination: '101.91.42.10:443',
            uplinkTotal: 500,
            downlinkTotal: 1500,
            rule: 'cn_direct',
            outbound: 'direct',
            outboundType: 'direct',
            packageName: 'com.tencent.mm',
            appName: '微信',
          ),
        ],
        timestampMs: now,
        enabled: true,
        desensitize: true,
        retentionDays: 7,
      );
      await store.save();

      final snap = store.snapshot(enabled: true, retentionDays: 7);
      expect(snap.totalDownloadBytes, greaterThanOrEqualTo(8000));
      expect(snap.proxyDownloadBytes, 8000);
      expect(snap.byApp.first.key, 'com.openai.chatgpt');
      expect(snap.byDomain.any((e) => e.key == '*.openai.com'), isTrue);
      expect(snap.byRule.any((e) => e.key == 'ai_proxy'), isTrue);

      // Reload from disk and verify persistence.
      final reloaded = MobileTrafficStatsStore(statsFile);
      await reloaded.load();
      expect(
        reloaded.snapshot(enabled: true, retentionDays: 7).byApp.first.label,
        'ChatGPT',
      );

      await reloaded.clear();
      expect(
        reloaded.snapshot(enabled: true, retentionDays: 7).totalBytes,
        0,
      );
      expect(
        reloaded.snapshot(enabled: true, retentionDays: 7).byApp,
        isEmpty,
      );
    },
  );

  test(
    'Android reconnect honors the offline mode and ignores stale outlet probes',
    () async {
      final storage = await Directory.systemTemp.createTemp('chengliu-mode-');
      addTearDown(() => storage.delete(recursive: true));
      final bridge = _FakeAndroidVpnBridge();
      final backend = MobileClientBackend(
        platformLabel: 'Android',
        vpnBridge: bridge,
        storageDirectory: storage,
      );
      await backend.initApp();
      final preview = await backend.previewImportFile(
        p.absolute('..', '..', 'tests', 'fixtures', 'valid_minimal.json'),
      );
      final staged = await backend.stageRules(
        preview.previewId,
        consentRawSha256: preview.rawSha256,
        consentHttpRules: true,
      );
      final saved = await backend.commitProfile(
        staged.stagedId,
        profileName: '模式测试',
        activate: true,
      );
      await backend.connect(saved.id, saved.revision);
      addTearDown(() async => backend.disconnect());
      await backend.setRoutingMode(LocalProxyRoutingMode.direct);
      await backend.disconnect();
      await backend.setRoutingMode(LocalProxyRoutingMode.rule);
      expect(bridge.lastClashMode, 'direct');
      await backend.connect(saved.id, saved.revision);
      expect(bridge.lastClashMode, 'rule');
      expect(
        (await backend.getSnapshot()).effectiveRoutingMode,
        LocalProxyRoutingMode.rule,
      );

      const proxy = OutletIpInfo(ip: '192.0.2.1', countryCode: 'HK');
      const direct = OutletIpInfo(ip: '192.0.2.2', countryCode: 'CN');
      bridge.outlet = Future.value(proxy);
      await backend.refreshOutletIp();
      expect((await backend.getSnapshot()).outletIp, proxy.ip);
      final slow = Completer<OutletIpInfo?>();
      bridge.outlet = slow.future;
      final previous = backend.refreshOutletIp();
      final switched = await backend.setRoutingMode(LocalProxyRoutingMode.direct);
      expect(switched.outletIp, isNull);
      expect(switched.outletCountryCode, isNull);
      expect(switched.reachability, ReachabilityState.unchecked);
      bridge.outlet = Future.value(direct);
      expect(await backend.refreshOutletIp(), direct);
      slow.complete(proxy);
      expect(await previous, isNull);
      final current = await backend.getSnapshot();
      expect(current.outletIp, direct.ip);
      expect(current.outletCountryCode, direct.countryCode);
    },
  );

  test(
    'MobileClientBackend live-switches routing mode, ingests full telemetry, watches connections, and detects pending mobile settings',
    () async {
      final storage = await Directory.systemTemp.createTemp('chengliu-live-');
      addTearDown(() => storage.delete(recursive: true));
      final bridge = _FakeAndroidVpnBridge();
      final backend = MobileClientBackend(
        platformLabel: 'Android',
        vpnBridge: bridge,
        storageDirectory: storage,
      );
      await backend.initApp();

      final fixture = p.normalize(
        p.join(
          Directory.current.path,
          '..',
          '..',
          'tests',
          'fixtures',
          'valid_minimal.json',
        ),
      );
      final preview = await backend.previewImportFile(fixture);
      final staged = await backend.stageRules(
        preview.previewId,
        consentRawSha256: preview.rawSha256,
        consentHttpRules: true,
      );
      final saved = await backend.commitProfile(
        staged.stagedId,
        profileName: '实时增强测试',
        activate: true,
      );

      await backend.connect(saved.id, saved.revision);

      // Live routing mode switch via setClashMode without disconnecting.
      final switched = await backend.setRoutingMode(
        LocalProxyRoutingMode.global,
      );
      expect(bridge.lastClashMode, 'global');
      expect(switched.phase, ConnectionPhase.connected);
      expect(switched.activeRoutingMode, LocalProxyRoutingMode.global);

      // Enriched native traffic telemetry updates snapshot totals/connections/memory.
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      bridge.emitNativeEvent({
        'kind': 'traffic',
        'downloadBps': 512000,
        'uploadBps': 64000,
        'downlinkTotal': 10485760,
        'uplinkTotal': 2097152,
        'connectionsIn': 18,
        'connectionsOut': 15,
        'memoryBytes': 24117248,
        'goroutines': 72,
        'trafficAvailable': true,
        'timestampMs': nowMs,
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final telemetrySnap = await backend.getSnapshot();
      expect(telemetrySnap.downlinkTotal, 10485760);
      expect(telemetrySnap.connectionsIn, 18);
      expect(telemetrySnap.memoryBytes, 24117248);
      expect(telemetrySnap.goroutines, 72);

      // Watching live connections toggles native watcher on subscribe/cancel.
      final connUpdates = <List<LiveConnection>>[];
      final connSub = backend.watchLiveConnections().listen(connUpdates.add);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(bridge.connectionsWatching, isTrue);
      bridge.emitNativeEvent({
        'kind': 'connections',
        'items': [
          {
            'id': 'live-1',
            'network': 'tcp',
            'destination': '1.1.1.1:443',
            'domain': 'cloudflare-dns.com',
            'downlinkTotal': 4096,
            'uplinkTotal': 1024,
            'outbound': '香港 01',
            'packageName': 'com.example.browser',
            'appName': '浏览器',
          },
        ],
      });
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(connUpdates.any((l) => l.any((c) => c.id == 'live-1')), isTrue);
      await connSub.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(bridge.connectionsWatching, isFalse);

      // Reset network & foreground forwarding
      expect(await backend.resetNetworkConnections(), isTrue);
      expect(bridge.resetNetworkCount, 1);
      await backend.setAppForeground(false);
      expect(bridge.lastAppForeground, isFalse);

      // Updating mobile settings that alter TUN/rules marks hasPendingConfig true.
      final prefs = telemetrySnap.preferences;
      await backend.updatePreferences(
        prefs.copyWith(
          mobile: prefs.mobile.copyWith(
            localWhitelistDomains: const ['bypass.example.com'],
          ),
        ),
      );
      expect((await backend.getSnapshot()).hasPendingConfig, isTrue);

      await backend.disconnect();
    },
  );

  test(
    'materializeAndroidRuntimeConfig protects TUN DNS & FakeIP from route exclusions, degrades IPv6 when unavailable, and auto-sets default_domain_resolver',
    () {
      final raw = <String, dynamic>{
        'inbounds': [
          {
            'type': 'tun',
            'tag': 'tun-in',
            'address': ['172.19.0.1/30'],
            'route_exclude_address': ['172.19.0.0/30', '172.16.0.0/12'],
            'auto_route': true,
            'strict_route': true,
          },
        ],
        'dns': {
          'servers': [
            {
              'tag': 'dns-remote',
              'type': 'https',
              'server': '1.1.1.1',
              'detour': 'proxy',
            },
            {'tag': 'dns-direct', 'type': 'udp', 'server': '223.5.5.5'},
            {
              'tag': 'dns-fakeip',
              'type': 'fakeip',
              'inet4_range': '198.18.0.0/15',
            },
          ],
          'final': 'dns-remote',
          'strategy': 'ipv4_only',
        },
        'outbounds': [
          {
            'type': 'selector',
            'tag': 'proxy',
            'outbounds': ['node-1'],
            'default': 'node-1',
          },
          {'type': 'vless', 'tag': 'node-1', 'server': 'node.example.com'},
          {'type': 'direct', 'tag': 'direct'},
        ],
        'route': {
          'rules': [
            {'action': 'sniff'},
          ],
          'final': 'proxy',
        },
      };

      // 1. Default settings: TUN subnet/DNS & FakeIP are protected from route_exclude_address,
      //    and route.default_domain_resolver is wired to dns-direct.
      final defaultMat = materializeAndroidRuntimeConfig(
        raw,
        cacheDbPath: '/data/cache.db',
        clashApiPort: 19999,
        clashApiSecret: 'sec',
        mobileSettings: const MobileProxySettings(
          tun: MobileTunSettings(
            customExcludeCidrs: ['198.18.0.0/15'],
          ),
        ),
      );
      final tun1 = (defaultMat.config['inbounds'] as List).single as Map;
      final excludes1 = (tun1['route_exclude_address'] as List).cast<String>();
      expect(excludes1, isNot(contains('172.19.0.0/30')));
      expect(excludes1, isNot(contains('172.16.0.0/12')));
      expect(excludes1, isNot(contains('198.18.0.0/15')));
      expect(
        diagnoseMaterializedRoute(defaultMat.config, ip: '172.19.0.2').matchedRule,
        isNot(contains('路由排除')),
      );
      expect(
        diagnoseMaterializedRoute(defaultMat.config, ip: '198.18.0.5').matchedRule,
        isNot(contains('路由排除')),
      );
      expect(
        diagnoseMaterializedRoute(defaultMat.config, ip: '172.16.10.1').matchedRule,
        contains('路由排除'),
      );
      expect(
        diagnoseMaterializedRoute(defaultMat.config, ip: '192.168.1.1').matchedRule,
        contains('路由排除'),
      );
      expect(defaultMat.config['route']['default_domain_resolver'], 'dns-direct');

      // 2. User selects preferIpv4 on a dual-stack network: TUN gets IPv6, IPv6 DNS is never
      //    excluded by fc00::/7, and explicit profile dns.strategy='ipv4_only' is preserved.
      final dualMat = materializeAndroidRuntimeConfig(
        raw,
        cacheDbPath: '/data/cache.db',
        clashApiPort: 19999,
        clashApiSecret: 'sec',
        physicalIpv6Available: true,
        mobileSettings: const MobileProxySettings(
          tun: MobileTunSettings(ipStrategy: MobileIpStrategy.preferIpv4),
        ),
      );
      final tun2 = (dualMat.config['inbounds'] as List).single as Map;
      expect(tun2['address'], contains('fdfe:dcba:9876::1/126'));
      expect(
        diagnoseMaterializedRoute(
          dualMat.config,
          ip: 'fdfe:dcba:9876::2',
        ).matchedRule,
        isNot(contains('路由排除')),
      );
      expect(
        (tun2['route_exclude_address'] as List).cast<String>(),
        contains('fe80::/10'),
      );
      expect(dualMat.config['dns']['strategy'], 'ipv4_only');

      // 3. User selects preferIpv6 on an IPv4-only Wi-Fi: automatically degrades to IPv4-only.
      final degradedMat = materializeAndroidRuntimeConfig(
        raw,
        cacheDbPath: '/data/cache.db',
        clashApiPort: 19999,
        clashApiSecret: 'sec',
        physicalIpv6Available: false,
        mobileSettings: const MobileProxySettings(
          tun: MobileTunSettings(ipStrategy: MobileIpStrategy.preferIpv6),
        ),
      );
      final tun3 = (degradedMat.config['inbounds'] as List).single as Map;
      expect(tun3['address'], ['172.19.0.1/30']);
      expect(degradedMat.config['dns']['strategy'], 'ipv4_only');
    },
  );

  test(
    'MobileTunSettings defaults to gVisor and migrates legacy v1 mixed configs while preserving explicit v2 choices',
    () {
      const defaults = MobileTunSettings();
      expect(defaults.stack, MobileTunStack.gvisor);
      expect(defaults.strictRoute, isFalse);
      expect(defaults.ipStrategy, MobileIpStrategy.ipv4Only);

      // Legacy v1 config (missing schema_version) with old `mixed` default upgrades to gVisor.
      expect(
        MobileTunSettings.fromJson(const {'stack': 'mixed'}).stack,
        MobileTunStack.gvisor,
      );
      expect(
        MobileTunSettings.fromJson(const <String, dynamic>{}).stack,
        MobileTunStack.gvisor,
      );
      // Explicit non-default legacy choice (`system`) is preserved.
      expect(
        MobileTunSettings.fromJson(const {'stack': 'system'}).stack,
        MobileTunStack.system,
      );
      // Explicit v2 user selection of `mixed` is preserved on round-trip.
      const explicitMixed = MobileTunSettings(stack: MobileTunStack.mixed);
      final encoded = explicitMixed.toJson();
      expect(encoded['schema_version'], MobileTunSettings.currentSchemaVersion);
      expect(MobileTunSettings.fromJson(encoded).stack, MobileTunStack.mixed);
    },
  );

  test(
    'materializeAndroidRuntimeConfig forces gVisor under Per-App Whitelist and preserves Mixed/System otherwise',
    () {
      final raw = <String, dynamic>{
        'inbounds': [
          {'type': 'tun', 'tag': 'tun-in', 'address': ['172.19.0.1/30']},
        ],
        'outbounds': [
          {
            'type': 'selector',
            'tag': 'proxy',
            'outbounds': ['node-1'],
            'default': 'node-1',
          },
          {'type': 'vless', 'tag': 'node-1', 'server': 'node.example.com'},
          {'type': 'direct', 'tag': 'direct'},
        ],
        'route': {'final': 'proxy'},
      };

      for (final requested in [MobileTunStack.mixed, MobileTunStack.system]) {
        final whitelistMat = materializeAndroidRuntimeConfig(
          raw,
          cacheDbPath: '/data/cache.db',
          clashApiPort: 19999,
          clashApiSecret: 'sec',
          mobileSettings: MobileProxySettings(
            perApp: const PerAppSettings(
              mode: PerAppMode.include,
              packages: ['com.android.chrome'],
            ),
            tun: MobileTunSettings(stack: requested),
          ),
        );
        final tun = (whitelistMat.config['inbounds'] as List).single as Map;
        expect(whitelistMat.effectiveTunStack, 'gvisor');
        expect(tun['stack'], 'gvisor');
      }

      final blacklistMixed = materializeAndroidRuntimeConfig(
        raw,
        cacheDbPath: '/data/cache.db',
        clashApiPort: 19999,
        clashApiSecret: 'sec',
        mobileSettings: const MobileProxySettings(
          perApp: PerAppSettings(
            mode: PerAppMode.exclude,
            packages: ['com.tencent.mm'],
          ),
          tun: MobileTunSettings(stack: MobileTunStack.mixed),
        ),
      );
      final tun = (blacklistMixed.config['inbounds'] as List).single as Map;
      expect(blacklistMixed.effectiveTunStack, 'mixed');
      expect(tun['stack'], 'mixed');
    },
  );

  test(
    'MobileClientBackend sets excludeSelf=true for gVisor and excludeSelf=false for Mixed/System stacks',
    () async {
      final storage = await Directory.systemTemp.createTemp('chengliu-stack-');
      addTearDown(() => storage.delete(recursive: true));
      final bridge = _FakeAndroidVpnBridge();
      final backend = MobileClientBackend(
        platformLabel: 'Android',
        vpnBridge: bridge,
        storageDirectory: storage,
      );
      await backend.initApp();

      final fixture = p.normalize(
        p.join(
          Directory.current.path,
          '..',
          '..',
          'tests',
          'fixtures',
          'valid_minimal.json',
        ),
      );
      final preview = await backend.previewImportFile(fixture);
      final staged = await backend.stageRules(
        preview.previewId,
        consentRawSha256: preview.rawSha256,
        consentHttpRules: true,
      );
      final saved = await backend.commitProfile(
        staged.stagedId,
        profileName: '协议栈自排除测试',
        activate: true,
      );

      // 1. Default stack is gVisor -> excludeSelf=true.
      await backend.connect(saved.id, saved.revision);
      expect(bridge.lastExcludeSelf, isTrue);
      var runtimeMap =
          jsonDecode(await File(bridge.lastStartedConfigPath!).readAsString())
              as Map<String, dynamic>;
      expect((runtimeMap['inbounds'] as List).first['stack'], 'gvisor');
      await backend.disconnect();

      // 2. Explicit Mixed stack without Per-App Whitelist -> excludeSelf=false.
      final prefs = (await backend.getSnapshot()).preferences;
      await backend.updatePreferences(
        prefs.copyWith(
          mobile: prefs.mobile.copyWith(
            tun: prefs.mobile.tun.copyWith(stack: MobileTunStack.mixed),
          ),
        ),
      );
      await backend.connect(saved.id, saved.revision);
      expect(bridge.lastExcludeSelf, isFalse);
      runtimeMap =
          jsonDecode(await File(bridge.lastStartedConfigPath!).readAsString())
              as Map<String, dynamic>;
      expect((runtimeMap['inbounds'] as List).first['stack'], 'mixed');
      await backend.disconnect();

      // 3. Explicit Mixed stack WITH Per-App Whitelist -> forced gVisor & excludeSelf=true.
      final prefs2 = (await backend.getSnapshot()).preferences;
      await backend.updatePreferences(
        prefs2.copyWith(
          mobile: prefs2.mobile.copyWith(
            perApp: const PerAppSettings(
              mode: PerAppMode.include,
              packages: ['com.android.chrome'],
            ),
            tun: prefs2.mobile.tun.copyWith(stack: MobileTunStack.mixed),
          ),
        ),
      );
      await backend.connect(saved.id, saved.revision);
      expect(bridge.lastExcludeSelf, isTrue);
      runtimeMap =
          jsonDecode(await File(bridge.lastStartedConfigPath!).readAsString())
              as Map<String, dynamic>;
      expect((runtimeMap['inbounds'] as List).first['stack'], 'gvisor');
      await backend.disconnect();
    },
  );
}

class _FakeAndroidVpnBridge extends AndroidVpnBridge {
  _FakeAndroidVpnBridge({this.appVersion = '1.0.1'}) {
    _status = _buildStatus(state: 'stopped', message: '已断开', vpnPermission: false);
  }

  final String appVersion;
  final _nativeEvents = StreamController<Map<String, dynamic>>.broadcast();
  late AndroidVpnStatus _status;

  int requestCount = 0;
  bool denyNextPermission = false;
  String? lastStartedConfigPath;
  bool? lastExcludeSelf;
  String? lastSelectedGroup;
  String? lastSelectedNode;
  String? lastInstalledApk;
  String? lastClashMode;
  Future<OutletIpInfo?>? outlet;
  int resetNetworkCount = 0;
  bool connectionsWatching = false;
  bool? lastAppForeground;

  AndroidVpnStatus _buildStatus({
    required String state,
    required String message,
    required bool vpnPermission,
    String activeGroup = '',
    String activeNode = '',
  }) => AndroidVpnStatus.fromMap({
    'state': state,
    'message': message,
    'coreAvailable': true,
    'runtimeAvailable': true,
    'runtimeVersion': '1.14.10',
    'vpnPermission': vpnPermission,
    'notificationPermission': true,
    'appVersion': appVersion,
    'supportedAbis': ['arm64-v8a', 'armeabi-v7a'],
    'activeGroup': activeGroup,
    'activeNode': activeNode,
    'clashMode': lastClashMode ?? 'rule',
  });

  void emitNativeEvent(Map<String, dynamic> event) {
    _nativeEvents.add(event);
  }

  @override
  bool get isSupported => true;

  @override
  Stream<Map<String, dynamic>> events() => _nativeEvents.stream;

  @override
  Future<AndroidVpnStatus> status() async => _status;

  @override
  Future<bool> requestPermission() async {
    requestCount++;
    if (denyNextPermission) {
      denyNextPermission = false;
      return false;
    }
    _status = _buildStatus(
      state: 'stopped',
      message: '已断开',
      vpnPermission: true,
    );
    return true;
  }

  @override
  Future<bool> requestNotificationPermission() async => true;

  @override
  Future<({bool ok, String? message})> checkConfig(String configJson) async =>
      (ok: true, message: null);

  @override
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
    lastStartedConfigPath = configPath;
    lastClashMode = routingMode ?? lastClashMode;
    lastExcludeSelf = excludeSelf;
    _status = _buildStatus(
      state: 'running',
      message: '代理服务运行中',
      vpnPermission: true,
      activeNode: activeNode ?? '',
    );
    return _status;
  }

  @override
  Future<({bool ok, String? mode, String? message})> setClashMode(
    String mode,
  ) async {
    lastClashMode = mode;
    _status = _buildStatus(
      state: _status.state,
      message: _status.message,
      vpnPermission: _status.vpnPermission,
      activeGroup: _status.activeGroup,
      activeNode: _status.activeNode,
    );
    return (ok: true, mode: mode, message: null);
  }

  @override
  Future<OutletIpInfo?> probeOutletIp() async => outlet;

  @override
  Future<({bool ok, String? message})> resetNetwork() async {
    resetNetworkCount++;
    return (ok: true, message: null);
  }

  @override
  Future<bool> closeConnection(String id) async => true;

  @override
  Future<bool> closeAllConnections() async => true;

  @override
  Future<void> setAppInForeground(bool foreground) async {
    lastAppForeground = foreground;
  }

  @override
  Future<void> setConnectionsWatching(bool watching) async {
    connectionsWatching = watching;
  }

  @override
  Future<List<LiveConnection>> getConnectionsSnapshot() async => const [];

  @override
  Future<void> updateAutomationConfig({
    required bool autoConnectAtBoot,
    required List<String> allowedAutomationPackages,
  }) async {}

  @override
  Future<AndroidVpnStatus> stop() async {
    _status = _buildStatus(
      state: 'stopped',
      message: '已断开',
      vpnPermission: true,
    );
    return _status;
  }

  @override
  Future<({bool ok, String? selected, String? message})> selectOutbound({
    required String groupTag,
    required String outboundTag,
  }) async {
    lastSelectedGroup = groupTag;
    lastSelectedNode = outboundTag;
    _status = _buildStatus(
      state: 'running',
      message: '代理服务运行中',
      vpnPermission: true,
      activeGroup: groupTag,
      activeNode: outboundTag,
    );
    return (ok: true, selected: outboundTag, message: null);
  }

  @override
  Future<void> clearLogs() async {}

  @override
  Future<({bool launched, bool needsPermission, String? message})> installApk(
    String apkPath,
  ) async {
    lastInstalledApk = apkPath;
    return (launched: true, needsPermission: false, message: null);
  }
}
