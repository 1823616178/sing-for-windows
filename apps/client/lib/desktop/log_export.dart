import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:path/path.dart' as path;

import '../bridge/android_vpn_bridge.dart';

/// Save only the text the user has already previewed. Cancel leaves no file.
Future<bool> saveLogReport(String report) async {
  final stamp = DateTime.now()
      .toIso8601String()
      .split('.')
      .first
      .replaceAll(':', '-')
      .replaceFirst('T', '_');
  final suggestedName = 'Chengliu-logs-$stamp.txt';
  if (Platform.isAndroid) {
    return AndroidVpnBridge().saveTextFile(
      suggestedName: suggestedName,
      content: report,
    );
  }
  final location = await getSaveLocation(
    suggestedName: suggestedName,
    acceptedTypeGroups: const [
      XTypeGroup(label: '文本文件', extensions: ['txt']),
    ],
    confirmButtonText: '保存',
  );
  if (location == null) return false;

  final extension = path.extension(location.path).toLowerCase();
  if (extension.isNotEmpty && extension != '.txt') {
    throw const FormatException('请选择 .txt 文件');
  }
  final file = File(extension.isEmpty ? '${location.path}.txt' : location.path);
  if (extension.isEmpty) {
    // The picker did not check for an existing file at the suffixed path.
    await file.create(exclusive: true);
  }
  // Include a UTF-8 signature for older Windows text editors.
  await file.writeAsString('\uFEFF$report', flush: true);
  return true;
}
