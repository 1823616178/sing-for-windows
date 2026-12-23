import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/theme/orbit_theme.dart';
import 'package:chengliu/widgets/connection_cat_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final button = find.byKey(const Key('compact-bottom-power-btn'));

  Widget buildButton(
    ConnectionPhase phase,
    String label, {
    bool reduced = false,
    VoidCallback? onPower,
  }) => MaterialApp(
    theme: buildOrbitTheme(highContrast: reduced),
    home: MediaQuery(
      data: MediaQueryData(
        disableAnimations: reduced,
        textScaler: TextScaler.linear(reduced ? 2 : 1),
      ),
      child: Material(
        child: Center(
          child: SizedBox(
            width: 65,
            height: 54,
            child: ConnectionCatButton(
              phase: phase,
              starting: phase.isBusyStarting,
              disabled: phase == ConnectionPhase.disconnecting,
              powerLabel: label,
              shortLabel: label,
              onPower: onPower ?? () {},
            ),
          ),
        ),
      ),
    ),
  );

  testWidgets('The full button is tappable and a quick double tap acts once', (
    tester,
  ) async {
    var taps = 0;
    await tester.pumpWidget(
      buildButton(ConnectionPhase.disconnected, '连接', onPower: () => taps++),
    );
    await tester.pumpAndSettle();
    expect(tester.getSize(button), const Size(65, 54));
    expect(find.bySemanticsLabel('连接'), findsOneWidget);
    final down = await tester.startGesture(
      tester.getTopLeft(button) + const Offset(4, 4),
    );
    await tester.pump(const Duration(milliseconds: 130));
    expect(
      tester.widget<AnimatedScale>(find.byType(AnimatedScale)).scale,
      lessThan(1),
    );
    await down.up();
    await tester.pump();
    // A second touch here lands on OrbitAction's temporary tap guard.
    await tester.tapAt(tester.getCenter(button));
    await tester.pumpAndSettle();
    expect(taps, 1);
    expect(find.text('连接'), findsOneWidget);
  });

  testWidgets('Connecting animates, success and failure return to idle', (
    tester,
  ) async {
    await tester.pumpWidget(buildButton(ConnectionPhase.starting, '取消'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(tester.binding.hasScheduledFrame, isTrue);
    for (final (phase, label) in [
      (ConnectionPhase.connected, '断开'),
      (ConnectionPhase.failed, '重试'),
      (ConnectionPhase.disconnected, '连接'),
    ]) {
      await tester.pumpWidget(buildButton(phase, label));
      await tester.pumpAndSettle();
      expect(find.text(label), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(tester.binding.hasScheduledFrame, isFalse);
    }
  });

  testWidgets('Reduced motion stays still, disconnecting ignores taps', (
    tester,
  ) async {
    var taps = 0;
    await tester.pumpWidget(
      buildButton(
        ConnectionPhase.disconnecting,
        '断开中',
        reduced: true,
        onPower: () => taps++,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(taps, 0);
    expect(find.text('断开中'), findsOneWidget);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });
}
