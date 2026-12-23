import 'dart:io';
import 'dart:ui' as ui;

import 'package:chengliu/widgets/border_racer.dart';
import 'package:chengliu/widgets/cap_cat.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'Border car accelerates without intercepting input and pauses when hidden',
    (tester) async {
      await tester.runAsync(
        () => ui.FragmentProgram.fromAsset('shaders/cap_cat.frag'),
      );
      const scene = Key('scene');
      const car = Key('car');
      var clicks = 0;
      Future<void> mount({
        bool starting = false,
        bool reduced = false,
        bool mobile = false,
      }) async {
        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: MediaQuery(
              data: MediaQueryData(disableAnimations: reduced),
              child: Center(
                child: RepaintBoundary(
                  key: scene,
                  child: SizedBox(
                    width: 540,
                    height: 290,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        GestureDetector(
                          onTap: () => clicks++,
                          child: const ColoredBox(color: Color(0xff191a20)),
                        ),
                        const Center(child: CapCat(size: 186)),
                        BorderRacer(
                          key: car,
                          fromPowerButton: mobile,
                          starting: starting,
                          connected: false,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
      }

      await mount();
      final sprite = find.descendant(
        of: find.byKey(car),
        matching: find.byType(CustomPaint),
      );
      Offset position() => tester.getCenter(sprite);
      final start = position();
      await tester.tapAt(start);
      expect(clicks, 1);
      Future<double> travel() async {
        final before = position();
        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 40));
        }
        return (position() - before).distance;
      }

      final cruise = await travel();
      expect(cruise, greaterThan(28));
      await mount(starting: true);
      expect(await travel(), greaterThan(cruise * 2));
      if (const bool.fromEnvironment('PET_PREVIEW')) {
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(scene),
        );
        await tester.runAsync(() async {
          final image = await boundary.toImage(pixelRatio: 2);
          final png = await image.toByteData(format: ui.ImageByteFormat.png);
          await File(
            'build/pets-preview.png',
          ).writeAsBytes(png!.buffer.asUint8List());
          image.dispose();
        });
      }
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      expect(await travel(), 0);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await mount(reduced: true);
      expect(await travel(), 0);

      await mount(mobile: true);
      final origin = tester.getRect(find.byKey(scene)).bottomCenter;
      expect(position().dx, closeTo(origin.dx, 9));
      expect(position().dy, inInclusiveRange(origin.dy - 30, origin.dy));
      expect(await travel(), greaterThan(70));
      await tester.tapAt(position());
      expect(clicks, 2);
    },
  );
}
