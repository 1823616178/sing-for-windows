import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:chengliu/bridge/generated/api.dart' as api;
import 'package:chengliu/bridge/generated/frb_generated.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('native stream forwards the next snapshot after startup', () async {
    const path = String.fromEnvironment(
      'BRIDGE_DLL',
      defaultValue: '../../target/debug/chengliu_bridge.dll',
    );
    final dir = Directory.systemTemp.createTempSync('chengliu-events-');
    addTearDown(() => dir.deleteSync(recursive: true));
    await ChengliuRustLib.init(
      externalLibrary: ExternalLibrary.open(File(path).absolute.path),
    );
    await api.initApp(dataDir: dir.path);
    final events = StreamIterator(api.subscribeEvents());
    addTearDown(events.cancel);
    Future<int> nextSeq() async {
      final more = await events.moveNext().timeout(const Duration(seconds: 5));
      expect(more, isTrue, reason: 'Stream closed before receiving a snapshot');
      final event = jsonDecode(events.current) as Map<String, dynamic>;
      expect(event['kind'], 'snapshot');
      return event['seq'] as int;
    }

    final initial = await nextSeq();
    final result = jsonDecode(await api.clearLogs());
    final next = await nextSeq();
    expect(next, greaterThan(initial));
    expect(next, result['seq']);
  });
}
