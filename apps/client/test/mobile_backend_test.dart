import 'package:flutter_test/flutter_test.dart';

import 'package:chengliu/bridge/mobile_client_backend.dart';
import 'package:chengliu/models/client_models.dart';

void main() {
  test('mobile backend exposes a safe preview snapshot', () async {
    final backend = MobileClientBackend(platformLabel: 'Android');
    final snapshot = await backend.initApp();

    expect(snapshot.capabilities.supportsTun, isFalse);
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
}
