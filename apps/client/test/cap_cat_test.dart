import 'dart:ui' as ui;

import 'package:chengliu/widgets/cap_cat.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('Cap cat renders a transparent scene and moves on tap', (
    tester,
  ) async {
    await tester.runAsync(
      () => ui.FragmentProgram.fromAsset('shaders/cap_cat.frag'),
    );
    const key = ValueKey('scene');
    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: RepaintBoundary(key: key, child: CapCat(size: 104)),
        ),
      ),
    );
    await tester.pumpAndSettle();

    Future<List<int>> pixels() async {
      final scene = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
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

    final idle = await pixels();
    expect(idle[3], 0);
    expect(idle[4 * (52 * 104 + 52) + 3], 255);
    await tester.tap(find.byType(CapCat));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final jumping = await pixels();
    expect(jumping, isNot(orderedEquals(idle)));
    await tester.pumpAndSettle();
    expect(await pixels(), orderedEquals(idle));
  });
}
