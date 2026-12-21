import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../models/client_models.dart';

const _defaultTunIpv6Address = 'fdfe:dcba:9876::1/126';

const _linuxOnlyTunFields = <String>{
  'iproute2_table_index',
  'iproute2_rule_index',
  'auto_redirect',
  'auto_redirect_input_mark',
  'auto_redirect_output_mark',
  'auto_redirect_reset_mark',
  'auto_redirect_nfqueue',
  'auto_redirect_iproute2_fallback_rule_index',
  'auto_redirect_route_mark',
};

const _ignoredOutboundTypes = <String>{
  'direct',
  'block',
  'dns',
  'selector',
  'urltest',
  'fallback',
  'shadowtls',
};

/// Result of materializing an isolated Android runtime configuration.
class MobileMaterializedConfig {
  const MobileMaterializedConfig({
    required this.config,
    required this.jsonText,
    required this.strippedFields,
    required this.selectorTag,
    required this.effectiveDefaultNode,
  });

  final Map<String, dynamic> config;
  final String jsonText;
  final List<String> strippedFields;
  final String? selectorTag;
  final String? effectiveDefaultNode;
}

/// Allocates an ephemeral loopback TCP port on 127.0.0.1.
Future<int> allocateLoopbackPort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

/// Generates a 32-byte cryptographically random hex secret for Clash API auth.
String generateClashApiSecret() {
  final random = Random.secure();
  final buffer = StringBuffer();
  for (var i = 0; i < 32; i++) {
    buffer.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

/// Deep-copies a JSON object tree so raw saved profiles are never mutated.
Map<String, dynamic> deepCopyJsonMap(Map<String, dynamic> source) =>
    jsonDecode(jsonEncode(source)) as Map<String, dynamic>;

/// Transforms a raw sing-box JSON config into a safe Android libbox runtime copy.
///
/// Mirrors the guarantees of Windows `materialize_runtime_config`:
/// - Strips desktop/Linux-only TUN fields that break non-root Android VpnService
/// - Guarantees an Android-compatible TUN inbound with IPv4+IPv6 & excluded subnets
/// - Ensures DNS hijacking and auto_detect_interface when applicable
/// - Applies preferred node and custom IP routing rules
/// - Rewrites staged remote rule_sets to controlled local files
/// - Injects sandbox cache_file and authenticated loopback Clash API
MobileMaterializedConfig materializeAndroidRuntimeConfig(
  Map<String, dynamic> rawConfig, {
  required String cacheDbPath,
  required int clashApiPort,
  required String clashApiSecret,
  Map<String, String> ruleLocalPaths = const {},
  String? preferredNode,
  IpRouting ipRouting = const IpRouting(),
}) {
  final root = deepCopyJsonMap(rawConfig);
  final strippedFields = <String>[];

  // 1. Log configuration: never write to arbitrary filesystem paths; stream to libbox.
  final logMap = _ensureMap(root, 'log');
  if (logMap.remove('output') != null) {
    strippedFields.add('log.output');
  }
  if (logMap['disabled'] == true) {
    strippedFields.add('log.disabled');
  }
  logMap['disabled'] = false;
  if (logMap['level'] is! String || (logMap['level'] as String).isEmpty) {
    logMap['level'] = 'info';
  }

  // 2. TUN inbound sanitization / synthesis.
  final rawInbounds = _mapList(root['inbounds']);
  final tunInbounds = <Map<String, dynamic>>[];
  for (var i = 0; i < rawInbounds.length; i++) {
    final inbound = rawInbounds[i];
    if (inbound['type'] != 'tun') {
      final tag = inbound['tag']?.toString() ?? '$i';
      strippedFields.add('inbounds[$tag]');
      continue;
    }
    for (final field in _linuxOnlyTunFields) {
      if (inbound.remove(field) != null) {
        strippedFields.add('inbounds[$i].$field');
      }
    }
    if (inbound['auto_route'] == true) {
      _ensureTunIpv6(inbound, strippedFields, i);
      _ensureTunRouteExcludeAddress(inbound);
    }
    if (inbound['stack'] is! String || (inbound['stack'] as String).isEmpty) {
      inbound['stack'] = 'mixed';
    }
    tunInbounds.add(inbound);
  }
  if (tunInbounds.isEmpty) {
    final tun = <String, dynamic>{
      'type': 'tun',
      'tag': 'chengliu-tun',
      'interface_name': 'chengliu',
      'address': ['172.19.0.1/30', _defaultTunIpv6Address],
      'auto_route': true,
      'strict_route': true,
      'stack': 'mixed',
    };
    _ensureTunRouteExcludeAddress(tun);
    tunInbounds.add(tun);
  }
  root['inbounds'] = tunInbounds;

  // 3. Ensure hijack-dns route rule when DNS servers exist.
  _ensureDnsHijackRule(root);

  // 4. Ensure route.auto_detect_interface when auto_route is enabled.
  if (tunInbounds.first['auto_route'] == true) {
    final route = _ensureMap(root, 'route');
    final defaultIface = route['default_interface'];
    if (defaultIface is! String || defaultIface.isEmpty) {
      route['auto_detect_interface'] = true;
    }
  }

  // 5. Apply preferred node to primary selector outbound.
  final outbounds = _mapList(root['outbounds']);
  root['outbounds'] = outbounds;
  final selector = outbounds
      .where((item) => item['type'] == 'selector' || item['type'] == 'urltest')
      .firstOrNull;
  final selectorTag = selector?['tag']?.toString();
  final nodeTags = outbounds
      .where((item) {
        final type = item['type']?.toString() ?? '';
        return type.isNotEmpty && !_ignoredOutboundTypes.contains(type);
      })
      .map((item) => item['tag']?.toString() ?? '')
      .where((tag) => tag.isNotEmpty)
      .toSet();

  String? effectiveDefault = selector?['default']?.toString();
  if (selector != null && selector['type'] == 'selector') {
    final members = (selector['outbounds'] as List?)
        ?.map((e) => e.toString())
        .toList();
    if (preferredNode != null &&
        members != null &&
        members.contains(preferredNode)) {
      selector['default'] = preferredNode;
      effectiveDefault = preferredNode;
    } else if (effectiveDefault == null &&
        members != null &&
        members.isNotEmpty) {
      effectiveDefault = members.first;
    }
  } else if (effectiveDefault == null && nodeTags.isNotEmpty) {
    effectiveDefault = nodeTags.first;
  }

  // 6. Rewrite staged remote rule_sets to local paths.
  if (ruleLocalPaths.isNotEmpty && root['route'] is Map) {
    final route = _ensureMap(root, 'route');
    final ruleSets = _mapList(route['rule_set']);
    if (ruleSets.isNotEmpty) {
      for (final rs in ruleSets) {
        final tag = rs['tag']?.toString() ?? '';
        final localPath = ruleLocalPaths[tag];
        if (localPath != null && localPath.isNotEmpty) {
          rs['type'] = 'local';
          rs['path'] = localPath;
          rs.remove('url');
          rs.remove('http_client');
          rs.remove('download_detour');
          rs.remove('update_interval');
        }
      }
      route['rule_set'] = ruleSets;
    }
  }

  // 7. Apply custom IP routing rules (parity with crates/domain/src/config/ip_routing.rs).
  if (ipRouting.rules.isNotEmpty && selectorTag != null) {
    _applyIpRouting(root, selectorTag, ipRouting);
  }

  // 8. Inject isolated cache_file and authenticated loopback Clash API.
  final exp = _ensureMap(root, 'experimental');
  exp['cache_file'] = <String, dynamic>{
    'enabled': true,
    'path': cacheDbPath,
    'store_fakeip': false,
    'store_rdrc': false,
  };
  exp['clash_api'] = <String, dynamic>{
    'external_controller': '127.0.0.1:$clashApiPort',
    'secret': clashApiSecret,
  };

  return MobileMaterializedConfig(
    config: root,
    jsonText: const JsonEncoder.withIndent('  ').convert(root),
    strippedFields: strippedFields,
    selectorTag: selectorTag,
    effectiveDefaultNode: effectiveDefault,
  );
}

void _ensureTunIpv6(
  Map<String, dynamic> tun,
  List<String> strippedFields,
  int index,
) {
  final addresses = _extractStrings(tun['address'])
    ..addAll(_extractStrings(tun['inet4_address']))
    ..addAll(_extractStrings(tun['inet6_address']));
  final hasIpv6 = addresses.any((cidr) {
    final ip = InternetAddress.tryParse(cidr.split('/').first);
    return ip != null && ip.type == InternetAddressType.IPv6;
  });
  if (hasIpv6) return;
  if (tun.containsKey('address') || !tun.containsKey('inet4_address')) {
    final existing = tun['address'];
    if (existing is List) {
      tun['address'] = [...existing, _defaultTunIpv6Address];
    } else if (existing is String) {
      tun['address'] = [existing, _defaultTunIpv6Address];
    } else {
      tun['address'] = ['172.19.0.1/30', _defaultTunIpv6Address];
    }
  } else {
    tun['inet6_address'] = _defaultTunIpv6Address;
  }
  strippedFields.add('inbounds[$index].address(ipv6-default)');
}

void _ensureTunRouteExcludeAddress(Map<String, dynamic> tun) {
  final cidrs = _extractStrings(tun['address'])
    ..addAll(_extractStrings(tun['inet4_address']))
    ..addAll(_extractStrings(tun['inet6_address']));
  if (cidrs.isEmpty) return;

  final excludes = tun['route_exclude_address'] is List
      ? List<dynamic>.from(tun['route_exclude_address'] as List)
      : <dynamic>[];
  for (final cidr in cidrs) {
    final network = _truncateNetworkCidr(cidr);
    if (network != null && !excludes.contains(network)) {
      excludes.add(network);
    }
  }
  if (excludes.isNotEmpty) {
    tun['route_exclude_address'] = excludes;
  }
}

String? _truncateNetworkCidr(String cidr) {
  final parts = cidr.trim().split('/');
  if (parts.length != 2) return null;
  final addr = InternetAddress.tryParse(parts[0]);
  final prefix = int.tryParse(parts[1]);
  if (addr == null || prefix == null) return null;
  final bytes = List<int>.from(addr.rawAddress);
  final maxBits = bytes.length * 8;
  if (prefix < 0 || prefix > maxBits) return null;
  for (var bit = prefix; bit < maxBits; bit++) {
    bytes[bit ~/ 8] &= ~(0x80 >> (bit % 8));
  }
  final network = InternetAddress.fromRawAddress(
    _toUint8List(bytes),
  ).address;
  return '$network/$prefix';
}

Uint8List _toUint8List(List<int> bytes) =>
    Uint8List.fromList(bytes.map((b) => b & 0xff).toList(growable: false));

void _ensureDnsHijackRule(Map<String, dynamic> root) {
  final dns = root['dns'];
  if (dns is! Map) return;
  final servers = dns['servers'];
  if (servers is! List || servers.isEmpty) return;

  final route = _ensureMap(root, 'route');
  final rules = route['rules'] is List
      ? List<dynamic>.from(route['rules'] as List)
      : <dynamic>[];
  final hasHijack = rules.any(
    (r) =>
        r is Map &&
        r['action']?.toString().toLowerCase() == 'hijack-dns',
  );
  if (hasHijack) return;

  var insertAt = 0;
  while (insertAt < rules.length &&
      rules[insertAt] is Map &&
      (rules[insertAt] as Map)['action']?.toString().toLowerCase() == 'sniff') {
    insertAt++;
  }
  rules.insert(insertAt, <String, dynamic>{
    'protocol': 'dns',
    'action': 'hijack-dns',
  });
  route['rules'] = rules;
}

bool _isLeadingInfraRouteRule(dynamic rule) {
  if (rule is! Map) return false;
  final action = rule['action']?.toString();
  if (action == 'sniff' || action == 'hijack-dns') return true;
  if (rule.containsKey('clash_mode') || rule['invert'] == true) return false;
  if (rule['protocol'] == 'dns') return true;
  if (rule['ip_is_private'] == true &&
      rule['outbound'] is String &&
      action != 'reject') {
    return true;
  }
  return false;
}

String _ensureDirectOutbound(List<Map<String, dynamic>> outbounds) {
  for (final item in outbounds) {
    if (item['type'] == 'direct' && item['detour'] == null) {
      final tag = item['tag']?.toString();
      if (tag != null && tag.isNotEmpty) return tag;
    }
  }
  var tag = 'chengliu-direct';
  while (outbounds.any((item) => item['tag'] == tag)) {
    tag = '${tag}_';
  }
  outbounds.add(<String, dynamic>{'type': 'direct', 'tag': tag});
  return tag;
}

void _applyIpRouting(
  Map<String, dynamic> root,
  String selectorTag,
  IpRouting settings,
) {
  final outbounds = _mapList(root['outbounds']);
  root['outbounds'] = outbounds;
  final needsDirect =
      settings.fallback == IpTarget.direct ||
      settings.rules.any((r) => r.target == IpTarget.direct);
  final directTag = needsDirect ? _ensureDirectOutbound(outbounds) : '';
  String outboundFor(IpTarget target) =>
      target == IpTarget.proxy ? selectorTag : directTag;

  final route = _ensureMap(root, 'route');
  if (settings.fallback != null) {
    route['final'] = outboundFor(settings.fallback!);
  }
  final rules = route['rules'] is List
      ? List<dynamic>.from(route['rules'] as List)
      : <dynamic>[];
  var index = 0;
  while (index < rules.length && _isLeadingInfraRouteRule(rules[index])) {
    index++;
  }
  if (settings.fallback != null) {
    rules.length = index;
  }
  final inserted = [
    for (final rule in settings.rules)
      <String, dynamic>{
        'ip_cidr': [rule.cidr],
        'outbound': outboundFor(rule.target),
      },
  ];
  rules.insertAll(index, inserted);
  route['rules'] = rules;
}

Map<String, dynamic> _ensureMap(Map<String, dynamic> parent, String key) {
  final existing = parent[key];
  if (existing is Map<String, dynamic>) return existing;
  if (existing is Map) {
    final copy = Map<String, dynamic>.from(existing);
    parent[key] = copy;
    return copy;
  }
  final created = <String, dynamic>{};
  parent[key] = created;
  return created;
}

List<Map<String, dynamic>> _mapList(dynamic value) => value is List
    ? value
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList()
    : <Map<String, dynamic>>[];

List<String> _extractStrings(dynamic value) {
  if (value is String) return [value];
  if (value is List) return value.map((e) => e.toString()).toList();
  return <String>[];
}

/// Validates a remote URL against SSRF targets and returns the pinned IP.
Future<InternetAddress> validateRemoteImportUri(
  Uri uri, {
  bool allowLoopbackForTests = false,
}) async {
  if (uri.host.trim().isEmpty ||
      (uri.scheme != 'http' && uri.scheme != 'https')) {
    throw const ClientError(
      code: 'invalid_url',
      stage: 'profile',
      retryable: false,
      userMessage: '配置订阅地址必须包含有效的 HTTP 或 HTTPS 主机名。',
    );
  }
  if (uri.userInfo.isNotEmpty) {
    throw const ClientError(
      code: 'url_userinfo_forbidden',
      stage: 'profile',
      retryable: false,
      userMessage: '配置订阅地址不能包含用户名或密码。',
    );
  }

  final host = uri.host.toLowerCase().replaceFirst(RegExp(r'\.+$'), '');
  if (!allowLoopbackForTests &&
      (host == 'localhost' ||
          host.endsWith('.localhost') ||
          host.endsWith('.local') ||
          host.endsWith('.internal'))) {
    throw _ssrfBlockedError();
  }

  final literal = InternetAddress.tryParse(host);
  if (literal != null) {
    if (!allowLoopbackForTests && isForbiddenRemoteAddress(literal)) {
      throw _ssrfBlockedError();
    }
    return literal;
  }

  late final List<InternetAddress> resolved;
  try {
    resolved = await InternetAddress.lookup(host);
  } on SocketException {
    throw const ClientError(
      code: 'invalid_url',
      stage: 'profile',
      retryable: true,
      userMessage: '无法解析配置订阅服务器的域名。',
    );
  }
  if (resolved.isEmpty ||
      (!allowLoopbackForTests && resolved.any(isForbiddenRemoteAddress))) {
    throw _ssrfBlockedError();
  }
  return resolved.first;
}

ClientError _ssrfBlockedError() => const ClientError(
  code: 'url_ssrf_blocked',
  stage: 'profile',
  retryable: false,
  userMessage: '已拒绝访问本机、内网、链路本地或保留地址。',
);

bool isForbiddenRemoteAddress(InternetAddress address) {
  final bytes = address.rawAddress;
  if (address.type == InternetAddressType.IPv4) {
    if (bytes.length != 4) return true;
    final a = bytes[0];
    final b = bytes[1];
    final c = bytes[2];
    return a == 0 ||
        a == 10 ||
        a == 127 ||
        (a == 169 && b == 254) ||
        (a == 172 && b >= 16 && b <= 31) ||
        (a == 192 && b == 168) ||
        (a == 100 && (b & 0xc0) == 64) ||
        (a == 192 && b == 0 && c == 0) ||
        (a == 198 && (b == 18 || b == 19)) ||
        a >= 224;
  }
  if (bytes.length != 16) return true;
  final isMappedV4 =
      bytes.sublist(0, 10).every((value) => value == 0) &&
      bytes[10] == 0xff &&
      bytes[11] == 0xff;
  if (isMappedV4) {
    return isForbiddenRemoteAddress(
      InternetAddress.fromRawAddress(_toUint8List(bytes.sublist(12))),
    );
  }
  final isUnspecified = bytes.every((value) => value == 0);
  final isLoopback =
      bytes.sublist(0, 15).every((value) => value == 0) && bytes[15] == 1;
  final isUniqueLocal = (bytes[0] & 0xfe) == 0xfc;
  final isLinkLocal = bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80;
  final isSiteLocal = bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0xc0;
  final isMulticast = bytes[0] == 0xff;
  return isUnspecified ||
      isLoopback ||
      isUniqueLocal ||
      isLinkLocal ||
      isSiteLocal ||
      isMulticast;
}

/// Loopback-only Clash API client for Android libbox latency probing and read-back.
class MobileClashApiClient {
  MobileClashApiClient({required this.port, required this.secret});

  final int port;
  final String secret;

  static const _probeUrl = 'https://www.gstatic.com/generate_204';
  static const _probeTimeoutMs = 3500;

  HttpClient _newClient() {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 3);
    client.findProxy = (_) => 'DIRECT';
    return client;
  }

  Future<int?> probeDelay(String memberTag) async {
    if (memberTag.isEmpty || memberTag == '.' || memberTag == '..') {
      return null;
    }
    final client = _newClient();
    try {
      final encoded = Uri.encodeComponent(memberTag);
      final uri = Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: port,
        path: '/proxies/$encoded/delay',
        queryParameters: const {
          'url': _probeUrl,
          'timeout': '$_probeTimeoutMs',
        },
      );
      final request = await client
          .getUrl(uri)
          .timeout(const Duration(seconds: 4));
      request.followRedirects = false;
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $secret');
      final response = await request.close().timeout(
        const Duration(seconds: 4),
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        await response.drain<void>();
        return null;
      }
      final body = await utf8
          .decodeStream(response)
          .timeout(const Duration(seconds: 4));
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['delay'] is num) {
        final ms = (decoded['delay'] as num).toInt();
        return ms > 0 ? ms : null;
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<List<NodeMeasurement>> probeNodes(List<String> members) async {
    final limited = members.take(6).toList(growable: false);
    final delays = await Future.wait(limited.map(probeDelay));
    return delays.map(NodeMeasurement.new).toList(growable: false);
  }

  Future<bool> selectMember(String groupTag, String memberTag) async {
    if (groupTag.isEmpty || memberTag.isEmpty) return false;
    final client = _newClient();
    try {
      final encoded = Uri.encodeComponent(groupTag);
      final uri = Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: port,
        path: '/proxies/$encoded',
      );
      final request = await client
          .putUrl(uri)
          .timeout(const Duration(seconds: 6));
      request.followRedirects = false;
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $secret');
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode({'name': memberTag}));
      final response = await request.close().timeout(
        const Duration(seconds: 8),
      );
      await response.drain<void>();
      return response.statusCode >= 200 && response.statusCode < 300;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }
}
