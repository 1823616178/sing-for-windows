import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../theme/orbit_theme.dart';
import '../widgets/orbit_ui.dart';
import '../widgets/traffic_chart.dart';

enum _ConnectionFilter { all, active, closed, proxy, direct }

enum _ConnectionSort { newest, rate, totalBytes }

/// Real-time sing-box connection monitor with one-click whitelist and per-app rule actions.
class ConnectionsPage extends StatefulWidget {
  const ConnectionsPage({super.key, required this.controller});

  final ClientController controller;

  @override
  State<ConnectionsPage> createState() => _ConnectionsPageState();
}

class _ConnectionsPageState extends State<ConnectionsPage> {
  StreamSubscription<List<LiveConnection>>? _sub;
  final TextEditingController _searchController = TextEditingController();
  final Map<String, Future<AppIconBytes?>> _iconFutures = {};

  List<LiveConnection> _connections = const [];
  String _query = '';
  _ConnectionFilter _filter = _ConnectionFilter.all;
  _ConnectionSort _sort = _ConnectionSort.newest;
  bool _paused = false;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _loadInitial();
    _sub = widget.controller.watchLiveConnections().listen((items) {
      if (!mounted || _paused) return;
      setState(() {
        _connections = items;
        _loading = false;
      });
    });
  }

  Future<void> _loadInitial() async {
    try {
      final items = await widget.controller.getLiveConnections();
      if (!mounted) return;
      setState(() {
        if (!_paused) _connections = items;
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  Future<AppIconBytes?> _iconFor(String packageName) {
    return _iconFutures.putIfAbsent(
      packageName,
      () => widget.controller.getAppIcon(packageName),
    );
  }

  List<LiveConnection> _filteredConnections() {
    final q = _query.trim().toLowerCase();
    final filtered = _connections.where((c) {
      switch (_filter) {
        case _ConnectionFilter.all:
          break;
        case _ConnectionFilter.active:
          if (!c.isActive) return false;
        case _ConnectionFilter.closed:
          if (c.isActive) return false;
        case _ConnectionFilter.proxy:
          if (c.isDirect || c.isBlocked) return false;
        case _ConnectionFilter.direct:
          if (!c.isDirect) return false;
      }
      if (q.isEmpty) return true;
      return c.displayTarget.toLowerCase().contains(q) ||
          c.domain.toLowerCase().contains(q) ||
          c.destination.toLowerCase().contains(q) ||
          c.appName.toLowerCase().contains(q) ||
          c.packageName.toLowerCase().contains(q) ||
          c.rule.toLowerCase().contains(q) ||
          c.outbound.toLowerCase().contains(q) ||
          c.chainSummary.toLowerCase().contains(q);
    }).toList();

    switch (_sort) {
      case _ConnectionSort.newest:
        filtered.sort((a, b) => b.createdAtMs.compareTo(a.createdAtMs));
      case _ConnectionSort.rate:
        filtered.sort(
          (a, b) => (b.downlinkBps + b.uplinkBps).compareTo(
            a.downlinkBps + a.uplinkBps,
          ),
        );
      case _ConnectionSort.totalBytes:
        filtered.sort(
          (a, b) => (b.downlinkTotal + b.uplinkTotal).compareTo(
            a.downlinkTotal + a.uplinkTotal,
          ),
        );
    }
    return filtered;
  }

  Future<void> _exportCsv(List<LiveConnection> items) async {
    String csv(String v) => '"${v.replaceAll('"', '""')}"';
    final buf = StringBuffer(
      'id,active,network,target,domain,destination,app,package,rule,chain,down_bytes,up_bytes\n',
    );
    for (final c in items) {
      buf.writeln(
        [
          csv(c.id),
          c.isActive ? 'active' : 'closed',
          csv(c.network),
          csv(c.displayTarget),
          csv(c.domain),
          csv(c.destination),
          csv(c.appName),
          csv(c.packageName),
          csv(c.rule),
          csv(c.chainSummary),
          c.downlinkTotal,
          c.uplinkTotal,
        ].join(','),
      );
    }
    await Clipboard.setData(ClipboardData(text: buf.toString()));
    widget.controller.showToast('已导出 ${items.length} 条连接记录（CSV）到剪贴板');
  }

  Future<void> _openConnectionActions(LiveConnection conn) async {
    final destIp = conn.destinationHost;
    final hasValidIp = normalizeIpCidr(destIp) != null;
    final hasDomain =
        conn.domain.isNotEmpty && normalizeDomainEntry(conn.domain) != null;
    final hasPkg = conn.packageName.isNotEmpty;

    await showOrbitModal<void>(
      context: context,
      title: conn.displayTarget,
      icon: LucideIcons.activity,
      body: Builder(
        builder: (ctx) {
          final t = ctx.orbit;
          Widget kv(String label, String value) => Padding(
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 72,
                  child: Text(
                    label,
                    style: TextStyle(fontSize: 12, color: t.textMuted),
                  ),
                ),
                Expanded(
                  child: SelectableText(
                    value.isEmpty ? '—' : value,
                    style: OrbitFonts.mono(
                      ctx,
                      size: 11.5,
                      color: t.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
          );

          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              OrbitBox(
                backgroundColor: t.appBg,
                borderColor: t.borderSubtle,
                padding: const EdgeInsets.all(10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    kv('状态', conn.isActive ? '活跃中' : '已关闭'),
                    kv('协议', '${conn.network.toUpperCase()} ${conn.protocol}'.trim()),
                    if (conn.domain.isNotEmpty) kv('域名', conn.domain),
                    kv('目标地址', conn.destination),
                    if (conn.source.isNotEmpty) kv('来源', conn.source),
                    if (conn.appName.isNotEmpty || hasPkg)
                      kv(
                        '应用',
                        conn.appName.isNotEmpty &&
                                conn.appName != conn.packageName
                            ? '${conn.appName} (${conn.packageName})'
                            : conn.packageName,
                      ),
                    kv('命中规则', conn.rule),
                    kv('出站链路', conn.chainSummary),
                    kv(
                      '流量统计',
                      '↓ ${formatByteSize(conn.downlinkTotal)}  ↑ ${formatByteSize(conn.uplinkTotal)}',
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Text(
                '快捷分流与白名单操作',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: t.accentPrimary,
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (hasDomain)
                    OrbitButton(
                      label: '域名加入直连白名单',
                      icon: LucideIcons.shieldCheck,
                      compact: true,
                      style: OrbitButtonStyle.tinted,
                      onPressed: () async {
                        await widget.controller.addDomainToLocalWhitelist(
                          conn.domain,
                        );
                        if (ctx.mounted) Navigator.of(ctx).pop();
                      },
                    ),
                  if (hasValidIp)
                    OrbitButton(
                      label: 'IP 加入直连白名单',
                      icon: LucideIcons.globe,
                      compact: true,
                      onPressed: () async {
                        await widget.controller.addIpToLocalWhitelist(destIp);
                        if (ctx.mounted) Navigator.of(ctx).pop();
                      },
                    ),
                  if (hasPkg) ...[
                    OrbitButton(
                      label: '应用直连',
                      icon: LucideIcons.arrowRight,
                      compact: true,
                      onPressed: () async {
                        await widget.controller.addPackageToCustomRule(
                          conn.packageName,
                          MobileRuleAction.direct,
                          appName: conn.appName,
                        );
                        if (ctx.mounted) Navigator.of(ctx).pop();
                      },
                    ),
                    OrbitButton(
                      label: '应用代理',
                      icon: LucideIcons.earth,
                      compact: true,
                      onPressed: () async {
                        await widget.controller.addPackageToCustomRule(
                          conn.packageName,
                          MobileRuleAction.proxy,
                          appName: conn.appName,
                        );
                        if (ctx.mounted) Navigator.of(ctx).pop();
                      },
                    ),
                    OrbitButton(
                      label: '拦截该应用',
                      icon: LucideIcons.ban,
                      compact: true,
                      style: OrbitButtonStyle.danger,
                      onPressed: () async {
                        await widget.controller.addPackageToCustomRule(
                          conn.packageName,
                          MobileRuleAction.block,
                          appName: conn.appName,
                        );
                        if (ctx.mounted) Navigator.of(ctx).pop();
                      },
                    ),
                  ],
                ],
              ),
            ],
          );
        },
      ),
      actions: [
        OrbitButton(
          label: '复制详情',
          icon: LucideIcons.copy,
          compact: true,
          onPressed: () async {
            final text =
                'target=${conn.displayTarget}\n'
                'domain=${conn.domain}\n'
                'destination=${conn.destination}\n'
                'app=${conn.appName} (${conn.packageName})\n'
                'rule=${conn.rule}\n'
                'chain=${conn.chainSummary}\n'
                'down=${conn.downlinkTotal}, up=${conn.uplinkTotal}';
            await Clipboard.setData(ClipboardData(text: text));
            widget.controller.showToast('已复制连接详情');
          },
        ),
        if (conn.isActive)
          OrbitButton(
            label: '断开此连接',
            icon: LucideIcons.x,
            style: OrbitButtonStyle.danger,
            compact: true,
            onPressed: () async {
              final ok = await widget.controller.closeLiveConnection(conn.id);
              if (ok) {
                widget.controller.showToast('已断开该连接');
              }
              if (mounted) Navigator.of(context).pop();
            },
          ),
        OrbitButton(
          label: '关闭',
          compact: true,
          onPressed: () => Navigator.of(context).pop(),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final items = _filteredConnections();
    final activeCount = _connections.where((c) => c.isActive).length;
    var activeDownBps = 0;
    var activeUpBps = 0;
    for (final c in _connections) {
      if (c.isActive) {
        activeDownBps += c.downlinkBps;
        activeUpBps += c.uplinkBps;
      }
    }
    final downRate = formatTrafficRate(activeDownBps);
    final upRate = formatTrafficRate(activeUpBps);

    return Scaffold(
      backgroundColor: t.appBg,
      appBar: AppBar(
        backgroundColor: t.surfaceChrome,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        leading: OrbitIconButton(
          tooltip: '返回',
          icon: Icon(LucideIcons.arrowLeft, size: 18, color: t.textPrimary),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: Text('实时连接', style: OrbitFonts.heading(context, size: 16)),
        actions: [
          OrbitIconButton(
            tooltip: _paused ? '恢复实时刷新' : '暂停刷新',
            icon: Icon(
              _paused ? LucideIcons.play : LucideIcons.pause,
              size: 16,
              color: _paused ? t.accentPrimary : t.textSecondary,
            ),
            onPressed: () {
              setState(() => _paused = !_paused);
              if (!_paused) _loadInitial();
            },
          ),
          OrbitIconButton(
            tooltip: '导出 CSV',
            icon: Icon(LucideIcons.copy, size: 16, color: t.textSecondary),
            onPressed: items.isEmpty ? null : () => _exportCsv(items),
          ),
          OrbitIconButton(
            tooltip: '重置网络',
            icon: Icon(LucideIcons.refreshCw, size: 16, color: t.textSecondary),
            onPressed: widget.controller.resetNetworkConnections,
          ),
          OrbitIconButton(
            tooltip: '断开全部连接',
            icon: Icon(LucideIcons.trash2, size: 16, color: t.error),
            onPressed: activeCount == 0
                ? null
                : widget.controller.closeAllLiveConnections,
          ),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Divider(height: 1, thickness: 1, color: t.borderSubtle),
        ),
      ),
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  OrbitBox(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 9,
                    ),
                    child: Wrap(
                      spacing: 12,
                      runSpacing: 6,
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            OrbitTag(
                              icon: LucideIcons.activity,
                              label: '活跃 $activeCount / 共 ${_connections.length}',
                              muted: activeCount == 0,
                            ),
                            if (_paused)
                              const OrbitTag(
                                icon: LucideIcons.pause,
                                label: '已暂停',
                                warning: true,
                              ),
                          ],
                        ),
                        Text(
                          '↓ ${downRate.$1} ${downRate.$2}  ·  ↑ ${upRate.$1} ${upRate.$2}',
                          style: OrbitFonts.mono(
                            context,
                            size: 11.5,
                            color: t.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                  OrbitTextField(
                    controller: _searchController,
                    hintText: '筛选域名、IP、应用、包名、规则或节点…',
                    prefixIcon: LucideIcons.search,
                    suffix: _query.isNotEmpty
                        ? OrbitIconButton(
                            tooltip: '清空',
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                              minWidth: 32,
                              minHeight: 32,
                            ),
                            icon: Icon(
                              LucideIcons.x,
                              size: 14,
                              color: t.textMuted,
                            ),
                            onPressed: () {
                              _searchController.clear();
                              setState(() => _query = '');
                            },
                          )
                        : null,
                    onChanged: (v) => setState(() => _query = v),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      OrbitSegmentedControl<_ConnectionFilter>(
                        value: _filter,
                        onChanged: (v) => setState(() => _filter = v),
                        options: const [
                          OrbitSegmentOption(
                            value: _ConnectionFilter.all,
                            label: '全部',
                          ),
                          OrbitSegmentOption(
                            value: _ConnectionFilter.active,
                            label: '活跃',
                          ),
                          OrbitSegmentOption(
                            value: _ConnectionFilter.proxy,
                            label: '代理',
                          ),
                          OrbitSegmentOption(
                            value: _ConnectionFilter.direct,
                            label: '直连',
                          ),
                          OrbitSegmentOption(
                            value: _ConnectionFilter.closed,
                            label: '已关',
                          ),
                        ],
                      ),
                      OrbitSegmentedControl<_ConnectionSort>(
                        value: _sort,
                        onChanged: (v) => setState(() => _sort = v),
                        options: const [
                          OrbitSegmentOption(
                            value: _ConnectionSort.newest,
                            label: '最新',
                          ),
                          OrbitSegmentOption(
                            value: _ConnectionSort.rate,
                            label: '速率',
                          ),
                          OrbitSegmentOption(
                            value: _ConnectionSort.totalBytes,
                            label: '总流量',
                          ),
                        ],
                      ),
                    ],
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: t.borderSubtle),
            Expanded(
              child: _loading
                  ? Center(
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: t.accentPrimary,
                      ),
                    )
                  : items.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          _connections.isEmpty
                              ? '暂无连接记录（建立连接后实时显示）'
                              : '当前筛选条件下暂无匹配连接',
                          style: TextStyle(
                            fontSize: 13,
                            color: t.textSecondary,
                          ),
                        ),
                      ),
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
                      itemCount: items.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 8),
                      itemBuilder: (context, index) {
                        final conn = items[index];
                        return _ConnectionTile(
                          connection: conn,
                          iconLoader: _iconFor,
                          onTap: () => _openConnectionActions(conn),
                          onClose: conn.isActive
                              ? () => widget.controller.closeLiveConnection(
                                  conn.id,
                                )
                              : null,
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ConnectionTile extends StatelessWidget {
  const _ConnectionTile({
    required this.connection,
    required this.iconLoader,
    required this.onTap,
    required this.onClose,
  });

  final LiveConnection connection;
  final Future<AppIconBytes?> Function(String packageName) iconLoader;
  final VoidCallback onTap;
  final OrbitCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final c = connection;
    final hasLiveRate = c.downlinkBps > 0 || c.uplinkBps > 0;
    final downRate = formatTrafficRate(c.downlinkBps);
    final upRate = formatTrafficRate(c.uplinkBps);

    return OrbitBox(
      borderColor: c.isActive ? t.border : t.borderSubtle,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  OrbitStatusDot(
                    color: c.isActive ? t.accentSecondary : t.textDisabled,
                    size: 6.5,
                    glow: c.isActive,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      c.displayTarget,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: OrbitFonts.mono(
                        context,
                        size: 12.5,
                        weight: FontWeight.w600,
                        color: c.isActive ? t.textPrimary : t.textSecondary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  OrbitTag(
                    label: c.network.toUpperCase(),
                    muted: true,
                  ),
                  if (onClose != null)
                    OrbitIconButton(
                      tooltip: '断开连接',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 28,
                        minHeight: 28,
                      ),
                      icon: Icon(
                        LucideIcons.x,
                        size: 14,
                        color: t.textMuted,
                      ),
                      onPressed: onClose,
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  if (c.packageName.isNotEmpty) ...[
                    _SmallAppIcon(
                      packageName: c.packageName,
                      loader: iconLoader,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        c.appName.isNotEmpty ? c.appName : c.packageName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: t.textSecondary,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ] else
                    Expanded(
                      child: Text(
                        c.inbound.isNotEmpty ? c.inbound : '隧道流量',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: t.textMuted),
                      ),
                    ),
                  const SizedBox(width: 8),
                  Text(
                    '↓ ${formatByteSize(c.downlinkTotal)}  ↑ ${formatByteSize(c.uplinkTotal)}',
                    style: OrbitFonts.mono(
                      context,
                      size: 11,
                      color: t.textSecondary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (c.chainSummary.isNotEmpty)
                    OrbitTag(
                      label: c.chainSummary,
                      error: c.isBlocked,
                      warning: !c.isDirect && !c.isBlocked,
                      muted: false,
                    ),
                  if (c.rule.isNotEmpty) OrbitTag(label: c.rule, muted: true),
                  if (hasLiveRate)
                    Text(
                      '实时 ↓${downRate.$1}${downRate.$2} ↑${upRate.$1}${upRate.$2}',
                      style: OrbitFonts.mono(
                        context,
                        size: 10.5,
                        color: t.accentPrimary,
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SmallAppIcon extends StatelessWidget {
  const _SmallAppIcon({required this.packageName, required this.loader});

  final String packageName;
  final Future<AppIconBytes?> Function(String packageName) loader;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return FutureBuilder<AppIconBytes?>(
      future: loader(packageName),
      builder: (context, snap) {
        final bytes = snap.data;
        if (bytes == null || bytes.isEmpty) {
          return Icon(LucideIcons.smartphone, size: 14, color: t.textMuted);
        }
        return ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: Image.memory(
            bytes,
            width: 18,
            height: 18,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) =>
                Icon(LucideIcons.smartphone, size: 14, color: t.textMuted),
          ),
        );
      },
    );
  }
}
