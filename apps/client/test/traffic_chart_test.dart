import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/theme/orbit_theme.dart';
import 'package:chengliu/widgets/traffic_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Rates keep low traffic visible and use binary units', () {
    expect(formatTrafficRate(null), ('—', ''));
    expect(formatTrafficRate(0), ('0', 'B/s'));
    expect(formatTrafficRate(1), ('1', 'B/s'));
    expect(formatTrafficRate(2048), ('2.00', 'KiB/s'));
    expect(formatTrafficRate(4096), ('4.00', 'KiB/s'));
    expect(formatTrafficRate(1048576), ('1.00', 'MiB/s'));
    expect(trafficX(30000, 90000), 0);
    expect(trafficX(45000, 90000), 0.25);
    expect(trafficX(90000, 90000), 1);
  });

  testWidgets('Rate expires even when the bridge sends no further events', (
    t,
  ) async {
    final stamp = DateTime.now().millisecondsSinceEpoch;
    Widget panel(int time) => MaterialApp(
      theme: buildOrbitTheme(highContrast: false),
      home: Scaffold(
        body: TrafficPanel(
          connectedAndHealthy: true,
          downloadBps: 4096,
          uploadBps: 12,
          history: [
            TrafficPoint(timestampMs: time, downloadBps: 4096, uploadBps: 12),
          ],
          narrow: false,
        ),
      ),
    );
    await t.pumpWidget(panel(stamp));
    expect(find.text('4.00'), findsOneWidget);
    expect(find.text('12'), findsOneWidget);
    await t.pump(const Duration(seconds: 3));
    expect(find.text('—'), findsNWidgets(2));
    await t.pumpWidget(panel(stamp + 1));
    expect(find.text('4.00'), findsOneWidget);
  });
}
