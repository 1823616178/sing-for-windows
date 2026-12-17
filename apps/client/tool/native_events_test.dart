import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:chengliu/bridge/generated/api.dart' as api;
import 'package:chengliu/bridge/generated/frb_generated.dart';
import 'package:chengliu/models/client_models.dart';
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
    final history = File('${dir.path}/startup-failures.json');
    await history.writeAsString(
      jsonEncode([
        {
          'timestamp_ms': 1700000000000,
          'mode': 'local_proxy',
          'stage': 'launch',
          'code': 'port_conflict',
          'report': null,
          'user_message': 'ignored-sensitive-marker',
        },
      ]),
    );
    final restored = AppSnapshot.fromJson(
      jsonDecode(await api.initApp(dataDir: dir.path)),
    );
    final entry = restored.startupDiagnostics.single;
    expect(entry.message, contains('PortConflict'));
    expect(entry.message, isNot(contains('ignored-sensitive-marker')));
    expect(entry.timestampMs, 1700000000000);
    final report = await api.exportSanitizedLogs();
    expect(report, contains('客户端 v${restored.appVersion}'));
    expect('PortConflict'.allMatches(report).length, 1);
    expect(report, isNot(contains('ignored-sensitive-marker')));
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
    expect(AppSnapshot.fromJson(result).startupDiagnostics, isEmpty);
    expect(history.existsSync(), isFalse);
    expect(await api.exportSanitizedLogs(), isNot(contains('PortConflict')));
    final next = await nextSeq();
    expect(next, greaterThan(initial));
    expect(next, result['seq']);
    expect(restored.preferences.autoApplyConfig, isTrue);
    final saved = await api.updatePreferences(
      prefsJson: jsonEncode(
        restored.preferences.copyWith(autoApplyConfig: false).toJson(),
      ),
    );
    expect(UserPreferences.fromJson(jsonDecode(saved)).autoApplyConfig, isFalse);
    expect(await nextSeq(), greaterThan(next));
    final snapshot = AppSnapshot.fromJson(jsonDecode(await api.getSnapshot()));
    expect(snapshot.preferences.autoApplyConfig, isFalse);
    expect(snapshot.cleanupRequired, isFalse);
    expect(snapshot.activeBypassLocalAddresses, isNull);
  });
}
