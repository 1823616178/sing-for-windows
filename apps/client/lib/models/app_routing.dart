import 'package:flutter/foundation.dart';

import 'ip_routing.dart';

const int maxWindowsAppRules = 512;

const Set<String> protectedWindowsExecutables = {
  'sing-box.exe',
  'chengliu.exe',
  'chengliu-helper.exe',
};

enum AppRuleTarget {
  direct,
  proxy,
  block;

  static AppRuleTarget fromWire(String? value) => switch (value) {
    'direct' => direct,
    'block' => block,
    _ => proxy,
  };

  String get wire => name;

  String get label => switch (this) {
    direct => '直连',
    proxy => '代理',
    block => '拦截',
  };
}

enum AppMatchKind {
  processName,
  processPath;

  static AppMatchKind fromWire(String? value) => switch (value) {
    'process_path' => processPath,
    _ => processName,
  };

  String get wire => switch (this) {
    processName => 'process_name',
    processPath => 'process_path',
  };

  String get label => switch (this) {
    processName => '进程名',
    processPath => '完整路径',
  };
}

class AppRule {
  const AppRule({
    required this.value,
    this.matchKind = AppMatchKind.processName,
    required this.target,
    this.label,
  });

  final String value;
  final AppMatchKind matchKind;
  final AppRuleTarget target;
  final String? label;

  String get displayTitle =>
      (label != null && label!.trim().isNotEmpty) ? label!.trim() : value;

  AppRule copyWith({
    String? value,
    AppMatchKind? matchKind,
    AppRuleTarget? target,
    String? Function()? label,
  }) => AppRule(
    value: value ?? this.value,
    matchKind: matchKind ?? this.matchKind,
    target: target ?? this.target,
    label: label != null ? label() : this.label,
  );

  Map<String, dynamic> toJson() => {
    'value': value,
    'match_kind': matchKind.wire,
    'target': target.wire,
    if (label != null && label!.trim().isNotEmpty) 'label': label!.trim(),
  };

  factory AppRule.fromJson(Map<String, dynamic> json) => AppRule(
    value: (json['value'] as String?) ?? '',
    matchKind: AppMatchKind.fromWire(json['match_kind'] as String?),
    target: AppRuleTarget.fromWire(json['target'] as String?),
    label: json['label'] as String?,
  );

  @override
  bool operator ==(Object other) =>
      other is AppRule &&
      value == other.value &&
      matchKind == other.matchKind &&
      target == other.target &&
      label == other.label;

  @override
  int get hashCode => Object.hash(value, matchKind, target, label);
}

class AppRouting {
  const AppRouting({this.rules = const [], this.fallback});

  final List<AppRule> rules;
  final IpTarget? fallback;

  String get fallbackLabel => switch (fallback) {
    null => '跟随配置',
    IpTarget.direct => '其余直连',
    IpTarget.proxy => '其余代理',
  };

  String get summary {
    if (rules.isEmpty) return '未配置软件分流';
    return '${rules.length} 个软件 · $fallbackLabel';
  }

  factory AppRouting.fromJson(Map<String, dynamic> json) => AppRouting(
    rules: List.unmodifiable([
      for (final item in json['rules'] as List? ?? const [])
        if (item is Map) AppRule.fromJson(Map<String, dynamic>.from(item)),
    ]),
    fallback: json['fallback'] == null
        ? null
        : IpTarget.values.byName(json['fallback'] as String),
  );

  Map<String, dynamic> toJson() => {
    'rules': [for (final rule in rules) rule.toJson()],
    'fallback': fallback?.name,
  };

  @override
  bool operator ==(Object other) =>
      other is AppRouting &&
      fallback == other.fallback &&
      listEquals(rules, other.rules);

  @override
  int get hashCode => Object.hash(fallback, Object.hashAll(rules));
}

class WindowsAppEntry {
  const WindowsAppEntry({
    required this.processName,
    this.processPath,
    required this.displayName,
    this.running = false,
    this.isSystem = false,
  });

  final String processName;
  final String? processPath;
  final String displayName;
  final bool running;
  final bool isSystem;

  factory WindowsAppEntry.fromJson(Map<String, dynamic> json) =>
      WindowsAppEntry(
        processName: (json['process_name'] as String?) ?? '',
        processPath: json['process_path'] as String?,
        displayName:
            (json['display_name'] as String?) ??
            (json['process_name'] as String?) ??
            '',
        running: (json['running'] as bool?) ?? false,
        isSystem: (json['is_system'] as bool?) ?? false,
      );
}

/// Validates and normalizes a Windows process name or full `.exe` path.
/// Returns `(value, errorMessage)` matching Rust `normalize_app_routing`.
({String? value, String? error}) normalizeWindowsProcessValue(
  String raw,
  AppMatchKind kind,
) {
  final trimmed = raw.trim().replaceAll(RegExp(r'^"+|"+$'), '').trim();
  if (trimmed.isEmpty) {
    return (value: null, error: '请输入软件进程名或可执行文件路径');
  }
  if (kind == AppMatchKind.processName) {
    if (trimmed.length > 255 ||
        RegExp(r'[\\/:*?"<>|\x00-\x1F]').hasMatch(trimmed)) {
      return (
        value: null,
        error: '进程名仅支持文件名（如 chrome.exe），不能包含路径或非法符号',
      );
    }
    final normalized = trimmed.contains('.') ? trimmed : '$trimmed.exe';
    if (protectedWindowsExecutables.contains(normalized.toLowerCase())) {
      return (
        value: null,
        error: '不能将澄流核心进程（$normalized）加入软件分流规则',
      );
    }
    return (value: normalized, error: null);
  }

  // AppMatchKind.processPath
  if (trimmed.length > 512 || RegExp(r'[*?"<>|\x00-\x1F]').hasMatch(trimmed)) {
    return (value: null, error: '程序路径包含非法字符或过长');
  }
  final normalized = trimmed.replaceAll('/', r'\');
  final isDriveAbs = RegExp(r'^[A-Za-z]:\\').hasMatch(normalized);
  final isUncAbs = normalized.startsWith(r'\\') && normalized.length >= 5;
  if (!isDriveAbs && !isUncAbs) {
    return (
      value: null,
      error: r'请填写完整绝对路径（如 C:\Program Files\...\app.exe）',
    );
  }
  final fileName = normalized.split(r'\').last;
  if (!fileName.toLowerCase().endsWith('.exe')) {
    return (value: null, error: '完整路径必须指向 .exe 可执行文件');
  }
  if (protectedWindowsExecutables.contains(fileName.toLowerCase())) {
    return (value: null, error: '不能将澄流核心进程（$fileName）加入软件分流规则');
  }
  return (value: normalized, error: null);
}
