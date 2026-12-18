import 'dart:io';

import 'package:flutter/foundation.dart';

enum IpTarget { direct, proxy }

typedef IpRule = ({String cidr, IpTarget target});

class IpRouting {
  const IpRouting({this.rules = const [], this.fallback});

  final List<IpRule> rules;
  final IpTarget? fallback;

  String get fallbackLabel => switch (fallback) {
    null => '跟随配置',
    IpTarget.direct => '其余直连',
    IpTarget.proxy => '其余代理',
  };

  factory IpRouting.fromJson(Map<String, dynamic> json) => IpRouting(
    rules: List.unmodifiable([
      for (final item in json['rules'] as List? ?? const [])
        (
          cidr: item['cidr'] as String,
          target: IpTarget.values.byName(item['target'] as String),
        ),
    ]),
    fallback: json['fallback'] == null
        ? null
        : IpTarget.values.byName(json['fallback'] as String),
  );

  Map<String, dynamic> toJson() => {
    'rules': [
      for (final rule in rules) {'cidr': rule.cidr, 'target': rule.target.name},
    ],
    'fallback': fallback?.name,
  };

  @override
  bool operator ==(Object other) =>
      other is IpRouting &&
      fallback == other.fallback &&
      listEquals(rules, other.rules);

  @override
  int get hashCode => Object.hash(fallback, Object.hashAll(rules));
}

/// Reject host bits instead of silently widening a rule to the entire subnet.
String? normalizeIpCidr(String input) {
  final parts = input.trim().split('/');
  if (parts.length > 2 || !RegExp(r'^[a-fA-F0-9:.]+$').hasMatch(parts.first)) {
    return null;
  }
  final address = InternetAddress.tryParse(parts.first);
  if (address == null) return null;
  final bytes = address.rawAddress;
  final max = bytes.length * 8;
  final canonical = InternetAddress.fromRawAddress(bytes).address;
  if (max == 32 && canonical != parts.first) return null;
  if (parts.length == 1) return '$canonical/$max';
  if (!RegExp(r'^[0-9]{1,3}$').hasMatch(parts.last)) return null;
  final prefix = int.parse(parts.last);
  if (prefix > max) return null;
  for (var bit = prefix; bit < max; bit++) {
    if ((bytes[bit ~/ 8] & (0x80 >> (bit % 8))) != 0) return null;
  }
  return '$canonical/$prefix';
}
