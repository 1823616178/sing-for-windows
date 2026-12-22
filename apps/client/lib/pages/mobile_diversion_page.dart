import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../theme/orbit_theme.dart';
import '../widgets/dns_whitelist_dialog.dart';
import '../widgets/orbit_ui.dart';

/// Unified mobile diversion hub:
/// 0. Local whitelist & TUN route exclusions
/// 1. Built-in offline presets & multi-dimensional custom rules
/// 2. Live/offline route diagnosis & outlet IP inspection
class MobileDiversionPage extends ConsumerStatefulWidget {
  const MobileDiversionPage({
    super.key,
    required this.controller,
    this.initialTab = 0,
  });

  final ClientController controller;
  final int initialTab;

  @override
  ConsumerState<MobileDiversionPage> createState() =>
      _MobileDiversionPageState();
}

class _MobileDiversionPageState extends ConsumerState<MobileDiversionPage> {
  late int _tab = widget.initialTab.clamp(0, 2);

  // Whitelist & Exclude editors
  final TextEditingController _whitelistInput = TextEditingController();
  final TextEditingController _excludeCidrInput = TextEditingController();

  // Route diagnosis inputs
  final TextEditingController _diagDomain = TextEditingController();
  final TextEditingController _diagIp = TextEditingController();
  final TextEditingController _diagPackage = TextEditingController();
  final TextEditingController _diagWifi = TextEditingController();
  final TextEditingController _diagPort = TextEditingController();
  String _diagNetworkType = '';
  RouteDiagnosisResult? _diagResult;
  bool _diagnosing = false;
  bool _refreshingIp = false;
  String _currentWifiSsid = '';

  @override
  void initState() {
    super.initState();
    _loadWifiSsid();
  }

  Future<void> _loadWifiSsid() async {
    try {
      final status = await widget.controller.getMobileSystemStatus();
      if (!mounted) return;
      if (status.activeWifiSsid.isNotEmpty) {
        setState(() => _currentWifiSsid = status.activeWifiSsid);
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _whitelistInput.dispose();
    _excludeCidrInput.dispose();
    _diagDomain.dispose();
    _diagIp.dispose();
    _diagPackage.dispose();
    _diagWifi.dispose();
    _diagPort.dispose();
    super.dispose();
  }

  Future<void> _addWhitelistEntry(MobileProxySettings mobile) async {
    final raw = _whitelistInput.text.trim();
    if (raw.isEmpty) return;
    final cidr = normalizeIpCidr(raw);
    if (cidr != null) {
      if (await widget.controller.addIpToLocalWhitelist(cidr)) {
        _whitelistInput.clear();
      }
      return;
    }
    final domain = normalizeDomainEntry(raw);
    if (domain != null) {
      if (await widget.controller.addDomainToLocalWhitelist(domain)) {
        _whitelistInput.clear();
      }
      return;
    }
    widget.controller.showToast('请输入有效域名（如 example.com）或 IP / 网段');
  }

  Future<void> _addExcludeCidr(MobileProxySettings mobile) async {
    final raw = _excludeCidrInput.text.trim();
    if (raw.isEmpty) return;
    final cidr = normalizeIpCidr(raw);
    if (cidr == null) {
      widget.controller.showToast('请输入有效 IP 或 CIDR 网段（如 10.20.0.0/16）');
      return;
    }
    if (mobile.tun.customExcludeCidrs.contains(cidr)) {
      widget.controller.showToast('网段 $cidr 已在排除列表中');
      return;
    }
    final ok = await widget.controller.updateMobileSettings(
      mobile.copyWith(
        tun: mobile.tun.copyWith(
          customExcludeCidrs: [...mobile.tun.customExcludeCidrs, cidr],
        ),
      ),
      toastLabel: '已添加 TUN 排除网段',
    );
    if (ok) _excludeCidrInput.clear();
  }

  Future<void> _runDiagnosis() async {
    setState(() => _diagnosing = true);
    try {
      final port = int.tryParse(_diagPort.text.trim());
      final result = await widget.controller.diagnoseRoute(
        domain: _diagDomain.text.trim(),
        ip: _diagIp.text.trim(),
        packageName: _diagPackage.text.trim(),
        wifiSsid: _diagWifi.text.trim(),
        networkType: _diagNetworkType,
        port: port,
      );
      if (mounted) {
        setState(() => _diagResult = result);
      }
    } finally {
      if (mounted) setState(() => _diagnosing = false);
    }
  }

  Future<void> _openCustomRuleEditor(
    MobileProxySettings mobile, {
    MobileCustomRule? editing,
    required List<NodeSummary> nodes,
  }) async {
    final nameCtrl = TextEditingController(text: editing?.name ?? '');
    final domainCtrl = TextEditingController(
      text: editing?.domains.join(', ') ?? '',
    );
    final suffixCtrl = TextEditingController(
      text: editing?.domainSuffixes.join(', ') ?? '',
    );
    final keywordCtrl = TextEditingController(
      text: editing?.domainKeywords.join(', ') ?? '',
    );
    final ipCtrl = TextEditingController(
      text: editing?.ipCidrs.join(', ') ?? '',
    );
    final pkgCtrl = TextEditingController(
      text: editing?.packages.join(', ') ?? '',
    );
    final wifiCtrl = TextEditingController(
      text: editing?.wifiSsids.join(', ') ?? '',
    );
    final portCtrl = TextEditingController(
      text: editing?.ports.join(', ') ?? '',
    );
    final outboundCtrl = TextEditingController(
      text: editing?.outboundTag ?? (nodes.isNotEmpty ? nodes.first.tag : ''),
    );

    var action = editing?.action ?? MobileRuleAction.direct;
    final netTypes = (editing?.networkTypes ?? const <String>[]).toSet();

    List<String> splitTokens(String text) => text
        .split(RegExp(r'[\s,;\n]+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList(growable: false);

    final savedRule = await showOrbitModal<MobileCustomRule>(
      context: context,
      title: editing == null ? '新增自定义分流规则' : '编辑分流规则',
      icon: LucideIcons.gitFork,
      barrierDismissible: false,
      body: StatefulBuilder(
        builder: (ctx, setModalState) {
          final t = ctx.orbit;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              OrbitTextField(
                controller: nameCtrl,
                label: '规则名称',
                hintText: '例如：公司内网直连 / 银行应用直连',
              ),
              const SizedBox(height: 10),
              Text(
                '匹配后动作',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: t.textSecondary,
                ),
              ),
              const SizedBox(height: 6),
              OrbitSegmentedControl<MobileRuleAction>(
                value: action,
                onChanged: (next) => setModalState(() => action = next),
                options: const [
                  OrbitSegmentOption(
                    value: MobileRuleAction.direct,
                    label: '直连',
                  ),
                  OrbitSegmentOption(
                    value: MobileRuleAction.proxy,
                    label: '代理',
                  ),
                  OrbitSegmentOption(
                    value: MobileRuleAction.block,
                    label: '拦截',
                  ),
                  OrbitSegmentOption(
                    value: MobileRuleAction.node,
                    label: '指定节点',
                  ),
                ],
              ),
              if (action == MobileRuleAction.node) ...[
                const SizedBox(height: 10),
                OrbitTextField(
                  controller: outboundCtrl,
                  label: '目标节点 / 出站标签',
                  hintText: '输入或从下方点选节点标签',
                ),
                if (nodes.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final node in nodes.take(12))
                        OrbitButton(
                          label: node.tag,
                          compact: true,
                          style: outboundCtrl.text == node.tag
                              ? OrbitButtonStyle.tinted
                              : OrbitButtonStyle.secondary,
                          onPressed: () => setModalState(
                            () => outboundCtrl.text = node.tag,
                          ),
                        ),
                    ],
                  ),
                ],
              ],
              const SizedBox(height: 10),
              OrbitTextField(
                controller: suffixCtrl,
                label: '域名后缀（逗号或换行分隔）',
                hintText: '例如：openai.com, claude.ai',
              ),
              const SizedBox(height: 8),
              OrbitTextField(
                controller: domainCtrl,
                label: '精确域名（可选）',
                hintText: '例如：api.example.com',
              ),
              const SizedBox(height: 8),
              OrbitTextField(
                controller: keywordCtrl,
                label: '域名关键词（可选）',
                hintText: '例如：tracker, analytics',
              ),
              const SizedBox(height: 8),
              OrbitTextField(
                controller: ipCtrl,
                label: '目标 IP / CIDR（可选）',
                hintText: '例如：1.1.1.1, 10.20.0.0/16',
              ),
              const SizedBox(height: 8),
              OrbitTextField(
                controller: pkgCtrl,
                label: 'Android 应用包名（可选）',
                hintText: '例如：com.tencent.mm',
                labelTrailing: OrbitButton(
                  label: '选择应用',
                  compact: true,
                  style: OrbitButtonStyle.link,
                  onPressed: () async {
                    final picked = await _pickInstalledPackages(
                      splitTokens(pkgCtrl.text).toSet(),
                    );
                    if (picked != null) {
                      setModalState(() => pkgCtrl.text = picked.join(', '));
                    }
                  },
                ),
              ),
              const SizedBox(height: 8),
              OrbitTextField(
                controller: wifiCtrl,
                label: '限定 Wi-Fi SSID（可选）',
                hintText: '留空则不限 Wi-Fi',
                labelTrailing: _currentWifiSsid.isNotEmpty
                    ? OrbitButton(
                        label: '填入当前 Wi-Fi',
                        compact: true,
                        style: OrbitButtonStyle.link,
                        onPressed: () {
                          final existing = splitTokens(wifiCtrl.text);
                          if (!existing.contains(_currentWifiSsid)) {
                            wifiCtrl.text = [
                              ...existing,
                              _currentWifiSsid,
                            ].join(', ');
                          }
                          setModalState(() {});
                        },
                      )
                    : null,
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Text(
                    '限定网络类型：',
                    style: TextStyle(fontSize: 12, color: t.textSecondary),
                  ),
                  const SizedBox(width: 8),
                  for (final nt in const [('wifi', 'Wi-Fi'), ('cellular', '蜂窝数据')])
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: OrbitButton(
                        label: nt.$2,
                        compact: true,
                        style: netTypes.contains(nt.$1)
                            ? OrbitButtonStyle.tinted
                            : OrbitButtonStyle.secondary,
                        onPressed: () => setModalState(() {
                          if (!netTypes.remove(nt.$1)) netTypes.add(nt.$1);
                        }),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              OrbitTextField(
                controller: portCtrl,
                label: '目标端口（可选）',
                hintText: '例如：443, 8443',
              ),
            ],
          );
        },
      ),
      actions: [
        OrbitButton(
          label: '取消',
          onPressed: () => Navigator.of(context).pop(),
        ),
        OrbitButton(
          label: '保存规则',
          style: OrbitButtonStyle.primary,
          onPressed: () {
            final domains = <String>[];
            for (final raw in splitTokens(domainCtrl.text)) {
              final d = normalizeDomainEntry(raw);
              if (d == null) {
                widget.controller.showToast('精确域名无效：$raw');
                return;
              }
              domains.add(d);
            }
            final suffixes = <String>[];
            for (final raw in splitTokens(suffixCtrl.text)) {
              final d = normalizeDomainEntry(raw);
              if (d == null) {
                widget.controller.showToast('域名后缀无效：$raw');
                return;
              }
              suffixes.add(d);
            }
            final keywords = splitTokens(keywordCtrl.text);
            final cidrs = <String>[];
            for (final raw in splitTokens(ipCtrl.text)) {
              final c = normalizeIpCidr(raw);
              if (c == null) {
                widget.controller.showToast('IP/CIDR 无效：$raw');
                return;
              }
              cidrs.add(c);
            }
            final packages = splitTokens(pkgCtrl.text);
            final wifis = splitTokens(wifiCtrl.text);
            final ports = <int>[];
            for (final raw in splitTokens(portCtrl.text)) {
              final p = int.tryParse(raw);
              if (p == null || p < 1 || p > 65535) {
                widget.controller.showToast('端口号无效：$raw');
                return;
              }
              ports.add(p);
            }
            final rule = MobileCustomRule(
              id: editing?.id ?? 'rule-${DateTime.now().millisecondsSinceEpoch}',
              name: nameCtrl.text.trim().isEmpty
                  ? '自定义规则'
                  : nameCtrl.text.trim(),
              enabled: editing?.enabled ?? true,
              action: action,
              outboundTag: action == MobileRuleAction.node
                  ? outboundCtrl.text.trim()
                  : null,
              domains: List<String>.unmodifiable(domains),
              domainSuffixes: List<String>.unmodifiable(suffixes),
              domainKeywords: List<String>.unmodifiable(keywords),
              ipCidrs: List<String>.unmodifiable(cidrs),
              packages: List<String>.unmodifiable(packages),
              wifiSsids: List<String>.unmodifiable(wifis),
              networkTypes: List<String>.unmodifiable(netTypes.toList()),
              ports: List<int>.unmodifiable(ports),
            );
            if (!rule.hasMatcher) {
              widget.controller.showToast('请至少填写一项匹配条件（域名、IP、应用、Wi-Fi、网络类型或端口）');
              return;
            }
            if (rule.action == MobileRuleAction.node &&
                (rule.outboundTag == null || rule.outboundTag!.isEmpty)) {
              widget.controller.showToast('指定节点动作需要选择或填写目标节点标签');
              return;
            }
            Navigator.of(context).pop(rule);
          },
        ),
      ],
    );

    nameCtrl.dispose();
    domainCtrl.dispose();
    suffixCtrl.dispose();
    keywordCtrl.dispose();
    ipCtrl.dispose();
    pkgCtrl.dispose();
    wifiCtrl.dispose();
    portCtrl.dispose();
    outboundCtrl.dispose();

    if (savedRule == null) return;
    final nextRules = mobile.customRules.toList();
    if (editing == null) {
      nextRules.insert(0, savedRule);
    } else {
      final idx = nextRules.indexWhere((r) => r.id == editing.id);
      if (idx >= 0) {
        nextRules[idx] = savedRule;
      } else {
        nextRules.insert(0, savedRule);
      }
    }
    await widget.controller.updateMobileSettings(
      mobile.copyWith(customRules: List<MobileCustomRule>.unmodifiable(nextRules)),
      toastLabel: editing == null ? '已新增分流规则' : '已更新分流规则',
    );
  }

  Future<List<String>?> _pickInstalledPackages(Set<String> initial) async {
    final result = await widget.controller.listInstalledApps();
    if (!mounted) return null;
    final selected = Set<String>.from(initial);
    var filter = '';
    return showOrbitModal<List<String>>(
      context: context,
      title: '选择应用包名',
      icon: LucideIcons.smartphone,
      body: StatefulBuilder(
        builder: (ctx, setModalState) {
          final q = filter.trim().toLowerCase();
          final apps = result.apps
              .where(
                (a) =>
                    q.isEmpty ||
                    a.appName.toLowerCase().contains(q) ||
                    a.packageName.toLowerCase().contains(q),
              )
              .take(80)
              .toList();
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              OrbitTextField(
                hintText: '搜索应用名或包名…',
                prefixIcon: LucideIcons.search,
                onChanged: (v) => setModalState(() => filter = v),
              ),
              const SizedBox(height: 8),
              if (apps.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  child: Text(
                    '暂无匹配应用',
                    style: TextStyle(fontSize: 12, color: ctx.orbit.textMuted),
                  ),
                )
              else
                for (final app in apps)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    value: selected.contains(app.packageName),
                    title: Text(
                      app.appName,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: ctx.orbit.textPrimary,
                      ),
                    ),
                    subtitle: Text(
                      app.packageName,
                      style: OrbitFonts.mono(
                        ctx,
                        size: 10.5,
                        color: ctx.orbit.textMuted,
                      ),
                    ),
                    onChanged: (v) => setModalState(() {
                      if (v == true) {
                        selected.add(app.packageName);
                      } else {
                        selected.remove(app.packageName);
                      }
                    }),
                  ),
            ],
          );
        },
      ),
      actions: [
        OrbitButton(
          label: '取消',
          onPressed: () => Navigator.of(context).pop(),
        ),
        OrbitButton(
          label: '确认 (${selected.length})',
          style: OrbitButtonStyle.primary,
          onPressed: () => Navigator.of(context).pop(selected.toList()..sort()),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final uiState = ref.watch(clientControllerProvider);
    final snap = uiState.snapshot;
    final mobile = snap.preferences.mobile;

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
        title: Text('白名单与分流中心', style: OrbitFonts.heading(context, size: 16)),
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
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: OrbitSegmentedControl<int>(
                value: _tab,
                expand: true,
                onChanged: (next) => setState(() => _tab = next),
                options: const [
                  OrbitSegmentOption(
                    value: 0,
                    label: '白名单与排除',
                    icon: LucideIcons.shieldCheck,
                  ),
                  OrbitSegmentOption(
                    value: 1,
                    label: '分流与预设',
                    icon: LucideIcons.gitFork,
                  ),
                  OrbitSegmentOption(
                    value: 2,
                    label: '规则诊断',
                    icon: LucideIcons.search,
                  ),
                ],
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 24),
                child: switch (_tab) {
                  0 => _buildWhitelistTab(context, snap, mobile),
                  1 => _buildDiversionTab(context, snap, mobile),
                  _ => _buildDiagnosisTab(context, snap),
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildWhitelistTab(
    BuildContext context,
    AppSnapshot snap,
    MobileProxySettings mobile,
  ) {
    final t = context.orbit;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        OrbitBox(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
          child: Column(
            children: [
              OrbitRowLine(
                title: '私有网络与局域网直连',
                subtitle: '内网地址（10.0.0.0/8、192.168.0.0/16 等）在规则与全局模式下均保持直连',
                trailing: OrbitSwitch(
                  value: mobile.privateDirect,
                  semanticLabel: '私有网络与局域网直连',
                  onChanged: (v) => widget.controller.updateMobileSettings(
                    mobile.copyWith(privateDirect: v),
                    toastLabel: '局域网直连设置',
                  ),
                ),
              ),
              OrbitRowLine(
                title: 'TUN 排除局域网路由',
                subtitle: '在 Android 虚拟网卡路由表中排除局域网网段，避免影响路由器后台与 NAS 访问',
                showTopBorder: true,
                trailing: OrbitSwitch(
                  value: mobile.tun.excludeLanRoutes,
                  semanticLabel: 'TUN 排除局域网路由',
                  onChanged: (v) => widget.controller.updateMobileSettings(
                    mobile.copyWith(
                      tun: mobile.tun.copyWith(excludeLanRoutes: v),
                    ),
                    toastLabel: 'TUN 局域网排除设置',
                  ),
                ),
              ),
              OrbitRowLine(
                title: 'TUN 排除组播地址（投屏 / mDNS）',
                subtitle: '排除 224.0.0.0/4、255.255.255.255/32 与 IPv6 组播，保障局域网投屏与设备发现',
                showTopBorder: true,
                trailing: OrbitSwitch(
                  value: mobile.tun.excludeMulticast,
                  semanticLabel: 'TUN 排除组播地址',
                  onChanged: (v) => widget.controller.updateMobileSettings(
                    mobile.copyWith(
                      tun: mobile.tun.copyWith(excludeMulticast: v),
                    ),
                    toastLabel: 'TUN 组播排除设置',
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        OrbitBox(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    LucideIcons.shieldCheck,
                    size: 16,
                    color: t.accentPrimary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '本地直连白名单（${mobile.totalWhitelistCount}）',
                      style: OrbitFonts.heading(context, size: 14),
                    ),
                  ),
                  if (snap.portalProfileId != null)
                    OrbitButton(
                      label: '账号云白名单',
                      compact: true,
                      style: OrbitButtonStyle.link,
                      onPressed: () => showDnsWhitelistDialog(
                        context,
                        snap.portalProfileId!,
                        widget.controller,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                '域名同时走直连 DNS 且命中直连出站，无需登录账号，离线适用于本机全部配置。',
                style: TextStyle(fontSize: 12, color: t.textSecondary),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: OrbitTextField(
                      controller: _whitelistInput,
                      hintText: '输入域名（如 example.com）或 IP / 网段',
                      onSubmitted: (_) => _addWhitelistEntry(mobile),
                    ),
                  ),
                  const SizedBox(width: 8),
                  OrbitButton(
                    label: '添加',
                    icon: LucideIcons.plus,
                    style: OrbitButtonStyle.primary,
                    onPressed: () => _addWhitelistEntry(mobile),
                  ),
                ],
              ),
              if (mobile.localWhitelistDomains.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  '直连域名 (${mobile.localWhitelistDomains.length})',
                  style: TextStyle(fontSize: 11.5, color: t.textMuted),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final d in mobile.localWhitelistDomains)
                      _RemovableChip(
                        label: d,
                        onRemove: () => widget.controller.updateMobileSettings(
                          mobile.copyWith(
                            localWhitelistDomains: mobile.localWhitelistDomains
                                .where((e) => e != d)
                                .toList(growable: false),
                          ),
                          toastLabel: '已移除直连域名',
                        ),
                      ),
                  ],
                ),
              ],
              if (mobile.localWhitelistIps.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  '直连 IP / 网段 (${mobile.localWhitelistIps.length})',
                  style: TextStyle(fontSize: 11.5, color: t.textMuted),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final ip in mobile.localWhitelistIps)
                      _RemovableChip(
                        label: ip,
                        onRemove: () => widget.controller.updateMobileSettings(
                          mobile.copyWith(
                            localWhitelistIps: mobile.localWhitelistIps
                                .where((e) => e != ip)
                                .toList(growable: false),
                          ),
                          toastLabel: '已移除直连 IP',
                        ),
                      ),
                  ],
                ),
              ],
              if (mobile.totalWhitelistCount == 0) ...[
                const SizedBox(height: 10),
                Text(
                  '尚未添加本地直连白名单条目，也可在「实时连接」页点击任意连接一键加入。',
                  style: TextStyle(fontSize: 12, color: t.textMuted),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 14),
        OrbitBox(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '自定义 TUN 路由排除网段 (${mobile.tun.customExcludeCidrs.length})',
                style: OrbitFonts.heading(context, size: 14),
              ),
              const SizedBox(height: 4),
              Text(
                '加入此处网段的流量完全绕过 Android VPN 虚拟网卡（优先于代理规则）。',
                style: TextStyle(fontSize: 12, color: t.textSecondary),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: OrbitTextField(
                      controller: _excludeCidrInput,
                      hintText: '输入 IP 或 CIDR，如 172.20.0.0/16',
                      onSubmitted: (_) => _addExcludeCidr(mobile),
                    ),
                  ),
                  const SizedBox(width: 8),
                  OrbitButton(
                    label: '添加',
                    icon: LucideIcons.plus,
                    onPressed: () => _addExcludeCidr(mobile),
                  ),
                ],
              ),
              if (mobile.tun.customExcludeCidrs.isNotEmpty) ...[
                const SizedBox(height: 10),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final cidr in mobile.tun.customExcludeCidrs)
                      _RemovableChip(
                        label: cidr,
                        onRemove: () => widget.controller.updateMobileSettings(
                          mobile.copyWith(
                            tun: mobile.tun.copyWith(
                              customExcludeCidrs: mobile.tun.customExcludeCidrs
                                  .where((e) => e != cidr)
                                  .toList(growable: false),
                            ),
                          ),
                          toastLabel: '已移除 TUN 排除网段',
                        ),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildDiversionTab(
    BuildContext context,
    AppSnapshot snap,
    MobileProxySettings mobile,
  ) {
    final t = context.orbit;
    final nodes = snap.activeProfile?.nodes ?? const <NodeSummary>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '自定义多维分流规则 (${mobile.customRules.length})',
                style: OrbitFonts.heading(
                  context,
                  size: 14,
                ).copyWith(color: t.accentPrimary),
              ),
            ),
            OrbitButton(
              label: '新增规则',
              icon: LucideIcons.plus,
              style: OrbitButtonStyle.primary,
              compact: true,
              onPressed: () => _openCustomRuleEditor(mobile, nodes: nodes),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (mobile.customRules.isEmpty)
          OrbitBox(
            padding: const EdgeInsets.all(14),
            child: Text(
              '支持按域名、IP、Android 应用包名、Wi-Fi SSID、网络类型和端口组合分流，并可指定任意节点、直连或拦截。',
              style: TextStyle(fontSize: 12.5, color: t.textSecondary),
            ),
          )
        else
          OrbitBox(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Column(
              children: [
                for (int i = 0; i < mobile.customRules.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: t.borderSubtle),
                  _CustomRuleRow(
                    rule: mobile.customRules[i],
                    onToggle: (enabled) {
                      final next = mobile.customRules.toList();
                      next[i] = next[i].copyWith(enabled: enabled);
                      widget.controller.updateMobileSettings(
                        mobile.copyWith(customRules: next),
                        toastLabel: enabled ? '已启用分流规则' : '已停用分流规则',
                      );
                    },
                    onEdit: () => _openCustomRuleEditor(
                      mobile,
                      editing: mobile.customRules[i],
                      nodes: nodes,
                    ),
                    onDelete: () {
                      final next = mobile.customRules.toList()..removeAt(i);
                      widget.controller.updateMobileSettings(
                        mobile.copyWith(customRules: next),
                        toastLabel: '已删除分流规则',
                      );
                    },
                  ),
                ],
              ],
            ),
          ),
        const SizedBox(height: 16),
        Text(
          '内置离线分流预设（无需外网规则集）',
          style: OrbitFonts.heading(
            context,
            size: 14,
          ).copyWith(color: t.accentPrimary),
        ),
        const SizedBox(height: 8),
        OrbitBox(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          child: Column(
            children: [
              for (int i = 0; i < mobilePresetRules.length; i++) ...[
                if (i > 0) Divider(height: 1, color: t.borderSubtle),
                _PresetRuleRow(
                  preset: mobilePresetRules[i],
                  enabled: mobile.enabledPresets.contains(
                    mobilePresetRules[i].id,
                  ),
                  action: mobile.actionForPreset(mobilePresetRules[i]),
                  onToggle: (on) {
                    final next = mobile.enabledPresets.toSet();
                    if (on) {
                      next.add(mobilePresetRules[i].id);
                    } else {
                      next.remove(mobilePresetRules[i].id);
                    }
                    widget.controller.updateMobileSettings(
                      mobile.copyWith(enabledPresets: next.toList()),
                      toastLabel: '预设分流已更新',
                    );
                  },
                  onActionChanged: (action) {
                    final nextActions = Map<String, MobileRuleAction>.from(
                      mobile.presetActions,
                    )..[mobilePresetRules[i].id] = action;
                    widget.controller.updateMobileSettings(
                      mobile.copyWith(presetActions: nextActions),
                      toastLabel: '预设动作已更新',
                    );
                  },
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildDiagnosisTab(BuildContext context, AppSnapshot snap) {
    final t = context.orbit;
    final outlet = snap.outletIp != null
        ? OutletIpInfo(
            ip: snap.outletIp!,
            countryCode: snap.outletCountryCode,
          )
        : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        OrbitBox(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '路由与分流命中诊断',
                style: OrbitFonts.heading(context, size: 14),
              ),
              const SizedBox(height: 4),
              Text(
                '输入任意域名、目标 IP、应用包名或 Wi-Fi 名称，即时模拟当前运行配置会命中哪条规则与出站。',
                style: TextStyle(fontSize: 12, color: t.textSecondary),
              ),
              const SizedBox(height: 12),
              OrbitTextField(
                controller: _diagDomain,
                label: '目标域名',
                hintText: '例如：api.openai.com',
              ),
              const SizedBox(height: 8),
              OrbitTextField(
                controller: _diagIp,
                label: '目标 IP（可选）',
                hintText: '例如：192.168.1.1 或 1.1.1.1',
              ),
              const SizedBox(height: 8),
              OrbitTextField(
                controller: _diagPackage,
                label: '应用包名（可选）',
                hintText: '例如：com.tencent.mm',
              ),
              const SizedBox(height: 8),
              OrbitTextField(
                controller: _diagWifi,
                label: 'Wi-Fi SSID（可选）',
                hintText: '例如：Office-5G',
                labelTrailing: _currentWifiSsid.isNotEmpty
                    ? OrbitButton(
                        label: '当前：$_currentWifiSsid',
                        compact: true,
                        style: OrbitButtonStyle.link,
                        onPressed: () =>
                            setState(() => _diagWifi.text = _currentWifiSsid),
                      )
                    : null,
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OrbitTextField(
                      controller: _diagPort,
                      label: '目标端口',
                      hintText: '443',
                      keyboardType: TextInputType.number,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '网络类型',
                          style: TextStyle(
                            fontSize: 12,
                            color: t.textSecondary,
                          ),
                        ),
                        const SizedBox(height: 6),
                        OrbitSegmentedControl<String>(
                          value: _diagNetworkType,
                          expand: true,
                          onChanged: (v) =>
                              setState(() => _diagNetworkType = v),
                          options: const [
                            OrbitSegmentOption(value: '', label: '默认'),
                            OrbitSegmentOption(value: 'wifi', label: 'Wi-Fi'),
                            OrbitSegmentOption(
                              value: 'cellular',
                              label: '蜂窝',
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              OrbitButton(
                label: _diagnosing ? '正在诊断…' : '开始诊断',
                icon: LucideIcons.search,
                style: OrbitButtonStyle.primary,
                expand: true,
                loading: _diagnosing,
                onPressed: _runDiagnosis,
              ),
            ],
          ),
        ),
        if (_diagResult case final result?) ...[
          const SizedBox(height: 12),
          OrbitBox(
            padding: const EdgeInsets.all(14),
            borderColor: t.accentPrimaryRing,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      '诊断结果',
                      style: OrbitFonts.heading(context, size: 14),
                    ),
                    OrbitTag(
                      label: '出站：${result.outbound}',
                      warning: result.outbound != 'direct' &&
                          result.outbound != 'block' &&
                          result.outbound != 'reject',
                      error: result.outbound == 'block' ||
                          result.outbound == 'reject',
                    ),
                    OrbitTag(label: '模式：${result.clashMode}', muted: true),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  '命中规则：${result.matchedRule}',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: t.textPrimary,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  result.matchedDetail,
                  style: OrbitFonts.mono(
                    context,
                    size: 11.5,
                    color: t.textSecondary,
                  ),
                ),
                for (final note in result.notes) ...[
                  const SizedBox(height: 6),
                  Text(
                    '• $note',
                    style: TextStyle(fontSize: 12, color: t.textMuted),
                  ),
                ],
              ],
            ),
          ),
        ],
        const SizedBox(height: 14),
        OrbitBox(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              const OrbitIconTile(icon: LucideIcons.globe, lit: true),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '外网出口与连通性检测',
                      style: OrbitFonts.heading(context, size: 13.5),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      outlet != null
                          ? '当前出口：${outlet.displayLabel}'
                          : '尚未检测出口 IP（支持 IP 与国家归属检测）',
                      style: OrbitFonts.mono(
                        context,
                        size: 11.5,
                        color: t.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              OrbitButton(
                label: _refreshingIp ? '检测中…' : '立即检测',
                icon: LucideIcons.refreshCw,
                compact: true,
                loading: _refreshingIp,
                onPressed: () async {
                  setState(() => _refreshingIp = true);
                  try {
                    await widget.controller.refreshOutletIp();
                  } finally {
                    if (mounted) setState(() => _refreshingIp = false);
                  }
                },
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _RemovableChip extends StatelessWidget {
  const _RemovableChip({required this.label, required this.onRemove});

  final String label;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return Container(
      padding: const EdgeInsets.fromLTRB(9, 4, 5, 4),
      decoration: BoxDecoration(
        color: t.appBg,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: t.borderControl),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(label, style: OrbitFonts.mono(context, size: 11.5)),
          const SizedBox(width: 4),
          InkWell(
            onTap: onRemove,
            borderRadius: BorderRadius.circular(4),
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: Icon(LucideIcons.x, size: 12, color: t.textMuted),
            ),
          ),
        ],
      ),
    );
  }
}

class _CustomRuleRow extends StatelessWidget {
  const _CustomRuleRow({
    required this.rule,
    required this.onToggle,
    required this.onEdit,
    required this.onDelete,
  });

  final MobileCustomRule rule;
  final ValueChanged<bool> onToggle;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 9),
      child: Row(
        children: [
          OrbitSwitch(
            value: rule.enabled,
            semanticLabel: rule.name,
            onChanged: onToggle,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      rule.name,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: rule.enabled ? t.textPrimary : t.textMuted,
                      ),
                    ),
                    OrbitTag(
                      label: rule.actionLabel,
                      error: rule.action == MobileRuleAction.block,
                      warning:
                          rule.action == MobileRuleAction.proxy ||
                          rule.action == MobileRuleAction.node,
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  rule.summary,
                  style: TextStyle(fontSize: 11.5, color: t.textMuted),
                ),
              ],
            ),
          ),
          OrbitIconButton(
            tooltip: '编辑规则',
            icon: Icon(LucideIcons.settings, size: 15, color: t.textSecondary),
            onPressed: onEdit,
          ),
          OrbitIconButton(
            tooltip: '删除规则',
            icon: Icon(LucideIcons.trash2, size: 15, color: t.error),
            onPressed: onDelete,
          ),
        ],
      ),
    );
  }
}

class _PresetRuleRow extends StatelessWidget {
  const _PresetRuleRow({
    required this.preset,
    required this.enabled,
    required this.action,
    required this.onToggle,
    required this.onActionChanged,
  });

  final MobilePresetRuleDefinition preset;
  final bool enabled;
  final MobileRuleAction action;
  final ValueChanged<bool> onToggle;
  final ValueChanged<MobileRuleAction> onActionChanged;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      preset.name,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: t.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      preset.description,
                      style: TextStyle(fontSize: 11.5, color: t.textSecondary),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              OrbitSwitch(
                value: enabled,
                semanticLabel: preset.name,
                onChanged: onToggle,
              ),
            ],
          ),
          if (enabled) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: OrbitSegmentedControl<MobileRuleAction>(
                value: action,
                onChanged: onActionChanged,
                options: const [
                  OrbitSegmentOption(
                    value: MobileRuleAction.direct,
                    label: '直连',
                  ),
                  OrbitSegmentOption(
                    value: MobileRuleAction.proxy,
                    label: '代理',
                  ),
                  OrbitSegmentOption(
                    value: MobileRuleAction.block,
                    label: '拦截',
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}
