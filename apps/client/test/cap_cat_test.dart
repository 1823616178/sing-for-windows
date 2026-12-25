import 'dart:ui' as ui;

import 'package:chengliu/widgets/cap_cat.dart';
import 'package:chengliu/widgets/sword_cat.dart';
import 'package:chengliu/theme/orbit_theme.dart';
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
  testWidgets('Only a tap reveals the sword cat, even with reduced motion', (
    tester,
  ) async {
    Future<void> showCat(bool connected) => tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: Center(
            child: RepaintBoundary(
              key: _scene,
              child: SwordCat(connected: connected, starting: !connected),
            ),
          ),
        ),
      ),
    );
    final cat = find.byType(SwordCat);
    await showCat(false);
    await showCat(true);
    await tester.pump(const Duration(seconds: 4));
    expect(tester.getSize(cat).width, 48);
    final peek = await _pixels(tester);
    // The forehead and the two gripping paws should be visible at the edge.
    for (final (x, y) in [(20, 45), (7, 12), (7, 78)]) {
      expect(peek[4 * (y * 48 + x) + 3], 255);
    }
    await tester.tap(cat);
    await tester.pump();
    expect(tester.getSize(cat).width, 128);
    final open = await _pixels(tester);
    // The upright face and bell are now beyond the original peek area.
    for (final y in [45, 81]) {
      expect(open[4 * (y * 128 + 60) + 3], 255);
    }
    await tester.tap(cat);
    await tester.pump();
    expect(tester.getSize(cat).width, 48);
    expect(await _pixels(tester), orderedEquals(peek));
  });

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
      ('杰瑞鼠', 63),
      ('戴瓶盖帽的小猫', 92),
      ('戴红色钉圈的斗牛犬', 172),
    ]) {
      await tester.tap(find.bySemanticsLabel(label));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 180));
      _expectCatch(await _pixels(tester), x);
    }
    for (final x in [92, 63, 172]) {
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
    for (final x in [63, 92, 172]) {
      await tester.pump(wait);
      await tester.pump(const Duration(milliseconds: 180));
      _expectCatch(await _pixels(tester), x);
      await tester.pump(const Duration(milliseconds: 2020));
      expect(tester.binding.hasScheduledFrame, isFalse);
      wait = const Duration(milliseconds: 9400 - 2200);
    }
  });

  testWidgets('Window visibility pauses and resumes idle play', (tester) async {
    await _mount(tester);
    await tester.tap(find.bySemanticsLabel('杰瑞鼠'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 180));
    _expectCatch(await _pixels(tester), 63);

    final dynamic pet = tester.state(find.byType(CapCat));
    pet.didChangeAppLifecycleState(AppLifecycleState.hidden);
    await tester.pump();
    final hidden = await _pixels(tester);
    await tester.pump(const Duration(milliseconds: 600));
    expect(await _pixels(tester), orderedEquals(hidden));

    pet.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.tap(find.bySemanticsLabel('杰瑞鼠'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 180));
    _expectCatch(await _pixels(tester), 63);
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
