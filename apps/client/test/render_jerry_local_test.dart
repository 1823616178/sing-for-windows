import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:chengliu/theme/orbit_theme.dart';
import 'package:chengliu/widgets/workbench_shell.dart';
import 'fake_client_backend.dart';

const _frames = int.fromEnvironment('FRAMES');

class Demo extends FakeClientBackend {
  ConnectionPhase phase = ConnectionPhase.disconnected;
  @override
  Future<AppSnapshot> initApp({String? dataDir}) async =>
      FakeClientBackend.createSampleConnectedSnapshot(phase: phase);
}

void main() {
  testWidgets(
    'desktop animation preview',
    (t) async {
      const scene = Key('preview');
      final demo = Demo();
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1120, 800);
      addTearDown(t.view.reset);
      await t.runAsync(() async {
        await Directory('build/jerry-demo').create(recursive: true);
        for (final name in [
          OrbitFonts.bodyFamily,
          OrbitFonts.monoFamily,
          OrbitFonts.headingFamily,
          'Roboto',
        ]) {
          await (FontLoader(name)..addFont(
                File(
                  'C:/Windows/Fonts/msyh.ttc',
                ).readAsBytes().then(ByteData.sublistView),
              ))
              .load();
        }
        final icon = LucideIcons.power;
        final family = icon.fontPackage == null
            ? icon.fontFamily!
            : 'packages/${icon.fontPackage}/${icon.fontFamily}';
        await (FontLoader(family)..addFont(
              rootBundle.load(
                'packages/lucide_icons_flutter/assets/lucide.ttf',
              ),
            ))
            .load();
        await ui.FragmentProgram.fromAsset('shaders/cap_cat.frag');
      });
      await t.pumpWidget(
        ProviderScope(
          overrides: [clientBackendProvider.overrideWithValue(demo)],
          child: RepaintBoundary(
            key: scene,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: buildOrbitTheme(highContrast: false),
              home: const WorkbenchShell(),
            ),
          ),
        ),
      );
      final ctrl = ProviderScope.containerOf(
        t.element(find.byType(WorkbenchShell)),
      ).read(clientControllerProvider.notifier);
      await ctrl.initialize();
      await t.pump();
      await t.pump(const Duration(milliseconds: 320));
      for (int i = 0; i < _frames; i++) {
        if (i == 17 || i == 225) {
          demo.phase = i == 17
              ? ConnectionPhase.starting
              : ConnectionPhase.connected;
          await ctrl.initialize();
        }
        await t.pump(const Duration(milliseconds: 40));
        final boundary = t.renderObject<RenderRepaintBoundary>(
          find.byKey(scene),
        );
        await t.runAsync(() async {
          final im = await boundary.toImage();
          final png = await im.toByteData(format: ui.ImageByteFormat.png);
          await File(
            'build/jerry-demo/${i.toString().padLeft(3, '0')}.png',
          ).writeAsBytes(png!.buffer.asUint8List());
          im.dispose();
        });
      }
    },
    timeout: const Timeout(Duration(minutes: 5)),
    skip: _frames == 0,
  );
}
