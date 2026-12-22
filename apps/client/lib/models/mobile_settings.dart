import 'package:flutter/foundation.dart';

import 'ip_routing.dart';

const String chengliuAndroidPackageId = 'dev.chengliu.chengliu';
const int defaultMobileLanSharePort = 7890;
const List<String> defaultHttpProxyBypassDomains = <String>[
  'localhost',
  '127.0.0.1',
  '*.local',
  '*.lan',
];

enum MobileTunStack {
  gvisor,
  mixed,
  system;

  static MobileTunStack fromWire(String? value) => switch (value) {
    'mixed' => mixed,
    'system' => system,
    _ => gvisor,
  };

  String get wire => name;

  String get label => switch (this) {
    gvisor => 'gVisor（推荐）',
    mixed => 'Mixed（兼容）',
    system => 'System（高性能）',
  };
}

enum MobileIpStrategy {
  ipv4Only,
  preferIpv4,
  preferIpv6,
  ipv6Only;

  static MobileIpStrategy fromWire(String? value) => switch (value) {
    'prefer_ipv4' => preferIpv4,
    'prefer_ipv6' => preferIpv6,
    'ipv6_only' => ipv6Only,
    _ => ipv4Only,
  };

  String get wire => switch (this) {
    ipv4Only => 'ipv4_only',
    preferIpv4 => 'prefer_ipv4',
    preferIpv6 => 'prefer_ipv6',
    ipv6Only => 'ipv6_only',
  };

  String get label => switch (this) {
    ipv4Only => '仅 IPv4（默认）',
    preferIpv4 => '优先 IPv4',
    preferIpv6 => '优先 IPv6',
    ipv6Only => '仅 IPv6',
  };

  bool get enablesIpv6 => this != ipv4Only;
}

enum PerAppMode {
  off,
  exclude,
  include;

  static PerAppMode fromWire(String? value) => switch (value) {
    'exclude' => exclude,
    'include' => include,
    _ => off,
  };

  String get wire => name;

  String get label => switch (this) {
    off => '关闭（全部应用）',
    exclude => '黑名单（绕过已选）',
    include => '白名单（仅代理已选）',
  };

  String get shortLabel => switch (this) {
    off => '全部应用',
    exclude => '绕过模式',
    include => '仅代理模式',
  };
}

class PerAppSettings {
  const PerAppSettings({
    this.mode = PerAppMode.off,
    this.packages = const [],
    this.hideSystemApps = true,
    this.hideAppIcons = false,
  });

  final PerAppMode mode;
  final List<String> packages;
  final bool hideSystemApps;
  final bool hideAppIcons;

  bool get active => mode != PerAppMode.off && packages.isNotEmpty;

  PerAppSettings copyWith({
    PerAppMode? mode,
    List<String>? packages,
    bool? hideSystemApps,
    bool? hideAppIcons,
  }) => PerAppSettings(
    mode: mode ?? this.mode,
    packages: packages ?? this.packages,
    hideSystemApps: hideSystemApps ?? this.hideSystemApps,
    hideAppIcons: hideAppIcons ?? this.hideAppIcons,
  );

  bool sameTunnelEffect(PerAppSettings other) =>
      mode == other.mode && listEquals(packages, other.packages);

  Map<String, dynamic> toJson() => {
    'mode': mode.wire,
    'packages': packages,
    'hide_system_apps': hideSystemApps,
    'hide_app_icons': hideAppIcons,
  };

  factory PerAppSettings.fromJson(Map<String, dynamic> j) => PerAppSettings(
    mode: PerAppMode.fromWire(j['mode'] as String?),
    packages: _cleanStringList(j['packages']),
    hideSystemApps: (j['hide_system_apps'] as bool?) ?? true,
    hideAppIcons: (j['hide_app_icons'] as bool?) ?? false,
  );

  @override
  bool operator ==(Object other) =>
      other is PerAppSettings &&
      mode == other.mode &&
      listEquals(packages, other.packages) &&
      hideSystemApps == other.hideSystemApps &&
      hideAppIcons == other.hideAppIcons;

  @override
  int get hashCode =>
      Object.hash(mode, Object.hashAll(packages), hideSystemApps, hideAppIcons);
}

enum MobileRuleAction {
  direct,
  proxy,
  block,
  node;

  static MobileRuleAction fromWire(String? value) => switch (value) {
    'direct' => direct,
    'block' => block,
    'node' => node,
    _ => proxy,
  };

  String get wire => name;

  String get label => switch (this) {
    direct => '直连',
    proxy => '当前代理',
    block => '拦截',
    node => '指定节点',
  };
}

class MobileCustomRule {
  const MobileCustomRule({
    required this.id,
    required this.name,
    this.enabled = true,
    this.action = MobileRuleAction.direct,
    this.outboundTag,
    this.domains = const [],
    this.domainSuffixes = const [],
    this.domainKeywords = const [],
    this.ipCidrs = const [],
    this.packages = const [],
    this.wifiSsids = const [],
    this.networkTypes = const [],
    this.ports = const [],
  });

  final String id;
  final String name;
  final bool enabled;
  final MobileRuleAction action;
  final String? outboundTag;
  final List<String> domains;
  final List<String> domainSuffixes;
  final List<String> domainKeywords;
  final List<String> ipCidrs;
  final List<String> packages;
  final List<String> wifiSsids;
  final List<String> networkTypes;
  final List<int> ports;

  bool get hasMatcher =>
      domains.isNotEmpty ||
      domainSuffixes.isNotEmpty ||
      domainKeywords.isNotEmpty ||
      ipCidrs.isNotEmpty ||
      packages.isNotEmpty ||
      wifiSsids.isNotEmpty ||
      networkTypes.isNotEmpty ||
      ports.isNotEmpty;

  String get summary {
    final parts = <String>[];
    if (domains.isNotEmpty) parts.add('${domains.length} 域名');
    if (domainSuffixes.isNotEmpty) parts.add('${domainSuffixes.length} 后缀');
    if (domainKeywords.isNotEmpty) parts.add('${domainKeywords.length} 关键词');
    if (ipCidrs.isNotEmpty) parts.add('${ipCidrs.length} IP');
    if (packages.isNotEmpty) parts.add('${packages.length} 应用');
    if (wifiSsids.isNotEmpty) parts.add('${wifiSsids.length} Wi-Fi');
    if (networkTypes.isNotEmpty) parts.add(networkTypes.join('/'));
    if (ports.isNotEmpty) parts.add('${ports.length} 端口');
    return parts.isEmpty ? '空规则' : parts.join(' · ');
  }

  String get actionLabel =>
      action == MobileRuleAction.node &&
          outboundTag != null &&
          outboundTag!.isNotEmpty
      ? '节点:$outboundTag'
      : action.label;

  MobileCustomRule copyWith({
    String? id,
    String? name,
    bool? enabled,
    MobileRuleAction? action,
    String? Function()? outboundTag,
    List<String>? domains,
    List<String>? domainSuffixes,
    List<String>? domainKeywords,
    List<String>? ipCidrs,
    List<String>? packages,
    List<String>? wifiSsids,
    List<String>? networkTypes,
    List<int>? ports,
  }) => MobileCustomRule(
    id: id ?? this.id,
    name: name ?? this.name,
    enabled: enabled ?? this.enabled,
    action: action ?? this.action,
    outboundTag: outboundTag != null ? outboundTag() : this.outboundTag,
    domains: domains ?? this.domains,
    domainSuffixes: domainSuffixes ?? this.domainSuffixes,
    domainKeywords: domainKeywords ?? this.domainKeywords,
    ipCidrs: ipCidrs ?? this.ipCidrs,
    packages: packages ?? this.packages,
    wifiSsids: wifiSsids ?? this.wifiSsids,
    networkTypes: networkTypes ?? this.networkTypes,
    ports: ports ?? this.ports,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'enabled': enabled,
    'action': action.wire,
    if (outboundTag != null && outboundTag!.isNotEmpty)
      'outbound_tag': outboundTag,
    if (domains.isNotEmpty) 'domains': domains,
    if (domainSuffixes.isNotEmpty) 'domain_suffixes': domainSuffixes,
    if (domainKeywords.isNotEmpty) 'domain_keywords': domainKeywords,
    if (ipCidrs.isNotEmpty) 'ip_cidrs': ipCidrs,
    if (packages.isNotEmpty) 'packages': packages,
    if (wifiSsids.isNotEmpty) 'wifi_ssids': wifiSsids,
    if (networkTypes.isNotEmpty) 'network_types': networkTypes,
    if (ports.isNotEmpty) 'ports': ports,
  };

  factory MobileCustomRule.fromJson(Map<String, dynamic> j) => MobileCustomRule(
    id: (j['id'] as String?) ?? '',
    name: (j['name'] as String?) ?? '自定义规则',
    enabled: (j['enabled'] as bool?) ?? true,
    action: MobileRuleAction.fromWire(j['action'] as String?),
    outboundTag: j['outbound_tag'] as String?,
    domains: _cleanStringList(j['domains']),
    domainSuffixes: _cleanStringList(j['domain_suffixes']),
    domainKeywords: _cleanStringList(j['domain_keywords']),
    ipCidrs: _cleanStringList(j['ip_cidrs']),
    packages: _cleanStringList(j['packages']),
    wifiSsids: _cleanStringList(j['wifi_ssids']),
    networkTypes: _cleanStringList(j['network_types']),
    ports: ((j['ports'] as List?) ?? const [])
        .map((e) => (e as num?)?.toInt())
        .whereType<int>()
        .where((p) => p >= 1 && p <= 65535)
        .toList(growable: false),
  );

  @override
  bool operator ==(Object other) =>
      other is MobileCustomRule &&
      id == other.id &&
      name == other.name &&
      enabled == other.enabled &&
      action == other.action &&
      outboundTag == other.outboundTag &&
      listEquals(domains, other.domains) &&
      listEquals(domainSuffixes, other.domainSuffixes) &&
      listEquals(domainKeywords, other.domainKeywords) &&
      listEquals(ipCidrs, other.ipCidrs) &&
      listEquals(packages, other.packages) &&
      listEquals(wifiSsids, other.wifiSsids) &&
      listEquals(networkTypes, other.networkTypes) &&
      listEquals(ports, other.ports);

  @override
  int get hashCode => Object.hash(
    id,
    name,
    enabled,
    action,
    outboundTag,
    Object.hashAll(domains),
    Object.hashAll(domainSuffixes),
    Object.hashAll(domainKeywords),
    Object.hashAll(ipCidrs),
    Object.hashAll(packages),
    Object.hashAll(wifiSsids),
    Object.hashAll(networkTypes),
    Object.hashAll(ports),
  );
}

class MobilePresetRuleDefinition {
  const MobilePresetRuleDefinition({
    required this.id,
    required this.name,
    required this.description,
    required this.defaultAction,
    this.domainSuffixes = const [],
    this.ipCidrs = const [],
    this.packages = const [],
  });

  final String id;
  final String name;
  final String description;
  final MobileRuleAction defaultAction;
  final List<String> domainSuffixes;
  final List<String> ipCidrs;
  final List<String> packages;
}

/// Offline-ready built-in mobile diversion presets inspired by Karing's preset rules.
const List<MobilePresetRuleDefinition> mobilePresetRules = [
  MobilePresetRuleDefinition(
    id: 'ad_block',
    name: '广告与追踪拦截',
    description: '拦截常见广告与遥测域名（doubleclick / adservice / umeng 等）',
    defaultAction: MobileRuleAction.block,
    domainSuffixes: [
      'doubleclick.net',
      'googlesyndication.com',
      'googleadservices.com',
      'adservice.google.com',
      'ads.yahoo.com',
      'adnxs.com',
      'adsrvr.org',
      'taboola.com',
      'outbrain.com',
      'criteo.com',
      'applovin.com',
      'unityads.unity3d.com',
      'pangle.io',
      'pangolin-sdk-toutiao.com',
      'umeng.com',
      'umengcloud.com',
    ],
  ),
  MobilePresetRuleDefinition(
    id: 'cn_direct',
    name: '国内常用直连',
    description: '微信、支付宝、淘宝、抖音、B站、百度、网易、高德等国内常用服务直连',
    defaultAction: MobileRuleAction.direct,
    domainSuffixes: [
      'cn',
      'qq.com',
      'weixin.qq.com',
      'wechat.com',
      'taobao.com',
      'tmall.com',
      'alipay.com',
      'alicdn.com',
      'aliyun.com',
      'jd.com',
      '360buyimg.com',
      'baidu.com',
      'bdstatic.com',
      'bilibili.com',
      'hdslb.com',
      'bilivideo.com',
      'douyin.com',
      'bytedance.com',
      'byteimg.com',
      'zhihu.com',
      'xiaohongshu.com',
      'weibo.com',
      '163.com',
      '126.net',
      'amap.com',
      'meituan.com',
      'dianping.com',
      'pinduoduo.com',
      'mi.com',
      'xiaomi.com',
      'huawei.com',
    ],
    packages: [
      'com.tencent.mm',
      'com.eg.android.AlipayGphone',
      'com.taobao.taobao',
      'com.jingdong.app.mall',
      'tv.danmaku.bili',
      'com.ss.android.ugc.aweme',
      'com.xingin.xhs',
      'com.autonavi.minimap',
    ],
  ),
  MobilePresetRuleDefinition(
    id: 'apple_direct',
    name: 'Apple 服务直连',
    description: 'App Store、iCloud 与 Apple 推送服务优先直连',
    defaultAction: MobileRuleAction.direct,
    domainSuffixes: [
      'apple.com',
      'icloud.com',
      'icloud-content.com',
      'mzstatic.com',
      'cdn-apple.com',
      'me.com',
    ],
  ),
  MobilePresetRuleDefinition(
    id: 'ai_proxy',
    name: 'AI 服务代理',
    description: 'OpenAI / ChatGPT、Claude、Gemini、Perplexity、Cursor 等强制走代理',
    defaultAction: MobileRuleAction.proxy,
    domainSuffixes: [
      'openai.com',
      'chatgpt.com',
      'oaistatic.com',
      'oaiusercontent.com',
      'anthropic.com',
      'claude.ai',
      'gemini.google.com',
      'generativelanguage.googleapis.com',
      'aistudio.google.com',
      'deepmind.com',
      'perplexity.ai',
      'poe.com',
      'cursor.sh',
      'cursor.com',
      'grok.com',
      'x.ai',
    ],
    packages: [
      'com.openai.chatgpt',
      'com.anthropic.claude',
      'com.google.android.apps.bard',
      'ai.perplexity.app.android',
    ],
  ),
  MobilePresetRuleDefinition(
    id: 'google_proxy',
    name: 'Google 与 YouTube',
    description: 'Google 搜索、YouTube、Google Play 与 Firebase 走代理',
    defaultAction: MobileRuleAction.proxy,
    domainSuffixes: [
      'google.com',
      'googleapis.com',
      'googleusercontent.com',
      'gstatic.com',
      'googlevideo.com',
      'youtube.com',
      'youtu.be',
      'ytimg.com',
      'ggpht.com',
      'gmail.com',
      'googlemail.com',
      'gvt1.com',
      'gvt2.com',
    ],
    packages: [
      'com.google.android.youtube',
      'com.android.vending',
      'com.google.android.gm',
      'com.google.android.googlequicksearchbox',
    ],
  ),
  MobilePresetRuleDefinition(
    id: 'telegram_proxy',
    name: 'Telegram 消息代理',
    description: 'Telegram 域名、核心 IP 段与客户端走代理',
    defaultAction: MobileRuleAction.proxy,
    domainSuffixes: [
      't.me',
      'tdesktop.com',
      'telegra.ph',
      'telegram.me',
      'telegram.org',
      'telesco.pe',
    ],
    ipCidrs: [
      '91.108.4.0/22',
      '91.108.8.0/21',
      '91.108.16.0/22',
      '91.108.56.0/22',
      '149.154.160.0/20',
      '2001:67c:4e8::/48',
      '2001:b28:f23c::/47',
      '2001:b28:f23f::/48',
    ],
    packages: [
      'org.telegram.messenger',
      'org.telegram.messenger.web',
      'org.thunderdog.challegram',
    ],
  ),
  MobilePresetRuleDefinition(
    id: 'social_proxy',
    name: '国际社交与开发平台',
    description: 'GitHub、X/Twitter、Instagram、Discord、WhatsApp、Reddit 等走代理',
    defaultAction: MobileRuleAction.proxy,
    domainSuffixes: [
      'github.com',
      'githubusercontent.com',
      'githubassets.com',
      'x.com',
      'twitter.com',
      'twimg.com',
      'instagram.com',
      'cdninstagram.com',
      'facebook.com',
      'fbcdn.net',
      'whatsapp.com',
      'whatsapp.net',
      'discord.com',
      'discord.gg',
      'discordapp.com',
      'reddit.com',
      'redd.it',
      'tiktok.com',
      'netflix.com',
    ],
    packages: [
      'com.twitter.android',
      'com.instagram.android',
      'com.whatsapp',
      'com.discord',
      'com.reddit.frontpage',
    ],
  ),
  MobilePresetRuleDefinition(
    id: 'game_direct',
    name: '游戏下载直连',
    description: 'Steam CDN、Epic 下载及国内常见游戏服务器直连降延迟',
    defaultAction: MobileRuleAction.direct,
    domainSuffixes: [
      'steamcontent.com',
      'steamserver.net',
      'dl.steam.clngaa.com',
      'xz.pphimalayanrt.com',
      'cm.steampowered.com',
      'mihoyo.com',
      'hoyoverse.com',
      'yuanshen.com',
    ],
  ),
];

MobilePresetRuleDefinition? findMobilePresetRule(String id) {
  for (final preset in mobilePresetRules) {
    if (preset.id == id) return preset;
  }
  return null;
}

class MobileTunSettings {
  static const int currentSchemaVersion = 2;

  const MobileTunSettings({
    this.stack = MobileTunStack.gvisor,
    this.mtu = 0,
    this.strictRoute = false,
    this.ipStrategy = MobileIpStrategy.ipv4Only,
    this.allowBypass = false,
    this.excludeLanRoutes = true,
    this.excludeMulticast = true,
    this.customExcludeCidrs = const [],
    this.appendHttpProxy = false,
    this.httpProxyBypassDomains = defaultHttpProxyBypassDomains,
    this.enableLanShare = false,
    this.lanSharePort = defaultMobileLanSharePort,
    this.lanShareUsername = '',
    this.lanSharePassword = '',
  });

  final MobileTunStack stack;
  final int mtu;
  final bool strictRoute;
  final MobileIpStrategy ipStrategy;
  final bool allowBypass;
  final bool excludeLanRoutes;
  final bool excludeMulticast;
  final List<String> customExcludeCidrs;
  final bool appendHttpProxy;
  final List<String> httpProxyBypassDomains;
  final bool enableLanShare;
  final int lanSharePort;
  final String lanShareUsername;
  final String lanSharePassword;

  MobileTunSettings copyWith({
    MobileTunStack? stack,
    int? mtu,
    bool? strictRoute,
    MobileIpStrategy? ipStrategy,
    bool? allowBypass,
    bool? excludeLanRoutes,
    bool? excludeMulticast,
    List<String>? customExcludeCidrs,
    bool? appendHttpProxy,
    List<String>? httpProxyBypassDomains,
    bool? enableLanShare,
    int? lanSharePort,
    String? lanShareUsername,
    String? lanSharePassword,
  }) => MobileTunSettings(
    stack: stack ?? this.stack,
    mtu: mtu ?? this.mtu,
    strictRoute: strictRoute ?? this.strictRoute,
    ipStrategy: ipStrategy ?? this.ipStrategy,
    allowBypass: allowBypass ?? this.allowBypass,
    excludeLanRoutes: excludeLanRoutes ?? this.excludeLanRoutes,
    excludeMulticast: excludeMulticast ?? this.excludeMulticast,
    customExcludeCidrs: customExcludeCidrs ?? this.customExcludeCidrs,
    appendHttpProxy: appendHttpProxy ?? this.appendHttpProxy,
    httpProxyBypassDomains:
        httpProxyBypassDomains ?? this.httpProxyBypassDomains,
    enableLanShare: enableLanShare ?? this.enableLanShare,
    lanSharePort: lanSharePort ?? this.lanSharePort,
    lanShareUsername: lanShareUsername ?? this.lanShareUsername,
    lanSharePassword: lanSharePassword ?? this.lanSharePassword,
  );

  Map<String, dynamic> toJson() => {
    'schema_version': currentSchemaVersion,
    'stack': stack.wire,
    'mtu': mtu,
    'strict_route': strictRoute,
    'ip_strategy': ipStrategy.wire,
    'allow_bypass': allowBypass,
    'exclude_lan_routes': excludeLanRoutes,
    'exclude_multicast': excludeMulticast,
    'custom_exclude_cidrs': customExcludeCidrs,
    'append_http_proxy': appendHttpProxy,
    'http_proxy_bypass_domains': httpProxyBypassDomains,
    'enable_lan_share': enableLanShare,
    'lan_share_port': lanSharePort,
    'lan_share_username': lanShareUsername,
    'lan_share_password': lanSharePassword,
  };

  factory MobileTunSettings.fromJson(Map<String, dynamic> j) {
    final schemaVersion = (j['schema_version'] as num?)?.toInt() ?? 1;
    final rawStack = j['stack'] as String?;
    // v1 (<= 1.0.6) defaulted to `mixed`, which breaks TCP on Android 14-17
    // when self-exclusion or per-app routing prevents kernel SYN-ACK from
    // looping back into tun0. Upgrade legacy `mixed`/missing configs to gVisor
    // automatically while preserving explicit v2 user selections.
    final resolvedStack =
        schemaVersion < currentSchemaVersion &&
            (rawStack == null || rawStack == 'mixed')
        ? MobileTunStack.gvisor
        : MobileTunStack.fromWire(rawStack);
    final rawMtu = (j['mtu'] as num?)?.toInt() ?? 0;
    final rawPort = (j['lan_share_port'] as num?)?.toInt();
    return MobileTunSettings(
      stack: resolvedStack,
      mtu: rawMtu == 0 ? 0 : rawMtu.clamp(1280, 9000),
      strictRoute: (j['strict_route'] as bool?) ?? false,
      ipStrategy: MobileIpStrategy.fromWire(j['ip_strategy'] as String?),
      allowBypass: (j['allow_bypass'] as bool?) ?? false,
      excludeLanRoutes: (j['exclude_lan_routes'] as bool?) ?? true,
      excludeMulticast: (j['exclude_multicast'] as bool?) ?? true,
      customExcludeCidrs: _cleanStringList(j['custom_exclude_cidrs']),
      appendHttpProxy: (j['append_http_proxy'] as bool?) ?? false,
      httpProxyBypassDomains: j['http_proxy_bypass_domains'] is List
          ? _cleanStringList(j['http_proxy_bypass_domains'])
          : defaultHttpProxyBypassDomains,
      enableLanShare: (j['enable_lan_share'] as bool?) ?? false,
      lanSharePort: (rawPort != null && rawPort >= 1024 && rawPort <= 65535)
          ? rawPort
          : defaultMobileLanSharePort,
      lanShareUsername: (j['lan_share_username'] as String?) ?? '',
      lanSharePassword: (j['lan_share_password'] as String?) ?? '',
    );
  }

  @override
  bool operator ==(Object other) =>
      other is MobileTunSettings &&
      stack == other.stack &&
      mtu == other.mtu &&
      strictRoute == other.strictRoute &&
      ipStrategy == other.ipStrategy &&
      allowBypass == other.allowBypass &&
      excludeLanRoutes == other.excludeLanRoutes &&
      excludeMulticast == other.excludeMulticast &&
      listEquals(customExcludeCidrs, other.customExcludeCidrs) &&
      appendHttpProxy == other.appendHttpProxy &&
      listEquals(httpProxyBypassDomains, other.httpProxyBypassDomains) &&
      enableLanShare == other.enableLanShare &&
      lanSharePort == other.lanSharePort &&
      lanShareUsername == other.lanShareUsername &&
      lanSharePassword == other.lanSharePassword;

  @override
  int get hashCode => Object.hash(
    stack,
    mtu,
    strictRoute,
    ipStrategy,
    allowBypass,
    excludeLanRoutes,
    excludeMulticast,
    Object.hashAll(customExcludeCidrs),
    appendHttpProxy,
    Object.hashAll(httpProxyBypassDomains),
    enableLanShare,
    lanSharePort,
    lanShareUsername,
    lanSharePassword,
  );
}

class MobileSystemSettings {
  const MobileSystemSettings({
    this.excludeFromRecents = false,
    this.wakeLock = false,
    this.autoConnectAtBoot = false,
    this.showNotificationSpeed = true,
    this.enableTrafficStats = true,
    this.desensitizeStats = true,
    this.statsRetentionDays = 7,
    this.allowedAutomationPackages = const [],
  });

  final bool excludeFromRecents;
  final bool wakeLock;
  final bool autoConnectAtBoot;
  final bool showNotificationSpeed;
  final bool enableTrafficStats;
  final bool desensitizeStats;
  final int statsRetentionDays;
  final List<String> allowedAutomationPackages;

  bool sameTunnelEffect(MobileSystemSettings other) =>
      wakeLock == other.wakeLock &&
      showNotificationSpeed == other.showNotificationSpeed;

  MobileSystemSettings copyWith({
    bool? excludeFromRecents,
    bool? wakeLock,
    bool? autoConnectAtBoot,
    bool? showNotificationSpeed,
    bool? enableTrafficStats,
    bool? desensitizeStats,
    int? statsRetentionDays,
    List<String>? allowedAutomationPackages,
  }) => MobileSystemSettings(
    excludeFromRecents: excludeFromRecents ?? this.excludeFromRecents,
    wakeLock: wakeLock ?? this.wakeLock,
    autoConnectAtBoot: autoConnectAtBoot ?? this.autoConnectAtBoot,
    showNotificationSpeed: showNotificationSpeed ?? this.showNotificationSpeed,
    enableTrafficStats: enableTrafficStats ?? this.enableTrafficStats,
    desensitizeStats: desensitizeStats ?? this.desensitizeStats,
    statsRetentionDays: statsRetentionDays ?? this.statsRetentionDays,
    allowedAutomationPackages:
        allowedAutomationPackages ?? this.allowedAutomationPackages,
  );

  Map<String, dynamic> toJson() => {
    'exclude_from_recents': excludeFromRecents,
    'wake_lock': wakeLock,
    'auto_connect_at_boot': autoConnectAtBoot,
    'show_notification_speed': showNotificationSpeed,
    'enable_traffic_stats': enableTrafficStats,
    'desensitize_stats': desensitizeStats,
    'stats_retention_days': statsRetentionDays,
    'allowed_automation_packages': allowedAutomationPackages,
  };

  factory MobileSystemSettings.fromJson(Map<String, dynamic> j) =>
      MobileSystemSettings(
        excludeFromRecents: (j['exclude_from_recents'] as bool?) ?? false,
        wakeLock: (j['wake_lock'] as bool?) ?? false,
        autoConnectAtBoot: (j['auto_connect_at_boot'] as bool?) ?? false,
        showNotificationSpeed: (j['show_notification_speed'] as bool?) ?? true,
        enableTrafficStats: (j['enable_traffic_stats'] as bool?) ?? true,
        desensitizeStats: (j['desensitize_stats'] as bool?) ?? true,
        statsRetentionDays: ((j['stats_retention_days'] as num?)?.toInt() ?? 7)
            .clamp(1, 30),
        allowedAutomationPackages: _cleanStringList(
          j['allowed_automation_packages'],
        ),
      );

  @override
  bool operator ==(Object other) =>
      other is MobileSystemSettings &&
      excludeFromRecents == other.excludeFromRecents &&
      wakeLock == other.wakeLock &&
      autoConnectAtBoot == other.autoConnectAtBoot &&
      showNotificationSpeed == other.showNotificationSpeed &&
      enableTrafficStats == other.enableTrafficStats &&
      desensitizeStats == other.desensitizeStats &&
      statsRetentionDays == other.statsRetentionDays &&
      listEquals(allowedAutomationPackages, other.allowedAutomationPackages);

  @override
  int get hashCode => Object.hash(
    excludeFromRecents,
    wakeLock,
    autoConnectAtBoot,
    showNotificationSpeed,
    enableTrafficStats,
    desensitizeStats,
    statsRetentionDays,
    Object.hashAll(allowedAutomationPackages),
  );
}

class MobileProxySettings {
  const MobileProxySettings({
    this.privateDirect = true,
    this.localWhitelistDomains = const [],
    this.localWhitelistIps = const [],
    this.perApp = const PerAppSettings(),
    this.tun = const MobileTunSettings(),
    this.system = const MobileSystemSettings(),
    this.enabledPresets = const [],
    this.presetActions = const {},
    this.customRules = const [],
  });

  final bool privateDirect;
  final List<String> localWhitelistDomains;
  final List<String> localWhitelistIps;
  final PerAppSettings perApp;
  final MobileTunSettings tun;
  final MobileSystemSettings system;
  final List<String> enabledPresets;
  final Map<String, MobileRuleAction> presetActions;
  final List<MobileCustomRule> customRules;

  int get totalWhitelistCount =>
      localWhitelistDomains.length + localWhitelistIps.length;

  int get enabledCustomRuleCount => customRules.where((r) => r.enabled).length;

  MobileRuleAction actionForPreset(MobilePresetRuleDefinition preset) =>
      presetActions[preset.id] ?? preset.defaultAction;

  /// Returns true when changing from [this] to [other] requires rebuilding the
  /// runtime sing-box config or VPN interface.
  bool requiresTunnelRestart(MobileProxySettings other) =>
      privateDirect != other.privateDirect ||
      !listEquals(localWhitelistDomains, other.localWhitelistDomains) ||
      !listEquals(localWhitelistIps, other.localWhitelistIps) ||
      !perApp.sameTunnelEffect(other.perApp) ||
      tun != other.tun ||
      !system.sameTunnelEffect(other.system) ||
      !listEquals(enabledPresets, other.enabledPresets) ||
      !mapEquals(presetActions, other.presetActions) ||
      !listEquals(customRules, other.customRules);

  MobileProxySettings copyWith({
    bool? privateDirect,
    List<String>? localWhitelistDomains,
    List<String>? localWhitelistIps,
    PerAppSettings? perApp,
    MobileTunSettings? tun,
    MobileSystemSettings? system,
    List<String>? enabledPresets,
    Map<String, MobileRuleAction>? presetActions,
    List<MobileCustomRule>? customRules,
  }) => MobileProxySettings(
    privateDirect: privateDirect ?? this.privateDirect,
    localWhitelistDomains: localWhitelistDomains ?? this.localWhitelistDomains,
    localWhitelistIps: localWhitelistIps ?? this.localWhitelistIps,
    perApp: perApp ?? this.perApp,
    tun: tun ?? this.tun,
    system: system ?? this.system,
    enabledPresets: enabledPresets ?? this.enabledPresets,
    presetActions: presetActions ?? this.presetActions,
    customRules: customRules ?? this.customRules,
  );

  Map<String, dynamic> toJson() => {
    'private_direct': privateDirect,
    'local_whitelist_domains': localWhitelistDomains,
    'local_whitelist_ips': localWhitelistIps,
    'per_app': perApp.toJson(),
    'tun': tun.toJson(),
    'system': system.toJson(),
    'enabled_presets': enabledPresets,
    'preset_actions': {
      for (final e in presetActions.entries) e.key: e.value.wire,
    },
    'custom_rules': [for (final r in customRules) r.toJson()],
  };

  factory MobileProxySettings.fromJson(Map<String, dynamic> j) {
    final rawPresetActions = j['preset_actions'];
    final presetActions = <String, MobileRuleAction>{};
    if (rawPresetActions is Map) {
      rawPresetActions.forEach((k, v) {
        if (k != null && v is String) {
          presetActions[k.toString()] = MobileRuleAction.fromWire(v);
        }
      });
    }
    return MobileProxySettings(
      privateDirect: (j['private_direct'] as bool?) ?? true,
      localWhitelistDomains: _cleanStringList(j['local_whitelist_domains']),
      localWhitelistIps: _cleanStringList(j['local_whitelist_ips']),
      perApp: j['per_app'] is Map<String, dynamic>
          ? PerAppSettings.fromJson(j['per_app'] as Map<String, dynamic>)
          : const PerAppSettings(),
      tun: j['tun'] is Map<String, dynamic>
          ? MobileTunSettings.fromJson(j['tun'] as Map<String, dynamic>)
          : const MobileTunSettings(),
      system: j['system'] is Map<String, dynamic>
          ? MobileSystemSettings.fromJson(j['system'] as Map<String, dynamic>)
          : const MobileSystemSettings(),
      enabledPresets: _cleanStringList(j['enabled_presets']),
      presetActions: Map<String, MobileRuleAction>.unmodifiable(presetActions),
      customRules: ((j['custom_rules'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => MobileCustomRule.fromJson(Map<String, dynamic>.from(e)))
          .toList(growable: false),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is MobileProxySettings &&
      privateDirect == other.privateDirect &&
      listEquals(localWhitelistDomains, other.localWhitelistDomains) &&
      listEquals(localWhitelistIps, other.localWhitelistIps) &&
      perApp == other.perApp &&
      tun == other.tun &&
      system == other.system &&
      listEquals(enabledPresets, other.enabledPresets) &&
      mapEquals(presetActions, other.presetActions) &&
      listEquals(customRules, other.customRules);

  @override
  int get hashCode => Object.hash(
    privateDirect,
    Object.hashAll(localWhitelistDomains),
    Object.hashAll(localWhitelistIps),
    perApp,
    tun,
    system,
    Object.hashAll(enabledPresets),
    Object.hashAll(presetActions.entries),
    Object.hashAll(customRules),
  );
}

/// Validates and normalizes a domain string for local whitelist or rules.
String? normalizeDomainEntry(String input) {
  var host = input.trim().toLowerCase();
  if (host.startsWith('*.')) host = host.substring(2);
  if (host.startsWith('.')) host = host.substring(1);
  if (host.endsWith('.')) host = host.substring(0, host.length - 1);
  if (host.isEmpty ||
      host.length > 253 ||
      !host.contains('.') ||
      normalizeIpCidr(host) != null ||
      !RegExp(r'^[\p{L}\p{N}.-]+$', unicode: true).hasMatch(host)) {
    return null;
  }
  final labels = host.split('.');
  if (labels.any(
    (s) => s.isEmpty || s.length > 63 || s.startsWith('-') || s.endsWith('-'),
  )) {
    return null;
  }
  return host;
}

List<String> _cleanStringList(dynamic value) {
  if (value is! List) return const [];
  final seen = <String>{};
  final result = <String>[];
  for (final item in value) {
    final s = item?.toString().trim() ?? '';
    if (s.isNotEmpty && seen.add(s)) {
      result.add(s);
    }
  }
  return List<String>.unmodifiable(result);
}
