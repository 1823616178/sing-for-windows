import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:chengliu/main.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/state/client_controller.dart';

import 'fake_client_backend.dart';

Widget _buildDesktopApp(FakeClientBackend backend) => ProviderScope(
  overrides: [clientBackendProvider.overrideWithValue(backend)],
  child: const ChengliuApp(enableDesktopHost: false),
);

void main() {
  test('AppRouting normalizes process names/paths, rejects protected exes, and round-trips JSON', () {
    expect(
      normalizeWindowsProcessValue(' chrome ', AppMatchKind.processName).value,
      'chrome.exe',
    );
    expect(
      normalizeWindowsProcessValue(
        r'"C:/Program Files/WeChat/WeChat.exe"',
        AppMatchKind.processPath,
      ).value,
      r'C:\Program Files\WeChat\WeChat.exe',
    );
    expect(
      normalizeWindowsProcessValue('sing-box.exe', AppMatchKind.processName)
          .value,
      isNull,
    );
    expect(
      normalizeWindowsProcessValue(
        r'relative\app.exe',
        AppMatchKind.processPath,
      ).value,
      isNull,
    );

    const routing = AppRouting(
      rules: [
        AppRule(
          value: 'chrome.exe',
          matchKind: AppMatchKind.processName,
          target: AppRuleTarget.proxy,
          label: 'Google Chrome',
        ),
        AppRule(
          value: r'C:\Program Files\Tencent\WeChat\WeChat.exe',
          matchKind: AppMatchKind.processPath,
          target: AppRuleTarget.direct,
          label: '微信',
        ),
      ],
      fallback: IpTarget.direct,
    );
    expect(AppRouting.fromJson(routing.toJson()), routing);
  });

  testWidgets(
    'Desktop UI opens Windows per-app dialog, adds discovered & manual apps, saves whitelist fallback, and marks pending config',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 860);
      tester.view.devicePixelRatio = 1.0;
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
      await tester.pumpWidget(_buildDesktopApp(backend));
      await tester.pumpAndSettle();

      Future<void> tap(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.tap(finder);
        await tester.pumpAndSettle();
        await tester.pump(const Duration(milliseconds: 300));
      }

      // Overview exposes quick chip for Windows per-app routing.
      expect(find.text('区分软件代理'), findsOneWidget);

      // Navigate to Settings -> open Windows per-app routing dialog.
      await tap(find.byTooltip('设置'));
      expect(find.text('区分软件代理（按进程分流）'), findsOneWidget);
      await tap(find.text('管理软件'));

      expect(find.text('区分软件代理（Windows 进程分流）'), findsOneWidget);
      // Running non-system apps shown; system svchost hidden by default.
      expect(find.text('Google Chrome'), findsOneWidget);
      expect(find.text('微信'), findsOneWidget);
      expect(find.text('svchost'), findsNothing);

      // One-click add Google Chrome as Proxy.
      final chromeRow = find.byKey(const ValueKey('windows-app-chrome.exe'));
      await tap(find.descendant(of: chromeRow, matching: find.text('代理')));

      // Manually add a CLI tool process name.
      await tester.enterText(
        find.widgetWithText(TextField, '输入进程名，如 chrome.exe、WeChat.exe'),
        'curl',
      );
      await tap(find.text('添加'));
      expect(find.text('curl.exe'), findsOneWidget);

      // Switch unmatched fallback to whitelist mode ("其余直连（仅代理已选）").
      await tap(find.text('其余直连（仅代理已选）'));

      // Save rules.
      await tap(find.text('保存软件规则'));

      final snap = await backend.getSnapshot();
      expect(snap.preferences.appRouting.fallback, IpTarget.direct);
      expect(
        snap.preferences.appRouting.rules.map((r) => r.value),
        containsAll(['chrome.exe', 'curl.exe']),
      );
      expect(snap.hasPendingConfig, isTrue);
      expect(find.textContaining('2 个软件 · 其余直连'), findsOneWidget);
    },
  );
}
