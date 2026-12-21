import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:chengliu/bridge/android_vpn_bridge.dart';
import 'package:chengliu/bridge/mobile_client_backend.dart';
import 'package:chengliu/bridge/mobile_config_materializer.dart';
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
      expect(tun['address'], contains('fdfe:dcba:9876::1/126'));
      expect(tun['route_exclude_address'], contains('172.27.88.0/30'));

      final rules = (cfg['route']['rules'] as List).cast<Map>();
      expect(rules[0]['action'], 'sniff');
      expect(rules[1]['action'], 'hijack-dns');
      expect(rules[2]['ip_is_private'], isTrue);
      expect(rules[3]['ip_cidr'], ['203.0.113.0/24']);
      expect(rules[3]['outbound'], 'direct');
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
}

class _FakeAndroidVpnBridge extends AndroidVpnBridge {
  _FakeAndroidVpnBridge({this.appVersion = '1.0.1'}) {
    _status = _buildStatus(state: 'stopped', message: '已断开', vpnPermission: false);
  }

  final String appVersion;
  final _nativeEvents = StreamController<Map<String, dynamic>>.broadcast();
  late AndroidVpnStatus _status;

  int requestCount = 0;
  String? lastStartedConfigPath;
  String? lastSelectedGroup;
  String? lastSelectedNode;
  String? lastInstalledApk;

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
  }) async {
    lastStartedConfigPath = configPath;
    _status = _buildStatus(
      state: 'running',
      message: '代理服务运行中',
      vpnPermission: true,
      activeNode: activeNode ?? '',
    );
    return _status;
  }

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
