import 'dart:convert';
import 'dart:io';

import 'package:chengliu/desktop/log_export.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/file_selector');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const report = '澄流脱敏运行摘要\n[ERROR] 本地代理启动失败\n';

  test('save the preview as UTF-8 TXT and respect cancellation', () async {
    final dir = Directory.systemTemp.createTempSync('chengliu-export-');
    addTearDown(() => dir.deleteSync(recursive: true));
    String? target;
    String? suggestion;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'getSavePath');
      suggestion = call.arguments['suggestedName'] as String;
      return target;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    expect(await saveLogReport(report), isFalse);
    expect(dir.listSync(), isEmpty);
    expect(
      suggestion,
      matches(r'^Chengliu-logs-\d{4}-\d\d-\d\d_\d\d-\d\d-\d\d\.txt$'),
    );

    target = '${dir.path}/故障记录.txt';
    expect(await saveLogReport(report), isTrue);
    final file = File(target);
    expect(utf8.decode(await file.readAsBytes()), report);
    target = '${dir.path}/故障记录';
    await expectLater(
      saveLogReport('other'),
      throwsA(isA<FileSystemException>()),
    );
    expect(await file.readAsString(), report);
    target = '${dir.path}/记录';
    expect(await saveLogReport(report), isTrue);
    expect(await File('$target.txt').readAsString(), report);
    target = '${dir.path}/other.json';
    await expectLater(saveLogReport(report), throwsFormatException);
    expect(File(target).existsSync(), isFalse);
  });
}
