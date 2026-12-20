enum AnnouncementLevel {
  info,
  maintenance,
  urgent;

  static AnnouncementLevel fromWire(String? raw) => switch (raw) {
    'urgent' => AnnouncementLevel.urgent,
    'maintenance' => AnnouncementLevel.maintenance,
    _ => AnnouncementLevel.info,
  };

  String get label => switch (this) {
    AnnouncementLevel.urgent => '紧急',
    AnnouncementLevel.maintenance => '维护',
    AnnouncementLevel.info => '通知',
  };
}

class PortalAnnouncement {
  const PortalAnnouncement({
    required this.id,
    required this.title,
    required this.content,
    required this.level,
    required this.audience,
    required this.pinned,
    required this.popup,
    this.startsAt,
    this.endsAt,
    this.createdAt,
    this.updatedAt,
    required this.updatedTs,
    required this.read,
    this.readAt,
    this.isLegacy = false,
  });

  factory PortalAnnouncement.fromJson(Map<String, dynamic> j) {
    final updatedTs = (j['updated_ts'] as num?)?.toInt() ?? 0;
    final createdTs = (j['created_ts'] as num?)?.toInt() ?? 0;
    return PortalAnnouncement(
      id: (j['id'] as String? ?? '').trim(),
      title: (j['title'] as String? ?? '').trim(),
      content: (j['content'] as String? ?? '').trim(),
      level: AnnouncementLevel.fromWire(j['level'] as String?),
      audience: (j['audience'] as String? ?? 'all').trim(),
      pinned: j['pinned'] == true,
      popup: j['popup'] == true,
      startsAt: PortalOverview._date(j['starts_ts']),
      endsAt: PortalOverview._date(j['ends_ts']),
      createdAt: createdTs > 0 ? PortalOverview._date(createdTs) : null,
      updatedAt: updatedTs > 0 ? PortalOverview._date(updatedTs) : null,
      updatedTs: updatedTs,
      read: j['read'] == true,
      readAt: PortalOverview._date(j['read_ts']),
    );
  }

  factory PortalAnnouncement.legacy(String text) => PortalAnnouncement(
    id: 'legacy',
    title: '系统公告',
    content: text.trim(),
    level: AnnouncementLevel.info,
    audience: 'all',
    pinned: true,
    popup: false,
    updatedTs: 0,
    read: true,
    isLegacy: true,
  );

  final String id;
  final String title;
  final String content;
  final AnnouncementLevel level;
  final String audience;
  final bool pinned;
  final bool popup;
  final DateTime? startsAt;
  final DateTime? endsAt;
  final DateTime? createdAt;
  final DateTime? updatedAt;
  final int updatedTs;
  final bool read;
  final DateTime? readAt;
  final bool isLegacy;

  String get ackToken => '$id:$updatedTs';

  String get audienceLabel => switch (audience) {
    'public' => '公开公告',
    'groups' => '专属分组',
    _ => '全体用户',
  };

  PortalAnnouncement copyWith({bool? read, DateTime? readAt}) =>
      PortalAnnouncement(
        id: id,
        title: title,
        content: content,
        level: level,
        audience: audience,
        pinned: pinned,
        popup: popup,
        startsAt: startsAt,
        endsAt: endsAt,
        createdAt: createdAt,
        updatedAt: updatedAt,
        updatedTs: updatedTs,
        read: read ?? this.read,
        readAt: readAt ?? this.readAt,
        isLegacy: isLegacy,
      );
}

class PortalAnnouncementList {
  const PortalAnnouncementList({
    this.items = const [],
    this.unreadCount = 0,
    this.supported = true,
  });

  factory PortalAnnouncementList.fromJson(Map<String, dynamic> j) {
    final items = ((j['items'] as List?) ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(PortalAnnouncement.fromJson)
        .where((item) => item.id.isNotEmpty && item.content.isNotEmpty)
        .toList(growable: false);
    final unread =
        (j['unread_count'] as num?)?.toInt() ??
        items.where((item) => !item.read).length;
    return PortalAnnouncementList(
      items: items,
      unreadCount: unread,
      supported: j['supported'] != false,
    );
  }

  final List<PortalAnnouncement> items;
  final int unreadCount;
  final bool supported;
}

class PortalActivity {
  PortalActivity.fromJson(Map<String, dynamic> json)
    : live = json['live'] == true,
      items = [
        for (final row in json['items'] as List)
          (
            time: PortalOverview._date(row['ts'])!,
            action: row['action'] as String,
          ),
      ];
  final bool live;
  final List<({DateTime time, String action})> items;
}

class PortalDevice {
  PortalDevice.fromJson(Map<String, dynamic> j)
    : id = j['id'] as String,
      name = j['name'] as String,
      current = j['current'] as bool,
      last = PortalOverview._date(j['last'])!,
      expires = PortalOverview._date(j['expires'])!;
  final String id, name;
  final bool current;
  final DateTime last, expires;
}

class Usage {
  Usage.fromJson(Map<String, dynamic> j)
    : up = BigInt.parse(j['up'] as String),
      down = BigInt.parse(j['down'] as String) {
    if (up.isNegative || down.isNegative) throw const FormatException('流量数值无效');
  }
  final BigInt up, down;
  BigInt get total => up + down;
}

class PortalHistory {
  PortalHistory.fromJson(Map<String, dynamic> j, int days)
    : summary = Usage.fromJson(j['summary'] as Map<String, dynamic>),
      servers = (j['by_server'] as List)
          .map(
            (s) => (
              name: s['server_name'] as String,
              usage: Usage.fromJson(s as Map<String, dynamic>),
            ),
          )
          .toList() {
    const day = 86400;
    const offset = 8 * 3600;
    final last = ((j['effective_to'] as int) - 1 + offset) ~/ day;
    final from = j['effective_from'] as int;
    final points = <int, Usage>{};
    for (final row in j['points'] as List) {
      points[((row['t'] as int) + offset) ~/ day] = Usage.fromJson(
        row as Map<String, dynamic>,
      );
    }
    for (int i = last - days + 1; i <= last; i++) {
      final date = DateTime.fromMillisecondsSinceEpoch(
        i * day * 1000,
        isUtc: true,
      );
      records.add((date: '${date.month}/${date.day}', usage: points[i]));
    }
    partial = from > (last - days + 1) * day - offset;
    servers.sort((a, b) => b.usage.total.compareTo(a.usage.total));
  }
  final Usage summary;
  final List<({String name, Usage usage})> servers;
  final records = <({String date, Usage? usage})>[];
  late final bool partial;
}

enum PortalUpdate { unchanged, review, saved }

class DnsWhitelist {
  const DnsWhitelist({
    required this.revision,
    required this.domains,
    required this.ipCidrs,
  });

  factory DnsWhitelist.fromJson(Map<String, dynamic> json) => DnsWhitelist(
    revision: json['revision'] as String,
    domains: List<String>.from(json['domains'] as List),
    ipCidrs: List<String>.from(json['ip_cidrs'] as List),
  );

  final String revision;
  final List<String> domains;
  final List<String> ipCidrs;
}

class PortalNode {
  PortalNode.fromJson(Map<String, dynamic> j)
    : profileId = j['profile_id'] as String? ?? '',
      clientName = (j['client_name'] as String? ?? '').trim(),
      outbound = switch (j['outbound_tag']) {
        String tag when tag.isNotEmpty => tag,
        _ => null,
      },
      serverId = j['server_id'] as String,
      serverName = j['server_name'] as String? ?? '',
      inbound = j['inbound_tag'] as String? ?? '',
      protocol = j['protocol'] as String,
      enabled = j['enabled'] as bool,
      status = j['status'] as String;

  final String profileId, clientName;
  final String? outbound;

  String get displayName {
    if (clientName.isNotEmpty) return outbound ?? clientName;
    final server = serverName.isEmpty ? serverId : serverName;
    return inbound.isEmpty ? server : '$server · $inbound';
  }

  bool matches(String tag, String? id) =>
      outbound == tag && (profileId.isEmpty || id == null || profileId == id);

  final String serverId, serverName, inbound, protocol, status;
  final bool enabled;
  bool get supported => const {'tuic', 'vless', 'hysteria2'}.contains(protocol);
  bool get ready => supported && enabled && status == 'applied';

  String get label {
    if (!enabled) return '已停用';
    if (!supported) return '暂不支持';
    return switch (status) {
      'applied' => '可用',
      'pending' => '配置中',
      'stale' => '状态超时',
      'failed' => '配置异常',
      'rollback_failed' => '恢复异常',
      _ => '状态未知',
    };
  }
}

class PortalRuleFile {
  PortalRuleFile.fromJson(Map<String, dynamic> j)
    : tag = j['tag'] as String,
      path = (j['path'] as String?) ?? '',
      sha256 = (j['sha256'] as String?) ?? '',
      bytes = (j['bytes'] as num?)?.toInt() ?? 0,
      updatedAt = PortalOverview._date(j['updated_ts']);

  final String tag, path, sha256;
  final int bytes;
  final DateTime? updatedAt;
}

class PortalRulesManifest {
  PortalRulesManifest.fromJson(Map<String, dynamic> j)
    : files = ((j['files'] as List?) ?? const [])
          .map((e) => PortalRuleFile.fromJson(e as Map<String, dynamic>))
          .toList(growable: false),
      successAt = PortalOverview._date(j['success_ts']);

  final List<PortalRuleFile> files;
  final DateTime? successAt;
}

class PortalOverview {
  PortalOverview.fromJson(Map<String, dynamic> j)
    : this._(
        j['account'] as Map<String, dynamic>,
        j['nodes'] as List,
        j['server'] as String?,
        j['routing'] as String?,
        j['rules_manifest'] is Map<String, dynamic>
            ? PortalRulesManifest.fromJson(
                j['rules_manifest'] as Map<String, dynamic>,
              )
            : null,
      );

  PortalOverview._(
    Map<String, dynamic> account,
    List items,
    this.server,
    this.selectedRouting,
    this.rulesManifest,
  ) : configReady = account['config_ready'] as bool?,
      user = account['user_name'] as String,
      displayName = account['display_name'] as String,
      announcement = (account['announcement'] as String? ?? '').trim(),
      unreadAnnouncements = (account['unread_announcements'] as num?)?.toInt(),
      groups = (account['groups'] as List).cast<String>(),
      recommended = account['recommended_server'] as String?,
      blocked = account['config_blocked_reason'] as String?,
      serverRouting = account['routing'] as String?,
      rulesReady = (account['rules_ready'] as bool?) ?? false,
      routingRevision = account['routing_revision'] as String?,
      dnsWhitelistRevision = account['dns_whitelist_revision'] as String?,
      limit = BigInt.parse(account['limit_bytes'] as String),
      used = BigInt.parse(account['used_bytes'] as String),
      remaining = account['remaining_bytes'] == null
          ? null
          : BigInt.parse(account['remaining_bytes'] as String),
      expires = _date(account['expires_ts']),
      periodEnd = _date(account['period_end_ts']),
      nodes = items
          .map((item) => PortalNode.fromJson(item as Map<String, dynamic>))
          .toList(growable: false) {
    if (limit.isNegative ||
        used.isNegative ||
        (remaining?.isNegative ?? false) ||
        (limit != BigInt.zero && remaining == null)) {
      throw const FormatException('无效的流量数据');
    }
  }

  final String user, displayName, announcement;
  final int? unreadAnnouncements;
  final List<String> groups;
  final String? recommended,
      blocked,
      server,
      serverRouting,
      selectedRouting,
      routingRevision,
      dnsWhitelistRevision;
  final bool? configReady;
  final bool rulesReady;
  PortalRulesManifest? rulesManifest;
  bool get supportsRouting =>
      serverRouting != null || rulesReady || routingRevision != null;
  String get effectiveRouting => selectedRouting ?? serverRouting ?? 'global';
  String get routingDisplayLabel => selectedRouting == null
      ? '默认分流（${routingLabel(effectiveRouting)}）'
      : routingLabel(selectedRouting!);
  bool inScope(PortalNode n) => server == null || n.serverId == server;
  PortalNode? get recommendedNode => nodes
      .where((n) => n.ready && n.serverId == recommended)
      .firstOrNull;

  // Changes to a public remark do not increment the agent revision.
  bool nodeNamesChanged(PortalOverview previous) {
    final before = {
      for (final n in previous.nodes)
        if (n.profileId.isNotEmpty && previous.inScope(n))
          n.profileId: (n.clientName, n.outbound),
    };
    for (final n in nodes) {
      if (n.profileId.isEmpty || !inScope(n)) continue;
      if (before.remove(n.profileId) != (n.clientName, n.outbound)) return true;
    }
    return before.isNotEmpty;
  }

  bool get downloadable =>
      accountIssue == null && nodes.any((n) => n.ready && inScope(n));
  final BigInt limit, used;
  final BigInt? remaining;
  final DateTime? expires, periodEnd;
  final List<PortalNode> nodes;

  static String routingLabel(String mode) => switch (mode) {
    'cn' => '智能分流',
    'direct' => '全局直连',
    _ => '全局代理',
  };

  static String ruleTagLabel(String tag) => switch (tag) {
    'geosite-cn' => '国内域名 (geosite-cn)',
    'geoip-cn' => '国内 IP (geoip-cn)',
    'ads' => '广告拦截 (ads)',
    _ => tag,
  };

  String get title => displayName.isEmpty || user == displayName
      ? user
      : '$displayName · $user';
  bool get unlimited => limit == BigInt.zero;
  double? get usage => unlimited ? null : (used / limit).clamp(0.0, 1.0);
  int? get usagePercent => unlimited
      ? null
      : used >= limit
      ? 100
      : ((used * BigInt.from(100)) ~/ limit).toInt();
  int get readyCount => nodes.where((n) => n.ready).length;
  int get enabledCount => nodes.where((n) => n.enabled).length;
  int get appliedCount =>
      nodes.where((n) => n.enabled && n.status == 'applied').length;
  bool get provisioning => blocked == 'node_pending';
  bool canExportServer(String id) {
    if (id == 'all' ||
        !const {
          null,
          'node_pending',
          'node_failed',
          'node_stale',
          'rollback_failed',
        }.contains(blocked)) {
      return false;
    }
    final selected = nodes.where(
      (n) => n.enabled && n.supported && n.serverId == id,
    );
    return selected.isNotEmpty && selected.every((n) => n.ready);
  }

  String? get accountIssue => switch (blocked) {
    'expired' => '账号已到期，请续费后再使用',
    'quota' => '本期流量已用完',
    'disabled' => '账号已被停用，请联系管理员',
    'retired' || 'retiring' => '账号已停用或正在注销',
    'no_profiles' => '尚未分配可用节点，请联系管理员',
    'node_pending' => '节点正在下发配置，稍后将自动重试',
    'node_stale' => '节点状态同步超时，请联系管理员',
    'node_failed' => '节点配置异常，请联系管理员',
    'rollback_failed' => '节点配置回滚失败，请联系管理员',
    _ when blocked != null => '服务器暂不允许导出配置，请检查账号状态',
    _ when configReady == false => '服务器暂未准备好可用配置，请稍后重试',
    _ when effectiveRouting == 'cn' && !rulesReady => '分流规则尚未准备好，可先切换为「全局代理」',
    _ => null,
  };
  static DateTime? _date(Object? seconds) => seconds == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch((seconds as int) * 1000);

  static String dateText(DateTime d) {
    String pad(int n) => n.toString().padLeft(2, '0');
    return '${d.year}-${pad(d.month)}-${pad(d.day)} ${pad(d.hour)}:${pad(d.minute)}';
  }

  static String bytes(BigInt value) {
    const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB', 'PiB', 'EiB'];
    var unit = 0;
    var scale = BigInt.one;
    while (unit < units.length - 1 && value >= (scale << 10)) {
      scale <<= 10;
      unit++;
    }
    if (unit == 0) return '$value B';
    final amount = (value / scale)
        .toStringAsFixed(2)
        .replaceFirst(RegExp(r'\.?0+$'), '');
    return '$amount ${units[unit]}';
  }
}
