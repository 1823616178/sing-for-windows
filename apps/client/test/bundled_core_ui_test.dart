import 'package:chengliu/main.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_client_backend.dart';

Widget _buildApp(FakeClientBackend backend) {
  return ProviderScope(
    overrides: [clientBackendProvider.overrideWithValue(backend)],
    child: const ChengliuApp(enableDesktopHost: false),
  );
}

void main() {
  testWidgets(
    'Bundled core displays offline-ready copy, restore label and GPLv3 notice',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final base = FakeClientBackend.createSampleConnectedSnapshot();
      final bundledReady = AppSnapshot(
        seq: base.seq,
        phase: base.phase,
        reachability: base.reachability,
        core: const CoreInfo(
          targetVersion: '1.14.10',
          targetArch: 'windows/amd64',
          installed: true,
          verified: true,
          bundled: true,
          installedVersion: '1.14.10',
          installedArch: 'windows/amd64',
          exeSha256:
              '60b7336156e510111d69ebe58a82d3cef4f96450ee1c4aa65927bd2c4bf4f663',
          zipSha256:
              'd7511909646e200c4e37ca518755d9c111d890eb41db7314e88c92c5f8005a77',
          sourceUrl:
              'https://github.com/SagerNet/sing-box/releases/download/v1.14.10/sing-box-1.14.10-windows-amd64.zip',
          downloadSizeBytes: 31424990,
          buildTags: ['with_quic', 'with_clash_api'],
        ),
        activeProfileId: base.activeProfileId,
        profiles: base.profiles,
        controlApiHealthy: base.controlApiHealthy,
        elapsedSecs: base.elapsedSecs,
        trafficHistory: base.trafficHistory,
        logs: base.logs,
        recoveryItems: base.recoveryItems,
        preferences: base.preferences,
        capabilities: base.capabilities,
      );

      final backend = FakeClientBackend(initial: bundledReady);
      await tester.pumpWidget(_buildApp(backend));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('设置'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('代理核心组件（sing-box）'));
      await tester.pumpAndSettle();

      expect(find.text('内置 · 已就绪'), findsOneWidget);
      expect(find.text('重新校验内置核心'), findsOneWidget);
      expect(
        find.textContaining('v1.14.10 · windows/amd64 · 已内置于安装包'),
        findsOneWidget,
      );

      final gplNotice = find.textContaining('SagerNet/sing-box v1.14.10（GPLv3');
      await tester.ensureVisible(gplNotice);
      await tester.pumpAndSettle();
      expect(gplNotice, findsOneWidget);
    },
  );

  testWidgets('Bundled unverified core shows offline restore call-to-action', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final base = FakeClientBackend.createSampleConnectedSnapshot(
      phase: ConnectionPhase.missingCore,
    );
    final bundledMissing = AppSnapshot(
      seq: base.seq,
      phase: ConnectionPhase.missingCore,
      reachability: base.reachability,
      core: const CoreInfo(
        targetVersion: '1.14.10',
        targetArch: 'windows/amd64',
        installed: false,
        verified: false,
        bundled: true,
        exeSha256: '',
        zipSha256:
            'd7511909646e200c4e37ca518755d9c111d890eb41db7314e88c92c5f8005a77',
        sourceUrl:
            'https://github.com/SagerNet/sing-box/releases/download/v1.14.10/sing-box-1.14.10-windows-amd64.zip',
        downloadSizeBytes: 31424990,
        buildTags: [],
      ),
      activeProfileId: base.activeProfileId,
      profiles: base.profiles,
      controlApiHealthy: false,
      elapsedSecs: 0,
      trafficHistory: const [],
      logs: const [],
      recoveryItems: const [],
      preferences: base.preferences,
      capabilities: base.capabilities,
    );

    final backend = FakeClientBackend(initial: bundledMissing);
    await tester.pumpWidget(_buildApp(backend));
    await tester.pumpAndSettle();

    expect(find.text('前往设置恢复'), findsOneWidget);
    await tester.tap(find.text('前往设置恢复'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('从内置包恢复安装'));
    await tester.pumpAndSettle();
    expect(find.text('从内置包恢复安装'), findsOneWidget);
  });
}
