import 'dart:ui' as ui;

import 'package:chengliu/widgets/cap_cat.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

const _scene = ValueKey('scene');

Future<void> _mount(WidgetTester tester, {bool reduced = false}) async {
  await tester.runAsync(
    () => ui.FragmentProgram.fromAsset('shaders/cap_cat.frag'),
  );
  await tester.pumpWidget(
    Directionality(
      textDirection: TextDirection.ltr,
      child: MediaQuery(
        data: MediaQueryData(disableAnimations: reduced),
        child: const Center(
          child: RepaintBoundary(key: _scene, child: CapCat(size: 100)),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<List<int>> _pixels(WidgetTester tester) async {
  final scene = tester.renderObject<RenderRepaintBoundary>(find.byKey(_scene));
  final data = await tester.runAsync(() async {
    final image = await scene.toImage();
    try {
      final bytes = await image.toByteData();
      return bytes!.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  });
  return data!;
}

// Sample the golden ball at paw height on the 240 x 100 test stage.
void _expectCatch(List<int> pixels, int x) {
  final i = 4 * (64 * 240 + x);
  expect(pixels[i], greaterThan(235));
  expect(pixels[i + 1], greaterThan(150));
  expect(pixels[i + 2], lessThan(115));
  expect(pixels[i + 3], 255);
}

void main() {
  testWidgets('Each animal can start a rally and the trio returns to rest', (
    tester,
  ) async {
    await _mount(tester);
    final idle = await _pixels(tester);
    expect(idle[3], 0);
    for (final x in [42, 116, 196]) {
      expect(idle[4 * (52 * 240 + x) + 3], 255);
    }

    // A second tap can immediately take over an ongoing pass.
    for (final (label, x) in [
      ('戴领结的小鼠', 60),
      ('戴瓶盖帽的小猫', 92),
      ('戴金牌的斗牛犬', 172),
    ]) {
      await tester.tap(find.bySemanticsLabel(label));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 180));
      _expectCatch(await _pixels(tester), x);
    }
    for (final x in [92, 60, 172]) {
      await tester.pump(const Duration(milliseconds: 600));
      _expectCatch(await _pixels(tester), x);
    }
    await tester.pumpAndSettle();
    expect(await _pixels(tester), orderedEquals(idle));
  });

  testWidgets('Idle play rotates the first throw without continuous frames', (
    tester,
  ) async {
    await _mount(tester);
    var wait = const Duration(milliseconds: 9400);
    for (final x in [60, 92, 172]) {
      await tester.pump(wait);
      await tester.pump(const Duration(milliseconds: 180));
      _expectCatch(await _pixels(tester), x);
      await tester.pump(const Duration(milliseconds: 2020));
      expect(tester.binding.hasScheduledFrame, isFalse);
      wait = const Duration(milliseconds: 9400 - 2200);
    }
  });

  testWidgets('Reduced motion disables taps and timed animation', (
    tester,
  ) async {
    await _mount(tester, reduced: true);
    await tester.tap(find.byType(CapCat), warnIfMissed: false);
    await tester.pump();
    expect(tester.binding.hasScheduledFrame, isFalse);
    await tester.pump(const Duration(seconds: 10));
    expect(tester.binding.hasScheduledFrame, isFalse);
  });
}
