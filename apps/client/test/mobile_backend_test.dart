import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:chengliu/bridge/mobile_client_backend.dart';
import 'package:chengliu/bridge/android_vpn_bridge.dart';
import 'package:chengliu/models/client_models.dart';

void main() {
  test('mobile backend exposes a safe preview snapshot', () async {
    final backend = MobileClientBackend(platformLabel: 'Android');
    final snapshot = await backend.initApp();

    expect(snapshot.capabilities.supportsTun, isTrue);
    expect(snapshot.capabilities.supportsLocalProxy, isFalse);
    expect(snapshot.capabilities.canInstallCore, isFalse);
    expect(snapshot.core.targetArch, 'Android');
    expect(snapshot.phase, ConnectionPhase.disconnected);
  });

  test(
    'mobile backend persists UI preferences without touching Windows APIs',
    () async {
      final backend = MobileClientBackend(platformLabel: 'macOS');
      final prefs = (await backend.initApp()).preferences.copyWith(
        highContrast: true,
      );

      await backend.updatePreferences(prefs);
      expect((await backend.getSnapshot()).preferences.highContrast, isTrue);
      expect((await backend.getSnapshot()).capabilities.supportsTray, isFalse);
    },
  );

  test(
    'mobile backend reports unsupported network operations clearly',
    () async {
      final backend = MobileClientBackend(platformLabel: 'Android');

      expect(
        () => backend.portalHealth('https://example.invalid'),
        throwsA(
          isA<ClientError>().having(
            (error) => error.code,
            'code',
            'unsupported_platform',
          ),
        ),
      );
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

  test('mobile backend imports and persists a TUN profile', () async {
    final storage = await Directory.systemTemp.createTemp('chengliu-mobile-');
    addTearDown(() => storage.delete(recursive: true));
    final backend = MobileClientBackend(
      platformLabel: 'Android',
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

    expect(preview.canStageRules, isTrue);
    expect(preview.summary.tunInterfaceName, 'ChengliuTest');
    final staged = await backend.stageRules(
      preview.previewId,
      consentRawSha256: preview.rawSha256,
      consentHttpRules: true,
    );
    final saved = await backend.commitProfile(
      staged.stagedId,
      profileName: '测试配置',
      activate: true,
    );

    expect(saved.name, '测试配置');
    expect(saved.isActive, isTrue);
    final snapshot = await backend.getSnapshot();
    expect(snapshot.activeProfileId, saved.id);
    expect(snapshot.profiles.single.name, '测试配置');

    final reloaded = MobileClientBackend(
      platformLabel: 'Android',
      storageDirectory: storage,
    );
    final restored = await reloaded.initApp();
    expect(restored.activeProfileId, saved.id);
    expect(restored.profiles.single.revision, 1);
  });

  test(
    'mobile backend starts a saved profile through the libbox bridge',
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

      final session = await backend.connect(saved.id, saved.revision);
      expect(session, startsWith('android-'));
      expect((await backend.getSnapshot()).phase, ConnectionPhase.connected);
      expect(bridge.requestCount, 1);

      await backend.disconnect(sessionId: session);
      expect((await backend.getSnapshot()).phase, ConnectionPhase.disconnected);
    },
  );
}

class _FakeAndroidVpnBridge extends AndroidVpnBridge {
  AndroidVpnStatus _status = AndroidVpnStatus.fromMap({
    'state': 'stopped',
    'message': '已断开',
    'coreAvailable': true,
    'runtimeAvailable': true,
    'runtimeVersion': '1.14.10',
    'vpnPermission': false,
  });

  int requestCount = 0;

  @override
  bool get isSupported => true;

  @override
  Future<AndroidVpnStatus> status() async => _status;

  @override
  Future<bool> requestPermission() async {
    requestCount++;
    _status = AndroidVpnStatus.fromMap({
      'state': 'stopped',
      'message': '已断开',
      'coreAvailable': true,
      'runtimeAvailable': true,
      'runtimeVersion': '1.14.10',
      'vpnPermission': true,
    });
    return true;
  }

  @override
  Future<AndroidVpnStatus> start({String? configPath}) async {
    _status = AndroidVpnStatus.fromMap({
      'state': 'running',
      'message': '代理服务运行中',
      'coreAvailable': true,
      'runtimeAvailable': true,
      'runtimeVersion': '1.14.10',
      'vpnPermission': true,
    });
    return _status;
  }

  @override
  Future<AndroidVpnStatus> stop() async {
    _status = AndroidVpnStatus.fromMap({
      'state': 'stopped',
      'message': '已断开',
      'coreAvailable': true,
      'runtimeAvailable': true,
      'runtimeVersion': '1.14.10',
      'vpnPermission': true,
    });
    return _status;
  }
}
