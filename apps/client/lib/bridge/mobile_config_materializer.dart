import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../models/client_models.dart';

const _defaultTunIpv6Address = 'fdfe:dcba:9876::1/126';

const _lanExcludeCidrsV4 = <String>[
  '10.0.0.0/8',
  '172.16.0.0/12',
  '192.168.0.0/16',
  '169.254.0.0/16',
];

const _lanExcludeCidrsV6 = <String>['fc00::/7', 'fe80::/10'];

const _multicastExcludeV4 = '224.0.0.0/4';
const _multicastExcludeV6 = 'ff00::/8';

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
    this.effectiveTunStack = 'gvisor',
    this.localMixedPort,
  });

  final Map<String, dynamic> config;
  final String jsonText;
  final List<String> strippedFields;
  final String? selectorTag;
  final String? effectiveDefaultNode;
  final String effectiveTunStack;
  final int? localMixedPort;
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
/// Supports:
/// - TUN tuning (stack, MTU, strict_route, IPv4/IPv6 strategy, route exclusions)
/// - Per-App Proxy (`include_package` / `exclude_package`)
/// - Optional TUN attached HTTP proxy (`platform.http_proxy`) & LAN Share `mixed` inbound
/// - Live Clash Mode (`rule` / `global` / `direct`) with `privateDirect` protection
/// - Local direct whitelist (domains + IPs + split direct DNS)
/// - Built-in offline diversion presets and multi-dimensional custom rules
/// - Custom IP routing rules and staged local rule_sets
/// - Sandbox `cache_file` and authenticated loopback Clash API
MobileMaterializedConfig materializeAndroidRuntimeConfig(
  Map<String, dynamic> rawConfig, {
  required String cacheDbPath,
  required int clashApiPort,
  required String clashApiSecret,
  Map<String, String> ruleLocalPaths = const {},
  String? preferredNode,
  IpRouting ipRouting = const IpRouting(),
  LocalProxyRoutingMode routingMode = LocalProxyRoutingMode.rule,
  MobileProxySettings mobileSettings = const MobileProxySettings(),
  bool physicalIpv6Available = true,
}) {
  final root = deepCopyJsonMap(rawConfig);
  final strippedFields = <String>[];
  final tunSettings = mobileSettings.tun;
  final perApp = mobileSettings.perApp;
  // Per-App Whitelist (include_package) excludes Chengliu's own UID from tun0,
  // which prevents sing-tun's kernel System/Mixed TCP forwarder from routing
  // SYN-ACK back into tun0. Force gVisor whenever include_package is active.
  final hasIncludePerApp =
      perApp.mode == PerAppMode.include &&
      perApp.packages.any((p) => p.isNotEmpty && p != chengliuAndroidPackageId);
  final effectiveStack =
      hasIncludePerApp && tunSettings.stack != MobileTunStack.gvisor
      ? MobileTunStack.gvisor
      : tunSettings.stack;
  if (effectiveStack != tunSettings.stack) {
    strippedFields.add('inbounds[0].stack(gvisor-for-include-package)');
  }
  final effectiveEnableIpv6 = switch (tunSettings.ipStrategy) {
    MobileIpStrategy.ipv4Only => false,
    MobileIpStrategy.ipv6Only => true,
    MobileIpStrategy.preferIpv4 ||
    MobileIpStrategy.preferIpv6 => physicalIpv6Available,
  };
  final fakeIpCidrs = _extractFakeIpRanges(root);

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

  // Collect explicit proxy IP rules so LAN route exclusion never blocks them.
  final proxyIpCidrs = <String>[
    for (final rule in ipRouting.rules)
      if (rule.target == IpTarget.proxy) rule.cidr,
    for (final rule in mobileSettings.customRules)
      if (rule.enabled &&
          (rule.action == MobileRuleAction.proxy ||
              rule.action == MobileRuleAction.node))
        ...rule.ipCidrs,
  ];

  // 2. TUN inbound sanitization / synthesis + mobile tuning.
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
    _applyMobileTunOptions(
      inbound,
      index: i,
      tunSettings: tunSettings,
      perApp: perApp,
      effectiveStack: effectiveStack,
      effectiveEnableIpv6: effectiveEnableIpv6,
      proxyIpCidrs: proxyIpCidrs,
      fakeIpCidrs: fakeIpCidrs,
      strippedFields: strippedFields,
    );
    tunInbounds.add(inbound);
  }
  if (tunInbounds.isEmpty) {
    final tun = <String, dynamic>{
      'type': 'tun',
      'tag': 'chengliu-tun',
      'interface_name': 'chengliu',
      'address': effectiveEnableIpv6
          ? ['172.19.0.1/30', _defaultTunIpv6Address]
          : ['172.19.0.1/30'],
      'auto_route': true,
      'strict_route': tunSettings.strictRoute && !tunSettings.enableLanShare,
      'stack': effectiveStack.wire,
    };
    _applyMobileTunOptions(
      tun,
      index: 0,
      tunSettings: tunSettings,
      perApp: perApp,
      effectiveStack: effectiveStack,
      effectiveEnableIpv6: effectiveEnableIpv6,
      proxyIpCidrs: proxyIpCidrs,
      fakeIpCidrs: fakeIpCidrs,
      strippedFields: strippedFields,
    );
    tunInbounds.add(tun);
  }

  int? localMixedPort;
  final inbounds = <Map<String, dynamic>>[...tunInbounds];
  if (tunSettings.enableLanShare || tunSettings.appendHttpProxy) {
    final port = tunSettings.lanSharePort;
    localMixedPort = port;
    final mixed = <String, dynamic>{
      'type': 'mixed',
      'tag': 'chengliu-mixed',
      'listen': tunSettings.enableLanShare ? '0.0.0.0' : '127.0.0.1',
      'listen_port': port,
    };
    if (tunSettings.enableLanShare &&
        tunSettings.lanShareUsername.isNotEmpty &&
        tunSettings.lanSharePassword.isNotEmpty) {
      mixed['users'] = [
        {
          'username': tunSettings.lanShareUsername,
          'password': tunSettings.lanSharePassword,
        },
      ];
    }
    inbounds.add(mixed);
    if (tunSettings.appendHttpProxy) {
      final primaryTun = tunInbounds.first;
      final platform = _ensureMap(primaryTun, 'platform');
      platform['http_proxy'] = <String, dynamic>{
        'enabled': true,
        'server': '127.0.0.1',
        'server_port': port,
        if (tunSettings.httpProxyBypassDomains.isNotEmpty)
          'bypass_domain': tunSettings.httpProxyBypassDomains,
      };
    }
  }
  root['inbounds'] = inbounds;

  // 3. Ensure hijack-dns route rule, IP strategy, and direct bootstrap domain resolver.
  _ensureDnsHijackRule(root);
  _applyDnsIpStrategy(
    root,
    tunSettings.ipStrategy,
    effectiveEnableIpv6: effectiveEnableIpv6,
  );
  _ensureDefaultDomainResolver(root);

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
  final allOutboundTags = outbounds
      .map((item) => item['tag']?.toString() ?? '')
      .where((tag) => tag.isNotEmpty)
      .toSet();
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

  // 7. Apply privateDirect toggle, custom IP routing, local whitelist, presets,
  //    custom diversion rules, and live Clash Mode rules.
  if (selectorTag != null) {
    _applyPrivateDirectPreference(root, mobileSettings.privateDirect);
    if (ipRouting.rules.isNotEmpty) {
      _applyIpRouting(root, selectorTag, ipRouting);
    }
    _applyMobileDiversion(
      root,
      selectorTag: selectorTag,
      allOutboundTags: allOutboundTags,
      mobileSettings: mobileSettings,
    );
    _injectMobileClashModeRules(root, selectorTag, mobileSettings);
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
    'default_mode': routingMode.wire,
  };

  return MobileMaterializedConfig(
    config: root,
    jsonText: const JsonEncoder.withIndent('  ').convert(root),
    strippedFields: strippedFields,
    selectorTag: selectorTag,
    effectiveDefaultNode: effectiveDefault,
    effectiveTunStack: effectiveStack.wire,
    localMixedPort: localMixedPort,
  );
}

void _applyMobileTunOptions(
  Map<String, dynamic> tun, {
  required int index,
  required MobileTunSettings tunSettings,
  required PerAppSettings perApp,
  required MobileTunStack effectiveStack,
  required bool effectiveEnableIpv6,
  required List<String> proxyIpCidrs,
  required List<String> fakeIpCidrs,
  required List<String> strippedFields,
}) {
  tun['stack'] = effectiveStack.wire;
  if (tunSettings.mtu >= 1280 && tunSettings.mtu <= 9000) {
    tun['mtu'] = tunSettings.mtu;
  }
  tun['strict_route'] = tunSettings.strictRoute && !tunSettings.enableLanShare;

  if (tun['auto_route'] == true) {
    if (effectiveEnableIpv6) {
      _ensureTunIpv6(tun, strippedFields, index);
    } else {
      _stripTunIpv6(tun, strippedFields, index);
    }
    _ensureTunRouteExcludeAddress(
      tun,
      tunSettings: tunSettings,
      effectiveEnableIpv6: effectiveEnableIpv6,
      proxyIpCidrs: proxyIpCidrs,
      fakeIpCidrs: fakeIpCidrs,
    );
  }

  // Apply Android Per-App Proxy (`include_package` vs `exclude_package`).
  if (perApp.mode == PerAppMode.include && perApp.packages.isNotEmpty) {
    final cleaned = perApp.packages
        .where((pkg) => pkg.isNotEmpty && pkg != chengliuAndroidPackageId)
        .toList(growable: false);
    if (cleaned.isNotEmpty) {
      tun['include_package'] = cleaned;
      tun.remove('exclude_package');
    }
  } else if (perApp.mode == PerAppMode.exclude && perApp.packages.isNotEmpty) {
    final cleaned = perApp.packages
        .where((pkg) => pkg.isNotEmpty)
        .toList(growable: false);
    if (cleaned.isNotEmpty) {
      tun['exclude_package'] = cleaned;
      tun.remove('include_package');
    }
  }
}

bool _isIpv6Cidr(String cidr) {
  final ip = InternetAddress.tryParse(cidr.split('/').first.trim());
  return ip != null && ip.type == InternetAddressType.IPv6;
}

bool _isIpv4Cidr(String cidr) {
  final ip = InternetAddress.tryParse(cidr.split('/').first.trim());
  return ip != null && ip.type == InternetAddressType.IPv4;
}

void _stripTunIpv6(
  Map<String, dynamic> tun,
  List<String> strippedFields,
  int index,
) {
  final addresses = _extractStrings(tun['address'])
    ..addAll(_extractStrings(tun['inet4_address']))
    ..addAll(_extractStrings(tun['inet6_address']));
  if (!addresses.any(_isIpv4Cidr)) {
    return; // Never strip IPv6 from an IPv6-only profile.
  }
  var changed = false;
  for (final key in [
    'address',
    'route_address',
    'route_exclude_address',
    'dns_address',
  ]) {
    final val = tun[key];
    if (val is List) {
      final filtered = val.where((e) => !_isIpv6Cidr(e.toString())).toList();
      if (filtered.length != val.length) {
        changed = true;
        if (filtered.isEmpty) {
          tun.remove(key);
        } else {
          tun[key] = filtered;
        }
      }
    } else if (val is String && _isIpv6Cidr(val)) {
      changed = true;
      tun.remove(key);
    }
  }
  for (final key in [
    'inet6_address',
    'inet6_route_address',
    'inet6_route_exclude_address',
  ]) {
    if (tun.remove(key) != null) changed = true;
  }
  if (changed) {
    strippedFields.add('inbounds[$index].address(ipv4-only)');
  }
}

void _ensureTunIpv6(
  Map<String, dynamic> tun,
  List<String> strippedFields,
  int index,
) {
  final addresses = _extractStrings(tun['address'])
    ..addAll(_extractStrings(tun['inet4_address']))
    ..addAll(_extractStrings(tun['inet6_address']));
  final hasIpv6 = addresses.any(_isIpv6Cidr);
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

List<String> _extractFakeIpRanges(Map<String, dynamic> root) {
  final dns = root['dns'];
  if (dns is! Map) return const [];
  final servers = _mapList(dns['servers']);
  final ranges = <String>[];
  for (final server in servers) {
    if (server['type']?.toString().toLowerCase() != 'fakeip') continue;
    for (final key in ['inet4_range', 'inet6_range']) {
      final raw = server[key]?.toString().trim();
      if (raw != null && raw.isNotEmpty) {
        ranges.add(raw);
      }
    }
  }
  return ranges;
}

String? _deriveTunPeerHostCidr(String cidr) {
  final parts = cidr.trim().split('/');
  if (parts.length != 2) return null;
  final addr = InternetAddress.tryParse(parts[0].trim());
  final prefixLen = int.tryParse(parts[1].trim());
  if (addr == null || prefixLen == null) return null;
  final bytes = List<int>.from(addr.rawAddress);
  final maxBits = bytes.length * 8;
  if (prefixLen >= maxBits) return null;
  // Increment host address by 1 (matching sing-tun's gateway/DNS peer derivation).
  var carry = 1;
  for (var i = bytes.length - 1; i >= 0 && carry > 0; i--) {
    final sum = bytes[i] + carry;
    bytes[i] = sum & 0xFF;
    carry = sum >> 8;
  }
  if (carry != 0) return null;
  final peerIp = InternetAddress.fromRawAddress(_toUint8List(bytes)).address;
  return '$peerIp/$maxBits';
}

void _ensureTunRouteExcludeAddress(
  Map<String, dynamic> tun, {
  required MobileTunSettings tunSettings,
  required bool effectiveEnableIpv6,
  required List<String> proxyIpCidrs,
  required List<String> fakeIpCidrs,
}) {
  final cidrs = _extractStrings(tun['address'])
    ..addAll(_extractStrings(tun['inet4_address']))
    ..addAll(_extractStrings(tun['inet6_address']));
  final hasV4 = cidrs.any(_isIpv4Cidr);
  final hasV6 = cidrs.any(_isIpv6Cidr);

  // Protect TUN's own subnets, TUN DNS server IPs (e.g. 172.19.0.2/32), and
  // any FakeIP pools from NEVER being excluded on Android; otherwise Android's
  // VpnService.excludeRoute() / BuildAutoRouteRanges() throws DNS packets out
  // of tun0 onto the physical NIC and breaks all domain resolution.
  final protectedCidrs = <String>[];
  for (final cidr in cidrs) {
    final net = _truncateNetworkCidr(cidr);
    if (net != null) protectedCidrs.add(net);
    final peer = _deriveTunPeerHostCidr(cidr);
    if (peer != null) protectedCidrs.add(peer);
  }
  for (final dnsAddr in _extractStrings(tun['dns_address'])) {
    final normalized = normalizeIpCidr(dnsAddr);
    if (normalized != null) protectedCidrs.add(normalized);
  }
  for (final fake in fakeIpCidrs) {
    final net = _truncateNetworkCidr(fake);
    if (net != null) protectedCidrs.add(net);
  }

  final rawExcludes = <String>[];
  final existing = tun['route_exclude_address'];
  if (existing is List) {
    for (final entry in existing) {
      final net = _truncateNetworkCidr(entry.toString());
      if (net != null && !rawExcludes.contains(net)) {
        rawExcludes.add(net);
      }
    }
  } else if (existing is String) {
    final net = _truncateNetworkCidr(existing);
    if (net != null) rawExcludes.add(net);
  }

  void addExclude(String rawCidr, {bool respectProxyRules = false}) {
    final network = _truncateNetworkCidr(rawCidr);
    if (network == null) return;
    if (_isIpv4Cidr(network) && !hasV4) return;
    if (_isIpv6Cidr(network) && !hasV6) return;
    if (respectProxyRules &&
        proxyIpCidrs.any((proxy) => _cidrsOverlap(network, proxy))) {
      return;
    }
    if (!rawExcludes.contains(network)) {
      rawExcludes.add(network);
    }
  }

  if (tunSettings.excludeLanRoutes) {
    for (final cidr in _lanExcludeCidrsV4) {
      addExclude(cidr, respectProxyRules: true);
    }
    if (effectiveEnableIpv6) {
      for (final cidr in _lanExcludeCidrsV6) {
        addExclude(cidr, respectProxyRules: true);
      }
    }
  }
  if (tunSettings.excludeMulticast) {
    addExclude(_multicastExcludeV4, respectProxyRules: true);
    if (effectiveEnableIpv6) {
      addExclude(_multicastExcludeV6, respectProxyRules: true);
    }
  }
  for (final custom in tunSettings.customExcludeCidrs) {
    final normalized = normalizeIpCidr(custom);
    if (normalized != null) {
      addExclude(normalized, respectProxyRules: true);
    }
  }

  final safeExcludes = _subtractProtectedCidrs(rawExcludes, protectedCidrs);
  if (safeExcludes.isNotEmpty) {
    tun['route_exclude_address'] = safeExcludes;
  } else {
    tun.remove('route_exclude_address');
  }
}

bool _cidrContains(
  ({List<int> bytes, int prefix}) outer,
  ({List<int> bytes, int prefix}) inner,
) {
  if (outer.bytes.length != inner.bytes.length || outer.prefix > inner.prefix) {
    return false;
  }
  return _prefixEquals(outer.bytes, inner.bytes, outer.prefix);
}

List<String> _subtractProtectedCidrs(
  List<String> candidates,
  List<String> protectedCidrs,
) {
  final parsedProtected = protectedCidrs
      .map(_parseCidrBytes)
      .whereType<({List<int> bytes, int prefix})>()
      .toList(growable: false);
  var current = candidates
      .map(_parseCidrBytes)
      .whereType<({List<int> bytes, int prefix})>()
      .toList();
  for (final prot in parsedProtected) {
    final next = <({List<int> bytes, int prefix})>[];
    for (final cidr in current) {
      if (cidr.bytes.length != prot.bytes.length) {
        next.add(cidr);
        continue;
      }
      final minPrefix = min(cidr.prefix, prot.prefix);
      if (!_prefixEquals(cidr.bytes, prot.bytes, minPrefix)) {
        next.add(cidr);
        continue;
      }
      if (_cidrContains(prot, cidr)) {
        // Fully inside protected TUN/DNS/FakeIP range -> drop completely.
        continue;
      }
      // `cidr` strictly contains `prot`; bisect around `prot` so protected
      // addresses stay routed into tun0 without breaking non-overlapping LANs.
      final maxSplits = cidr.bytes.length == 16 ? 24 : 32;
      if (prot.prefix - cidr.prefix > maxSplits) {
        // Skip overly wide IPv6 supernets (e.g. fc00::/7 minus /126) instead
        // of flooding Android Binder with 100+ routes; ip_is_private handles ULA.
        continue;
      }
      var cursor = cidr;
      while (cursor.prefix < prot.prefix) {
        final nextPrefix = cursor.prefix + 1;
        final leftBytes = List<int>.from(cursor.bytes);
        final rightBytes = List<int>.from(cursor.bytes);
        final byteIdx = cursor.prefix ~/ 8;
        final bitMask = 0x80 >> (cursor.prefix % 8);
        leftBytes[byteIdx] &= ~bitMask;
        rightBytes[byteIdx] |= bitMask;
        final left = (bytes: leftBytes, prefix: nextPrefix);
        final right = (bytes: rightBytes, prefix: nextPrefix);
        if (_cidrContains(left, prot)) {
          next.add(right);
          cursor = left;
        } else {
          next.add(left);
          cursor = right;
        }
      }
    }
    current = next;
  }

  final out = <String>[];
  for (final item in current) {
    final addr = InternetAddress.fromRawAddress(_toUint8List(item.bytes)).address;
    final formatted = '$addr/${item.prefix}';
    if (!out.contains(formatted)) {
      out.add(formatted);
    }
  }
  return out;
}

bool _cidrsOverlap(String a, String b) {
  final na = _parseCidrBytes(a);
  final nb = _parseCidrBytes(b);
  if (na == null || nb == null || na.bytes.length != nb.bytes.length) {
    return false;
  }
  final minPrefix = min(na.prefix, nb.prefix);
  return _prefixEquals(na.bytes, nb.bytes, minPrefix);
}

({List<int> bytes, int prefix})? _parseCidrBytes(String cidr) {
  final parts = cidr.trim().split('/');
  if (parts.isEmpty || parts.length > 2) return null;
  final addr = InternetAddress.tryParse(parts[0]);
  if (addr == null) return null;
  final bytes = List<int>.from(addr.rawAddress);
  final maxBits = bytes.length * 8;
  final prefix = parts.length == 2 ? int.tryParse(parts[1]) : maxBits;
  if (prefix == null || prefix < 0 || prefix > maxBits) return null;
  for (var bit = prefix; bit < maxBits; bit++) {
    bytes[bit ~/ 8] &= ~(0x80 >> (bit % 8));
  }
  return (bytes: bytes, prefix: prefix);
}

bool _prefixEquals(List<int> a, List<int> b, int prefixBits) {
  final fullBytes = prefixBits ~/ 8;
  for (var i = 0; i < fullBytes; i++) {
    if (a[i] != b[i]) return false;
  }
  final rem = prefixBits % 8;
  if (rem > 0) {
    final mask = (0xFF << (8 - rem)) & 0xFF;
    if ((a[fullBytes] & mask) != (b[fullBytes] & mask)) return false;
  }
  return true;
}

String? _truncateNetworkCidr(String cidr) {
  final parsed = _parseCidrBytes(cidr);
  if (parsed == null) return null;
  final network = InternetAddress.fromRawAddress(
    _toUint8List(parsed.bytes),
  ).address;
  return '$network/${parsed.prefix}';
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
    (r) => r is Map && r['action']?.toString().toLowerCase() == 'hijack-dns',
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

void _applyDnsIpStrategy(
  Map<String, dynamic> root,
  MobileIpStrategy ipStrategy, {
  required bool effectiveEnableIpv6,
}) {
  if (root['dns'] is! Map) return;
  final dns = _ensureMap(root, 'dns');
  if (!effectiveEnableIpv6) {
    dns['strategy'] = MobileIpStrategy.ipv4Only.wire;
    return;
  }
  final existing = dns['strategy']?.toString().trim().toLowerCase();
  if (ipStrategy == MobileIpStrategy.preferIpv4 && existing == 'ipv4_only') {
    return;
  }
  dns['strategy'] = ipStrategy.wire;
}

void _ensureDefaultDomainResolver(Map<String, dynamic> root) {
  final dns = root['dns'];
  if (dns is! Map) return;
  final servers = dns['servers'];
  if (servers is! List || servers.isEmpty) return;

  final route = _ensureMap(root, 'route');
  final existing = route['default_domain_resolver'];
  final hasExisting =
      (existing is String && existing.trim().isNotEmpty) ||
      (existing is Map && existing.isNotEmpty);
  if (hasExisting) return;

  final directDns = _findDirectDnsServer(root);
  if (directDns != null && directDns.isNotEmpty) {
    route['default_domain_resolver'] = directDns;
  }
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

bool _isLeadingInfraDnsRule(dynamic rule) {
  if (rule is! Map) return false;
  if (rule.containsKey('clash_mode')) return false;
  final outbound = rule['outbound']?.toString();
  return outbound != null && outbound.toLowerCase() == 'any';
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

String? _findDirectDnsServer(Map<String, dynamic> root) {
  final outbounds = _mapList(root['outbounds']);
  final directOutbounds = outbounds
      .where((o) => o['type'] == 'direct' && o['detour'] == null)
      .map((o) => o['tag']?.toString() ?? '')
      .where((t) => t.isNotEmpty)
      .toSet();
  final dns = root['dns'];
  if (dns is! Map) return null;
  final servers = _mapList(dns['servers']);
  for (final server in servers) {
    final tag = server['tag']?.toString();
    final detour = server['detour']?.toString();
    if (tag != null &&
        tag.isNotEmpty &&
        detour != null &&
        directOutbounds.contains(detour)) {
      return tag;
    }
  }
  for (final server in servers) {
    final tag = server['tag']?.toString();
    final type = server['type']?.toString().toLowerCase() ?? '';
    final lowerTag = tag?.toLowerCase() ?? '';
    if (type == 'fakeip' || type == 'rcode') continue;
    if (tag != null &&
        tag.isNotEmpty &&
        server['detour'] == null &&
        (type == 'local' ||
            lowerTag == 'local' ||
            lowerTag.contains('direct') ||
            lowerTag.contains('local') ||
            lowerTag.endsWith('-cn') ||
            lowerTag == 'cn')) {
      return tag;
    }
  }
  for (final server in servers) {
    final tag = server['tag']?.toString();
    final type = server['type']?.toString().toLowerCase() ?? '';
    if (type == 'fakeip' || type == 'rcode') continue;
    if (tag != null && tag.isNotEmpty && server['detour'] == null) {
      return tag;
    }
  }
  return null;
}

void _applyPrivateDirectPreference(
  Map<String, dynamic> root,
  bool privateDirect,
) {
  final outbounds = _mapList(root['outbounds']);
  root['outbounds'] = outbounds;
  final route = _ensureMap(root, 'route');
  final rules = route['rules'] is List
      ? List<dynamic>.from(route['rules'] as List)
      : <dynamic>[];

  if (!privateDirect) {
    rules.removeWhere(
      (r) =>
          r is Map &&
          r['ip_is_private'] == true &&
          r['outbound'] is String &&
          r['action'] != 'reject',
    );
    route['rules'] = rules;
    return;
  }

  final hasPrivateDirect = rules.any(
    (r) =>
        r is Map &&
        r['ip_is_private'] == true &&
        r['outbound'] is String &&
        r['action'] != 'reject',
  );
  if (hasPrivateDirect) return;

  final directTag = _ensureDirectOutbound(outbounds);
  var insertAt = 0;
  while (insertAt < rules.length && _isLeadingInfraRouteRule(rules[insertAt])) {
    insertAt++;
  }
  rules.insert(insertAt, <String, dynamic>{
    'ip_is_private': true,
    'outbound': directTag,
  });
  route['rules'] = rules;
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

void _applyMobileDiversion(
  Map<String, dynamic> root, {
  required String selectorTag,
  required Set<String> allOutboundTags,
  required MobileProxySettings mobileSettings,
}) {
  final outbounds = _mapList(root['outbounds']);
  root['outbounds'] = outbounds;
  final directTag = _ensureDirectOutbound(outbounds);
  final directDns = _findDirectDnsServer(root);

  final injectedRules = <Map<String, dynamic>>[];
  final directDnsDomains = <String>[];
  final directDnsPackages = <String>[];

  Map<String, dynamic> targetFields(MobileRuleAction action, String? nodeTag) {
    return switch (action) {
      MobileRuleAction.direct => {'outbound': directTag},
      MobileRuleAction.proxy => {'outbound': selectorTag},
      MobileRuleAction.block => {'action': 'reject'},
      MobileRuleAction.node => {
        'outbound':
            (nodeTag != null && allOutboundTags.contains(nodeTag))
                ? nodeTag
                : selectorTag,
      },
    };
  }

  // User custom multi-dimensional diversion rules.
  for (final rule in mobileSettings.customRules) {
    if (!rule.enabled || !rule.hasMatcher) continue;
    final target = targetFields(rule.action, rule.outboundTag);
    final envConstraints = <String, dynamic>{
      if (rule.wifiSsids.isNotEmpty) 'wifi_ssid': rule.wifiSsids,
      if (rule.networkTypes.isNotEmpty) 'network_type': rule.networkTypes,
    };

    final targetMatchers = <Map<String, dynamic>>[
      if (rule.domains.isNotEmpty) {'domain': rule.domains},
      if (rule.domainSuffixes.isNotEmpty)
        {'domain_suffix': rule.domainSuffixes},
      if (rule.domainKeywords.isNotEmpty)
        {'domain_keyword': rule.domainKeywords},
      if (rule.ipCidrs.isNotEmpty) {'ip_cidr': rule.ipCidrs},
      if (rule.packages.isNotEmpty) {'package_name': rule.packages},
      if (rule.ports.isNotEmpty) {'port': rule.ports},
    ];

    if (targetMatchers.isEmpty && envConstraints.isNotEmpty) {
      injectedRules.add({...envConstraints, ...target});
    } else {
      for (final matcher in targetMatchers) {
        injectedRules.add({...envConstraints, ...matcher, ...target});
      }
    }

    if (rule.action == MobileRuleAction.direct && envConstraints.isEmpty) {
      directDnsDomains.addAll(rule.domains);
      directDnsDomains.addAll(rule.domainSuffixes);
      directDnsPackages.addAll(rule.packages);
    }
  }

  // Enabled built-in offline diversion presets (OR across domain/IP/package).
  for (final presetId in mobileSettings.enabledPresets) {
    final preset = findMobilePresetRule(presetId);
    if (preset == null) continue;
    final action = mobileSettings.actionForPreset(preset);
    final target = targetFields(action, null);
    if (preset.domainSuffixes.isNotEmpty) {
      injectedRules.add({
        'domain_suffix': preset.domainSuffixes,
        ...target,
      });
      if (action == MobileRuleAction.direct) {
        directDnsDomains.addAll(preset.domainSuffixes);
      }
    }
    if (preset.ipCidrs.isNotEmpty) {
      injectedRules.add({'ip_cidr': preset.ipCidrs, ...target});
    }
    if (preset.packages.isNotEmpty) {
      injectedRules.add({'package_name': preset.packages, ...target});
      if (action == MobileRuleAction.direct) {
        directDnsPackages.addAll(preset.packages);
      }
    }
  }

  if (injectedRules.isNotEmpty) {
    final route = _ensureMap(root, 'route');
    final rules = route['rules'] is List
        ? List<dynamic>.from(route['rules'] as List)
        : <dynamic>[];
    var insertAt = 0;
    while (insertAt < rules.length &&
        _isLeadingInfraRouteRule(rules[insertAt])) {
      insertAt++;
    }
    rules.insertAll(insertAt, injectedRules);
    route['rules'] = rules;
  }

  // Split DNS for direct custom/preset domains/packages in rule mode.
  if ((directDnsDomains.isNotEmpty || directDnsPackages.isNotEmpty) &&
      directDns != null &&
      root['dns'] is Map) {
    final dns = _ensureMap(root, 'dns');
    final dnsRules = dns['rules'] is List
        ? List<dynamic>.from(dns['rules'] as List)
        : <dynamic>[];
    var insertAt = 0;
    while (insertAt < dnsRules.length &&
        _isLeadingInfraDnsRule(dnsRules[insertAt])) {
      insertAt++;
    }
    if (directDnsPackages.isNotEmpty) {
      dnsRules.insert(insertAt, <String, dynamic>{
        'package_name': directDnsPackages.toSet().toList(growable: false),
        'server': directDns,
      });
      insertAt++;
    }
    if (directDnsDomains.isNotEmpty) {
      final unique = directDnsDomains.toSet().toList(growable: false);
      dnsRules.insert(insertAt, <String, dynamic>{
        'domain_suffix': unique,
        'server': directDns,
      });
    }
    dns['rules'] = dnsRules;
  }
}

void _injectMobileClashModeRules(
  Map<String, dynamic> root,
  String selectorTag,
  MobileProxySettings mobileSettings,
) {
  final outbounds = _mapList(root['outbounds']);
  root['outbounds'] = outbounds;
  final firstOutbound =
      outbounds.firstOrNull?['tag']?.toString() ?? selectorTag;
  final directTag = _ensureDirectOutbound(outbounds);
  final directDns = _findDirectDnsServer(root);

  final route = _ensureMap(root, 'route');
  final rawFinal = route['final']?.toString();
  final effectiveFinal =
      (rawFinal != null && rawFinal.isNotEmpty) ? rawFinal : firstOutbound;
  final rules = route['rules'] is List
      ? List<dynamic>.from(route['rules'] as List)
      : <dynamic>[];

  bool hasCatchall(String mode, String outbound) => rules.any(
    (r) =>
        r is Map &&
        r.length == 2 &&
        r['clash_mode']?.toString().toLowerCase() == mode &&
        r['outbound']?.toString() == outbound,
  );

  var insertAt = 0;
  while (insertAt < rules.length && _isLeadingInfraRouteRule(rules[insertAt])) {
    insertAt++;
  }
  // Local whitelist entries take precedence even in global mode. Custom
  // rules and presets stay below the mode overrides.
  final domains = mobileSettings.localWhitelistDomains
      .map(normalizeDomainEntry)
      .whereType<String>()
      .toSet()
      .toList(growable: false);
  final ips = mobileSettings.localWhitelistIps
      .map(normalizeIpCidr)
      .whereType<String>()
      .toSet()
      .toList(growable: false);
  if (domains.isNotEmpty) {
    rules.insert(insertAt++, {'domain_suffix': domains, 'outbound': directTag});
  }
  if (ips.isNotEmpty) {
    rules.insert(insertAt++, {'ip_cidr': ips, 'outbound': directTag});
  }
  if (!hasCatchall('global', selectorTag)) {
    rules.insert(insertAt, <String, dynamic>{
      'clash_mode': 'global',
      'outbound': selectorTag,
    });
    insertAt++;
  }
  if (!hasCatchall('direct', directTag)) {
    rules.insert(insertAt, <String, dynamic>{
      'clash_mode': 'direct',
      'outbound': directTag,
    });
  }
  final hasRuleFallback = rules.any(
    (r) => r is Map && r['clash_mode']?.toString().toLowerCase() == 'rule',
  );
  if (!hasRuleFallback) {
    rules.add(<String, dynamic>{
      'clash_mode': 'rule',
      'outbound': effectiveFinal,
    });
  }
  route['rules'] = rules;

  if (root['dns'] is Map) {
    final dns = _ensureMap(root, 'dns');
    final finalDns = dns['final']?.toString();
    if ((finalDns != null && finalDns.isNotEmpty) || directDns != null) {
      final dnsRules = dns['rules'] is List
          ? List<dynamic>.from(dns['rules'] as List)
          : <dynamic>[];
      var dnsInsertAt = 0;
      while (dnsInsertAt < dnsRules.length &&
          _isLeadingInfraDnsRule(dnsRules[dnsInsertAt])) {
        dnsInsertAt++;
      }
      if (domains.isNotEmpty && directDns != null) {
        dnsRules.insert(dnsInsertAt++, {
          'domain_suffix': domains,
          'server': directDns,
        });
      }
      bool hasDnsCatchall(String mode, String server) => dnsRules.any(
        (r) =>
            r is Map &&
            r.length == 2 &&
            r['clash_mode']?.toString().toLowerCase() == mode &&
            r['server']?.toString() == server,
      );
      if (finalDns != null &&
          finalDns.isNotEmpty &&
          !hasDnsCatchall('global', finalDns)) {
        dnsRules.insert(dnsInsertAt, <String, dynamic>{
          'clash_mode': 'global',
          'server': finalDns,
        });
        dnsInsertAt++;
      }
      if (directDns != null && !hasDnsCatchall('direct', directDns)) {
        dnsRules.insert(dnsInsertAt, <String, dynamic>{
          'clash_mode': 'direct',
          'server': directDns,
        });
      }
      dns['rules'] = dnsRules;
    }
  }
}

/// Evaluates how a materialized sing-box config routes a given request.
///
/// Mirrors sing-box's top-down rule evaluation across `clash_mode`,
/// `ip_is_private`, `domain`, `domain_suffix`, `domain_keyword`, `ip_cidr`,
/// `package_name`, `wifi_ssid`, `network_type`, `port`, and `final`.
RouteDiagnosisResult diagnoseMaterializedRoute(
  Map<String, dynamic> materializedConfig, {
  String? domain,
  String? ip,
  String? packageName,
  String? wifiSsid,
  String? networkType,
  int? port,
  String clashMode = 'rule',
}) {
  final cleanDomain = domain?.trim().toLowerCase() ?? '';
  final cleanIp = ip?.trim() ?? '';
  final cleanPkg = packageName?.trim() ?? '';
  final cleanWifi = wifiSsid?.trim() ?? '';
  final cleanNet = networkType?.trim().toLowerCase() ?? '';
  final cleanMode = clashMode.trim().toLowerCase();

  final parts = <String>[
    if (cleanDomain.isNotEmpty) '域名 $cleanDomain',
    if (cleanIp.isNotEmpty) 'IP $cleanIp',
    if (cleanPkg.isNotEmpty) '应用 $cleanPkg',
    if (cleanWifi.isNotEmpty) 'Wi-Fi $cleanWifi',
    if (cleanNet.isNotEmpty) '网络 $cleanNet',
    if (port != null) '端口 $port',
  ];
  final summary = parts.isEmpty ? '空检测输入' : parts.join(' · ');

  final route = materializedConfig['route'];
  final rules = route is Map && route['rules'] is List
      ? (route['rules'] as List).whereType<Map>().toList()
      : const <Map>[];
  final notes = <String>[];

  // Check TUN-level Per-App bypass first!
  final inbounds = _mapList(materializedConfig['inbounds']);
  final tun = inbounds.where((i) => i['type'] == 'tun').firstOrNull;
  if (tun != null && cleanPkg.isNotEmpty) {
    final includePkgs = _extractStrings(tun['include_package']);
    final excludePkgs = _extractStrings(tun['exclude_package']);
    if (includePkgs.isNotEmpty && !includePkgs.contains(cleanPkg)) {
      return RouteDiagnosisResult(
        inputSummary: summary,
        clashMode: cleanMode,
        matchedRule: 'TUN 应用白名单绕过',
        matchedDetail: '$cleanPkg 不在仅代理应用列表中，流量不进入 VPN 隧道',
        outbound: 'direct（绕过 TUN）',
        isFinalFallback: false,
      );
    }
    if (excludePkgs.contains(cleanPkg)) {
      return RouteDiagnosisResult(
        inputSummary: summary,
        clashMode: cleanMode,
        matchedRule: 'TUN 应用黑名单绕过',
        matchedDetail: '$cleanPkg 已被设为绕过 VPN，流量直连系统网卡',
        outbound: 'direct（绕过 TUN）',
        isFinalFallback: false,
      );
    }
  }

  // Check TUN route_exclude_address for IP inputs!
  if (tun != null && cleanIp.isNotEmpty) {
    final excludes = _extractStrings(tun['route_exclude_address']);
    for (final cidr in excludes) {
      if (_cidrsOverlap(cleanIp, cidr)) {
        return RouteDiagnosisResult(
          inputSummary: summary,
          clashMode: cleanMode,
          matchedRule: 'TUN 路由排除（route_exclude_address）',
          matchedDetail: '$cleanIp 命中排除网段 $cidr，不进入 TUN 虚拟网卡',
          outbound: 'direct（绕过 TUN）',
          isFinalFallback: false,
        );
      }
    }
  }

  for (var i = 0; i < rules.length; i++) {
    final rule = rules[i];
    final action = rule['action']?.toString().toLowerCase();
    if (action == 'sniff' || action == 'hijack-dns') continue;
    if (rule['protocol'] == 'dns') continue;

    final reasons = <String>[];
    var matched = true;
    var hasCondition = false;

    if (rule.containsKey('clash_mode')) {
      hasCondition = true;
      final expected = rule['clash_mode']?.toString().toLowerCase() ?? '';
      if (expected != cleanMode) {
        matched = false;
      } else {
        reasons.add('clash_mode=$expected');
      }
    }

    if (matched && rule['ip_is_private'] == true) {
      hasCondition = true;
      final parsedIp = cleanIp.isEmpty ? null : InternetAddress.tryParse(cleanIp);
      if (parsedIp == null || !isForbiddenRemoteAddress(parsedIp)) {
        matched = false;
      } else {
        reasons.add('ip_is_private=true');
      }
    }

    if (matched && rule.containsKey('domain')) {
      hasCondition = true;
      final list = _extractStrings(rule['domain']).map((e) => e.toLowerCase());
      if (cleanDomain.isEmpty || !list.contains(cleanDomain)) {
        matched = false;
      } else {
        reasons.add('domain=$cleanDomain');
      }
    }

    if (matched && rule.containsKey('domain_suffix')) {
      hasCondition = true;
      final list = _extractStrings(
        rule['domain_suffix'],
      ).map((e) => e.toLowerCase().replaceFirst(RegExp(r'^\.'), ''));
      final hit = cleanDomain.isEmpty
          ? null
          : list.where((s) => cleanDomain == s || cleanDomain.endsWith('.$s')).firstOrNull;
      if (hit == null) {
        matched = false;
      } else {
        reasons.add('domain_suffix=$hit');
      }
    }

    if (matched && rule.containsKey('domain_keyword')) {
      hasCondition = true;
      final list = _extractStrings(
        rule['domain_keyword'],
      ).map((e) => e.toLowerCase());
      final hit = cleanDomain.isEmpty
          ? null
          : list.where((k) => k.isNotEmpty && cleanDomain.contains(k)).firstOrNull;
      if (hit == null) {
        matched = false;
      } else {
        reasons.add('domain_keyword=$hit');
      }
    }

    if (matched && rule.containsKey('ip_cidr')) {
      hasCondition = true;
      final list = _extractStrings(rule['ip_cidr']);
      final hit = cleanIp.isEmpty
          ? null
          : list.where((c) => _cidrsOverlap(cleanIp, c)).firstOrNull;
      if (hit == null) {
        matched = false;
      } else {
        reasons.add('ip_cidr=$hit');
      }
    }

    if (matched && rule.containsKey('package_name')) {
      hasCondition = true;
      final list = _extractStrings(rule['package_name']);
      if (cleanPkg.isEmpty || !list.contains(cleanPkg)) {
        matched = false;
      } else {
        reasons.add('package_name=$cleanPkg');
      }
    }

    if (matched && rule.containsKey('wifi_ssid')) {
      hasCondition = true;
      final list = _extractStrings(rule['wifi_ssid']);
      if (cleanWifi.isEmpty || !list.contains(cleanWifi)) {
        matched = false;
      } else {
        reasons.add('wifi_ssid=$cleanWifi');
      }
    }

    if (matched && rule.containsKey('network_type')) {
      hasCondition = true;
      final list = _extractStrings(
        rule['network_type'],
      ).map((e) => e.toLowerCase());
      if (cleanNet.isEmpty || !list.contains(cleanNet)) {
        matched = false;
      } else {
        reasons.add('network_type=$cleanNet');
      }
    }

    if (matched && rule.containsKey('port')) {
      hasCondition = true;
      final list = (rule['port'] is List ? rule['port'] as List : [rule['port']])
          .map((e) => (e as num?)?.toInt())
          .whereType<int>();
      if (port == null || !list.contains(port)) {
        matched = false;
      } else {
        reasons.add('port=$port');
      }
    }

    if (matched && rule.containsKey('rule_set')) {
      final sets = _extractStrings(rule['rule_set']);
      notes.add('跳过二进制规则集 ${sets.join(", ")}（运行时由 sing-box 内核匹配）');
      continue;
    }

    if (matched && hasCondition) {
      final outbound = action == 'reject'
          ? 'block（拦截）'
          : (rule['outbound']?.toString() ?? 'unknown');
      return RouteDiagnosisResult(
        inputSummary: summary,
        clashMode: cleanMode,
        matchedRule: '规则 #${i + 1}',
        matchedDetail: reasons.join(' & '),
        outbound: outbound,
        isFinalFallback: false,
        notes: notes,
      );
    }
  }

  final finalOutbound =
      (route is Map ? route['final']?.toString() : null) ?? 'default';
  return RouteDiagnosisResult(
    inputSummary: summary,
    clashMode: cleanMode,
    matchedRule: '兜底出站（route.final）',
    matchedDetail: '未命中显式规则，按配置默认出站转发',
    outbound: finalOutbound,
    isFinalFallback: true,
    notes: notes,
  );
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

/// Loopback-only Clash API client for Android libbox latency probing, live
/// Clash mode switching, connections inspection, and outlet IP checks.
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

  Future<bool> setMode(String mode) async {
    if (mode.isEmpty) return false;
    final client = _newClient();
    try {
      final uri = Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: port,
        path: '/configs',
      );
      final request = await client
          .patchUrl(uri)
          .timeout(const Duration(seconds: 5));
      request.followRedirects = false;
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $secret');
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode({'mode': mode}));
      final response = await request.close().timeout(
        const Duration(seconds: 6),
      );
      await response.drain<void>();
      return response.statusCode >= 200 && response.statusCode < 300;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<List<LiveConnection>> getConnections() async {
    final client = _newClient();
    try {
      final uri = Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: port,
        path: '/connections',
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
        return const [];
      }
      final body = await utf8
          .decodeStream(response)
          .timeout(const Duration(seconds: 4));
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['connections'] is List) {
        return (decoded['connections'] as List)
            .whereType<Map>()
            .map((e) => LiveConnection.fromClashApi(Map<String, dynamic>.from(e)))
            .toList(growable: false);
      }
      return const [];
    } catch (_) {
      return const [];
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> closeConnection(String id) async {
    if (id.isEmpty) return false;
    final client = _newClient();
    try {
      final uri = Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: port,
        path: '/connections/${Uri.encodeComponent(id)}',
      );
      final request = await client
          .deleteUrl(uri)
          .timeout(const Duration(seconds: 4));
      request.followRedirects = false;
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $secret');
      final response = await request.close().timeout(
        const Duration(seconds: 4),
      );
      await response.drain<void>();
      return response.statusCode >= 200 && response.statusCode < 300;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> closeAllConnections() async {
    final client = _newClient();
    try {
      final uri = Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: port,
        path: '/connections',
      );
      final request = await client
          .deleteUrl(uri)
          .timeout(const Duration(seconds: 4));
      request.followRedirects = false;
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $secret');
      final response = await request.close().timeout(
        const Duration(seconds: 4),
      );
      await response.drain<void>();
      return response.statusCode >= 200 && response.statusCode < 300;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// Queries external outlet IP & country (uses local mixed proxy if available
  /// or default Android TUN routing).
  Future<OutletIpInfo?> probeOutletIp({int? proxyPort}) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    if (proxyPort != null && proxyPort > 0) {
      client.findProxy = (_) => 'PROXY 127.0.0.1:$proxyPort';
    }
    try {
      final uri = Uri.parse('https://www.cloudflare.com/cdn-cgi/trace');
      final req = await client.getUrl(uri).timeout(const Duration(seconds: 5));
      req.followRedirects = false;
      final resp = await req.close().timeout(const Duration(seconds: 5));
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        final text = await utf8
            .decodeStream(resp)
            .timeout(const Duration(seconds: 4));
        String? ip;
        String? loc;
        for (final line in text.split('\n')) {
          final eq = line.indexOf('=');
          if (eq <= 0) continue;
          final k = line.substring(0, eq).trim();
          final v = line.substring(eq + 1).trim();
          if (k == 'ip' && v.isNotEmpty) ip = v;
          if (k == 'loc' && v.isNotEmpty) loc = v.toUpperCase();
        }
        if (ip != null && ip.isNotEmpty) {
          return OutletIpInfo(ip: ip, countryCode: loc);
        }
      } else {
        await resp.drain<void>();
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }
}
