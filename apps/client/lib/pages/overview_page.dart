import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../theme/orbit_theme.dart';
import '../widgets/app_routing_dialog.dart';
import '../widgets/import_dialogs.dart';
import '../widgets/orbit_ui.dart';
import '../widgets/portal_panel.dart';
import '../widgets/traffic_chart.dart';
import 'connections_page.dart';
import 'mobile_diversion_page.dart';
import 'per_app_proxy_page.dart';
import 'traffic_stats_page.dart';

class OverviewPage extends StatelessWidget {
  const OverviewPage({
    super.key,
    this.onProxyTap,
    required this.uiState,
    required this.controller,
    required this.narrow,
  });

  final ClientUiState uiState;
  final VoidCallback? onProxyTap;
  final ClientController controller;
  final bool narrow;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final snap = uiState.snapshot;
    final profile = snap.activeProfile;
    final connected = snap.phase == ConnectionPhase.connected;
    final healthyTraffic = connected && snap.controlApiHealthy;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!snap.capabilities.supportsTun &&
            !snap.capabilities.supportsLocalProxy) ...[
          const OrbitBanner(
            tone: OrbitBannerTone.notice,
            title: '移动端界面预览',
            message: '当前平台已完成界面适配。代理核心和系统 VPN 服务尚未接入，暂不能建立代理连接。',
          ),
          const SizedBox(height: 14),
        ],
        // Banners for special states (01-product.md & 04-ui.md)
        if (uiState.coreProgress != null) ...[
          OrbitBanner(
            tone: OrbitBannerTone.notice,
            message: uiState.coreProgress!.label,
          ),
          const SizedBox(height: 14),
        ],
        if (uiState.ruleStageProgress != null) ...[
          OrbitBanner(
            tone: OrbitBannerTone.notice,
            message: uiState.ruleStageProgress!.label,
          ),
          const SizedBox(height: 14),
        ],
        if (snap.phase == ConnectionPhase.recoveryPending) ...[
          OrbitBanner(
            tone: OrbitBannerTone.warning,
            title: '网络设置待恢复',
            message: '上次异常退出后，代理或虚拟网卡设置可能未还原，请点击检查并修复。',
            trailing: Wrap(
              spacing: 8,
              children: [
                OrbitButton(
                  label: '查看详情',
                  compact: true,
                  onPressed: () => showRecoveryDialog(
                    context,
                    controller,
                    snap.recoveryItems,
                  ),
                ),
                OrbitButton(
                  label: needsTunRecovery(snap.recoveryItems)
                      ? '检查网络残留'
                      : '重新检查',
                  compact: true,
                  style: OrbitButtonStyle.primary,
                  onPressed: () => requestRecoveryCheck(context, controller),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
        ] else if (snap.phase == ConnectionPhase.controlApiLost) ...[
          OrbitBanner(
            tone: OrbitBannerTone.warning,
            title: '连接状态异常',
            message: '暂时无法刷新网速和切换节点，请点击「重新同步」或直接「断开连接」。',
            trailing: OrbitButton(
              label: '重新同步',
              compact: true,
              style: OrbitButtonStyle.primary,
              onPressed: controller.resyncSession,
            ),
          ),
          const SizedBox(height: 14),
        ] else if (snap.hasPendingConfig) ...[
          OrbitBanner(
            tone: OrbitBannerTone.notice,
            title: snap.runningProfile == null
                ? '代理设置已修改，重连后生效'
                : '当前使用第 ${snap.runningProfile!.revision} 版，已保存第 ${snap.savedProfile?.revision} 版',
            message: snap.needsTunConsent
                ? '点击重连会短暂断网，Windows 会弹出管理员授权确认；确认前原连接保持不变。'
                : '${controller.configApplyNotice}，重连期间会短暂断网几秒。',
            trailing: OrbitButton(
              label: snap.needsTunConsent ? '授权并重连' : '立即重连',
              compact: true,
              onPressed: () => controller.applyPendingConfig(),
            ),
          ),
          const SizedBox(height: 14),
        ] else if (uiState.reconnectPending) ...[
          OrbitBanner(
            tone: OrbitBannerTone.warning,
            message: snap.effectiveProxyMode == ProxyMode.tun
                ? (snap.capabilities.tunServiceInstalled
                      ? '代理意外断开，网络已还原。${uiState.reconnectSeconds} 秒后将自动尝试重连一次。'
                      : '代理意外断开，${uiState.reconnectSeconds} 秒后将弹出管理员授权提示以便重连。')
                : '代理意外断开，网络已还原。${uiState.reconnectSeconds} 秒后将自动尝试重连一次。',
            trailing: OrbitButton(
              label: '取消重连',
              compact: true,
              onPressed: controller.cancelReconnect,
            ),
          ),
          const SizedBox(height: 14),
        ] else if (snap.lastError != null &&
            (snap.phase == ConnectionPhase.failed ||
                snap.phase == ConnectionPhase.disconnected)) ...[
          OrbitBanner(
            tone: OrbitBannerTone.warning,
            message: snap.lastError!.userMessage,
            trailing: OrbitButton(
              label: '查看日志',
              compact: true,
              style: OrbitButtonStyle.link,
              onPressed: () => controller.setPage(NavPage.logs),
            ),
          ),
          const SizedBox(height: 14),
        ],

        if (!snap.core.verified && snap.capabilities.canInstallCore) ...[
          OrbitBanner(
            tone: OrbitBannerTone.warning,
            title: '尚未安装代理核心（sing-box）',
            message: snap.core.bundled
                ? '安装包已内置代理核心 v${snap.core.targetVersion}，前往设置页即可离线一键恢复，无需联网下载。'
                : '连接前需先安装代理核心 v${snap.core.targetVersion}；安装前你仍可先登录账号或导入配置。',
            trailing: OrbitButton(
              label: snap.core.bundled ? '前往设置恢复' : '前往设置安装',
              compact: true,
              style: OrbitButtonStyle.primary,
              onPressed: () => controller.setPage(NavPage.settings),
            ),
          ),
          const SizedBox(height: 14),
        ],

        if (profile == null && snap.portalProfile != null) ...[
          OrbitBox(
            padding: const EdgeInsets.all(16),
            borderColor: t.accentPrimaryRing,
            child: Row(
              children: [
                const OrbitIconTile(icon: LucideIcons.fileCheck, lit: true),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '配置已保存，但还未设为当前使用',
                        style: OrbitFonts.heading(context, size: 14),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        snap.core.verified
                            ? '请前往配置管理启用已保存的账号配置，之后即可连接。'
                            : '请先到设置页一键安装代理核心，再启用配置即可连接。',
                        style: TextStyle(fontSize: 12, color: t.textSecondary),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                OrbitButton(
                  label: '查看已保存的配置',
                  compact: true,
                  style: OrbitButtonStyle.primary,
                  onPressed: () => controller.setPage(NavPage.profiles),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
        ] else if (profile == null) ...[
          OrbitBox(
            padding: const EdgeInsets.all(20),
            borderColor: t.accentPrimaryRing,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const OrbitIconTile(icon: LucideIcons.fileText, lit: true),
                    const SizedBox(width: 10),
                    Text(
                      snap.profiles.isEmpty ? '还没有配置' : '尚未选择要使用的配置',
                      style: OrbitFonts.heading(context, size: 15),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  snap.profiles.isEmpty
                      ? '登录账号后将自动拉取并保存订阅配置。'
                      : '本机已保存 ${snap.profiles.length} 份配置，请选择一份设为当前使用。',
                  style: TextStyle(fontSize: 13, color: t.textSecondary),
                ),
                const SizedBox(height: 14),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    if (snap.profiles.isNotEmpty)
                      OrbitButton(
                        label: '前往配置管理',
                        icon: LucideIcons.fileText,
                        style: OrbitButtonStyle.primary,
                        onPressed: () => controller.setPage(NavPage.profiles),
                      )
                    else
                      OrbitButton(
                        label: '登录账号获取配置',
                        icon: LucideIcons.userRound,
                        style: OrbitButtonStyle.primary,
                        onPressed: () =>
                            showPortalImportFlow(context, controller),
                      ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
        ] else ...[
          if (snap.capabilities.supportsLocalProxy &&
              snap.capabilities.canInstallCore) ...[
            _ProxyModeCard(
              onProxyTap: onProxyTap,
              snap: snap,
              profile: profile,
              controller: controller,
              narrow: narrow,
            ),
            const SizedBox(height: 14),
          ] else if (snap.capabilities.supportsTun &&
              !snap.capabilities.supportsLocalProxy) ...[
            _MobileControlCard(
              snap: snap,
              controller: controller,
              narrow: narrow,
            ),
            const SizedBox(height: 14),
          ],
          // 4-cell properties strip (2x2 on narrow)
          _PropertiesCard(
            snap: snap,
            profile: profile,
            narrow: narrow,
            onTapNode: () => controller.setPage(NavPage.nodes),
            onTapDetail: () => showProfileDetailDialog(context, profile),
          ),
          const SizedBox(height: 14),
        ],

        if (profile != null) ...[
          // 60s traffic chart
          Consumer(
            builder: (context, ref, _) {
              final isMobileTun =
                  snap.capabilities.supportsTun &&
                  !snap.capabilities.supportsLocalProxy;
              final data = ref.watch(
                clientControllerProvider.select(
                  (s) => (
                    s.snapshot.downloadBps,
                    s.snapshot.uploadBps,
                    s.snapshot.trafficHistory,
                    s.snapshot.downlinkTotal,
                    s.snapshot.uplinkTotal,
                    s.snapshot.proxyDownlinkTotal,
                    s.snapshot.proxyUplinkTotal,
                    s.snapshot.connectionsIn,
                    s.snapshot.connectionsOut,
                    s.snapshot.memoryBytes,
                    s.snapshot.goroutines,
                  ),
                ),
              );
              return TrafficPanel(
                connectedAndHealthy: healthyTraffic,
                downloadBps: data.$1,
                uploadBps: data.$2,
                history: data.$3,
                narrow: narrow,
                downlinkTotal: isMobileTun ? data.$4 : null,
                uplinkTotal: isMobileTun ? data.$5 : null,
                proxyDownlinkTotal: isMobileTun ? data.$6 : null,
                proxyUplinkTotal: isMobileTun ? data.$7 : null,
                connectionsIn: isMobileTun ? data.$8 : null,
                connectionsOut: isMobileTun ? data.$9 : null,
                memoryBytes: isMobileTun ? data.$10 : null,
                goroutines: isMobileTun ? data.$11 : null,
                onOpenConnections: isMobileTun
                    ? () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) =>
                              ConnectionsPage(controller: controller),
                        ),
                      )
                    : null,
                onOpenStats: isMobileTun
                    ? () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) =>
                              TrafficStatsPage(controller: controller),
                        ),
                      )
                    : null,
              );
            },
          ),
          const SizedBox(height: 14),
        ],
        if (snap.portalProfile case final sbm?) ...[
          PortalPanel(profile: sbm, showNodes: false),
          const SizedBox(height: 14),
        ],
        // Recent 4 events
        OrbitBox(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  border: Border(bottom: BorderSide(color: t.borderSubtle)),
                ),
                child: Row(
                  children: [
                    Icon(
                      LucideIcons.terminal,
                      size: 16,
                      color: t.accentPrimary,
                    ),
                    const SizedBox(width: 8),
                    Text('最近事件', style: OrbitFonts.heading(context, size: 15)),
                    const Spacer(),
                    OrbitButton(
                      label: '全部日志 ›',
                      style: OrbitButtonStyle.link,
                      compact: true,
                      onPressed: () => controller.setPage(NavPage.logs),
                    ),
                  ],
                ),
              ),
              Consumer(
                builder: (context, ref, _) {
                  final logs = ref.watch(
                    clientControllerProvider.select((s) => s.snapshot.logs),
                  );
                  return Container(
                    color: t.appBg,
                    padding: EdgeInsets.symmetric(
                      horizontal: narrow ? 12 : 16,
                      vertical: 8,
                    ),
                    child: logs.isEmpty
                        ? Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Text(
                              '暂无运行事件',
                              style: TextStyle(
                                fontSize: 12,
                                color: t.textMuted,
                              ),
                            ),
                          )
                        : Column(
                            children: [
                              for (int i = 0; i < logs.take(4).length; i++) ...[
                                if (i > 0)
                                  Divider(
                                    height: 1,
                                    thickness: 1,
                                    color: t.borderSubtle,
                                  ),
                                LogRowWidget(entry: logs[i], narrow: narrow),
                              ],
                            ],
                          ),
                  );
                },
              ),
            ],
          ),
        ),
        if (narrow) ...[
          const SizedBox(height: 10),
          Row(
            children: [
              Icon(LucideIcons.shieldCheck, size: 14, color: t.textSecondary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  connected
                      ? (snap.effectiveProxyMode == ProxyMode.localProxy
                            ? '本地代理已连接 (:${snap.effectiveLocalProxyPort}) · ${snap.reachability.label}'
                            : 'VPN 隧道已连接（${snap.effectiveRoutingMode.shortLabel}）· ${snap.outletIp != null ? OutletIpInfo(ip: snap.outletIp!, countryCode: snap.outletCountryCode).displayLabel : snap.reachability.label}')
                      : '未连接',
                  style: TextStyle(fontSize: 12, color: t.textSecondary),
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

class _MobileControlCard extends StatelessWidget {
  const _MobileControlCard({
    required this.snap,
    required this.controller,
    required this.narrow,
  });

  final AppSnapshot snap;
  final ClientController controller;
  final bool narrow;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final routing = snap.effectiveRoutingMode;
    final connected = snap.phase == ConnectionPhase.connected;
    final busy =
        snap.phase.isBusyStarting ||
        snap.phase == ConnectionPhase.disconnecting;
    final mobile = snap.preferences.mobile;
    final perAppCount = mobile.perApp.packages.length;
    final perAppLabel = mobile.perApp.mode == PerAppMode.off
        ? '分应用：全部'
        : '分应用：${mobile.perApp.mode.shortLabel}($perAppCount)';
    final diversionCount =
        mobile.enabledPresets.length + mobile.enabledCustomRuleCount;
    final outlet = snap.outletIp != null
        ? OutletIpInfo(ip: snap.outletIp!, countryCode: snap.outletCountryCode)
        : null;

    return OrbitBox(
      padding: EdgeInsets.symmetric(horizontal: narrow ? 12 : 14, vertical: 10),
      borderColor: connected ? t.accentPrimaryRing : t.border,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          OrbitSegmentedControl<LocalProxyRoutingMode>(
            value: routing,
            expand: true,
            enabled: !busy && snap.phase != ConnectionPhase.controlApiLost,
            onChanged: (next) {
              if (next != routing) {
                return controller.setRoutingMode(next);
              }
            },
            options: const [
              OrbitSegmentOption(
                value: LocalProxyRoutingMode.rule,
                label: '规则模式',
                icon: LucideIcons.gitFork,
              ),
              OrbitSegmentOption(
                value: LocalProxyRoutingMode.global,
                label: '全局模式',
                icon: LucideIcons.earth,
              ),
              OrbitSegmentOption(
                value: LocalProxyRoutingMode.direct,
                label: '直连模式',
                icon: LucideIcons.arrowRight,
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              OrbitInkWell(
                borderRadius: BorderRadius.circular(4),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => PerAppProxyPage(controller: controller),
                  ),
                ),
                child: OrbitTag(
                  icon: LucideIcons.smartphone,
                  label: perAppLabel,
                  muted: !mobile.perApp.active,
                ),
              ),
              OrbitInkWell(
                borderRadius: BorderRadius.circular(4),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => MobileDiversionPage(controller: controller),
                  ),
                ),
                child: OrbitTag(
                  icon: LucideIcons.shieldCheck,
                  label:
                      '白名单 ${mobile.totalWhitelistCount} · 分流 $diversionCount',
                  muted: mobile.totalWhitelistCount == 0 && diversionCount == 0,
                ),
              ),
              GestureDetector(
                onLongPress: connected
                    ? () => controller.resetNetworkConnections()
                    : null,
                child: OrbitInkWell(
                  borderRadius: BorderRadius.circular(4),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => ConnectionsPage(controller: controller),
                    ),
                  ),
                  child: OrbitTag(
                    icon: LucideIcons.activity,
                    label: '${snap.connectionsIn ?? 0} 连接',
                    muted: !connected,
                  ),
                ),
              ),
              OrbitInkWell(
                borderRadius: BorderRadius.circular(4),
                onTap: () => controller.refreshOutletIp(),
                child: OrbitTag(
                  icon: LucideIcons.globe,
                  label: outlet != null ? outlet.displayLabel : '检测出口 IP',
                  muted: outlet == null,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ProxyModeCard extends StatelessWidget {
  const _ProxyModeCard({
    this.onProxyTap,
    required this.snap,
    required this.profile,
    required this.controller,
    required this.narrow,
  });

  final AppSnapshot snap;
  final ProfileSummary profile;
  final ClientController controller;
  final bool narrow;
  final VoidCallback? onProxyTap;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final mode = snap.effectiveProxyMode;
    final routing = snap.effectiveRoutingMode;
    final port = snap.effectiveLocalProxyPort;
    final connected = snap.phase == ConnectionPhase.connected;
    final busy =
        snap.phase.isBusyStarting ||
        snap.phase == ConnectionPhase.disconnecting;
    final sysProxyOn = connected
        ? snap.systemProxyActive
        : snap.preferences.autoSetSystemProxy;

    return OrbitBox(
      padding: EdgeInsets.symmetric(horizontal: narrow ? 12 : 14, vertical: 8),
      borderColor: connected ? t.accentPrimaryRing : t.border,
      child: Wrap(
        spacing: 10,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        alignment: WrapAlignment.spaceBetween,
        children: [
          Wrap(
            spacing: 10,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              OrbitSegmentedControl<ProxyMode>(
                value: mode,
                enabled: !busy,
                onChanged: (next) {
                  onProxyTap?.call();
                  return confirmSwitchProxyMode(context, controller, next);
                },
                options: const [
                  OrbitSegmentOption(
                    value: ProxyMode.localProxy,
                    label: '本地代理',
                    icon: LucideIcons.globe,
                  ),
                  OrbitSegmentOption(
                    value: ProxyMode.tun,
                    label: '全局网卡（TUN）',
                    icon: LucideIcons.shield,
                  ),
                ],
              ),
              if (mode == ProxyMode.localProxy) ...[
                OrbitSegmentedControl<LocalProxyRoutingMode>(
                  value: routing,
                  enabled:
                      !busy && snap.phase != ConnectionPhase.controlApiLost,
                  onChanged: (next) {
                    if (next != routing) {
                      return controller.setRoutingMode(next);
                    }
                  },
                  options: const [
                    OrbitSegmentOption(
                      value: LocalProxyRoutingMode.rule,
                      label: '规则模式',
                      icon: LucideIcons.gitFork,
                    ),
                    OrbitSegmentOption(
                      value: LocalProxyRoutingMode.global,
                      label: '全局模式',
                      icon: LucideIcons.earth,
                    ),
                    OrbitSegmentOption(
                      value: LocalProxyRoutingMode.direct,
                      label: '直连模式',
                      icon: LucideIcons.arrowRight,
                    ),
                  ],
                ),
                Tooltip(
                  message: '点击复制代理地址 http://127.0.0.1:$port',
                  child: OrbitInkWell(
                    mouseCursor: SystemMouseCursors.click,
                    borderRadius: BorderRadius.circular(4),
                    onTap: () async {
                      final addr = 'http://127.0.0.1:$port';
                      await Clipboard.setData(ClipboardData(text: addr));
                      controller.showToast('已复制代理地址 $addr');
                    },
                    child: OrbitTag(
                      icon: LucideIcons.copy,
                      label: '127.0.0.1:$port',
                      muted: !connected,
                    ),
                  ),
                ),
              ] else ...[
                OrbitTag(
                  icon: LucideIcons.cpu,
                  label: '虚拟网卡 ${profile.tunInterfaceName ?? "ChengliuTun"}',
                  muted: !connected,
                ),
                OrbitTag(
                  label: profile.autoRoute ? '自动接管流量' : '手动路由',
                  muted: true,
                ),
                OrbitTag(
                  label: profile.strictRoute ? '严格防泄漏开' : '严格防泄漏关',
                  warning: !profile.strictRoute,
                  muted: profile.strictRoute,
                ),
                if (snap.capabilities.tunServiceInstalled)
                  OrbitTag(
                    icon: LucideIcons.shieldCheck,
                    label: '已免弹窗授权',
                    muted: !connected,
                  ),
              ],
              Tooltip(
                message: '按软件进程名或完整路径配置直连、代理或拦截',
                child: OrbitInkWell(
                  mouseCursor: SystemMouseCursors.click,
                  borderRadius: BorderRadius.circular(4),
                  onTap: () => showAppRoutingDialog(
                    context,
                    initial: snap.preferences.appRouting,
                    currentProxyMode: mode,
                    loadApps: controller.listWindowsApps,
                    onSave: controller.setAppRouting,
                  ),
                  child: OrbitTag(
                    icon: LucideIcons.layers,
                    label: snap.preferences.appRouting.rules.isEmpty
                        ? '区分软件代理'
                        : '分软件 ${snap.preferences.appRouting.rules.length} · ${snap.preferences.appRouting.fallbackLabel}',
                    muted: snap.preferences.appRouting.rules.isEmpty,
                  ),
                ),
              ),
            ],
          ),
          if (mode == ProxyMode.localProxy)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  connected ? (sysProxyOn ? '系统代理已开启' : '系统代理已关闭') : '自动系统代理',
                  style: TextStyle(
                    fontSize: 12,
                    color: connected && sysProxyOn
                        ? t.accentSecondary
                        : t.textSecondary,
                  ),
                ),
                const SizedBox(width: 8),
                OrbitSwitch(
                  value: sysProxyOn,
                  semanticLabel: 'Windows 系统代理',
                  onChanged:
                      (busy || snap.phase == ConnectionPhase.controlApiLost)
                      ? null
                      : (enabled) {
                          if (enabled) onProxyTap?.call();
                          return controller.setSystemProxy(enabled);
                        },
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _PropertiesCard extends StatelessWidget {
  const _PropertiesCard({
    required this.snap,
    required this.profile,
    required this.narrow,
    required this.onTapNode,
    required this.onTapDetail,
  });

  final AppSnapshot snap;
  final ProfileSummary profile;
  final bool narrow;
  final OrbitCallback onTapNode;
  final OrbitCallback onTapDetail;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final connected = snap.phase.isConnectedOrDegraded;
    final cells = [
      _PropCell(
        icon: LucideIcons.server,
        label: connected ? '当前节点' : '首选节点',
        value: snap.displayNodeName,
        liveDotColor: snap.phase == ConnectionPhase.connected
            ? t.accentSecondary
            : null,
        onTap: onTapNode,
      ),
      Consumer(
        builder: (context, ref, _) => _PropCell(
          icon: LucideIcons.clock,
          label: '连接时长',
          value: ref.watch(
            clientControllerProvider.select((s) => s.snapshot.formattedElapsed),
          ),
          monoValue: true,
        ),
      ),
      _PropCell(
        icon: LucideIcons.route,
        label: snap.effectiveProxyMode == ProxyMode.localProxy
            ? '分流策略'
            : '路由规则',
        value: snap.effectiveProxyMode == ProxyMode.localProxy
            ? switch (snap.effectiveRoutingMode) {
                LocalProxyRoutingMode.global => '全局代理',
                LocalProxyRoutingMode.direct => '直连代理',
                LocalProxyRoutingMode.rule =>
                  '规则 · ${profile.routeRuleCount} 条',
              }
            : '${profile.routeRuleCount} 条规则',
        onTap: onTapDetail,
      ),
      _PropCell(
        icon: LucideIcons.globe,
        label: 'DNS 服务',
        value: '${profile.dnsServerCount} 个解析器',
        onTap: onTapDetail,
      ),
    ];

    if (narrow) {
      return OrbitBox(
        child: Column(
          children: [
            IntrinsicHeight(
              child: Row(
                children: [
                  Expanded(child: cells[0]),
                  VerticalDivider(
                    width: 1,
                    thickness: 1,
                    indent: 12,
                    endIndent: 12,
                    color: t.border,
                  ),
                  Expanded(child: cells[1]),
                ],
              ),
            ),
            Divider(height: 1, thickness: 1, color: t.borderSubtle),
            IntrinsicHeight(
              child: Row(
                children: [
                  Expanded(child: cells[2]),
                  VerticalDivider(
                    width: 1,
                    thickness: 1,
                    indent: 12,
                    endIndent: 12,
                    color: t.border,
                  ),
                  Expanded(child: cells[3]),
                ],
              ),
            ),
          ],
        ),
      );
    }

    return OrbitBox(
      child: IntrinsicHeight(
        child: Row(
          children: [
            Expanded(flex: 5, child: cells[0]),
            VerticalDivider(
              width: 1,
              thickness: 1,
              indent: 16,
              endIndent: 16,
              color: t.border,
            ),
            Expanded(flex: 4, child: cells[1]),
            VerticalDivider(
              width: 1,
              thickness: 1,
              indent: 16,
              endIndent: 16,
              color: t.border,
            ),
            Expanded(flex: 4, child: cells[2]),
            VerticalDivider(
              width: 1,
              thickness: 1,
              indent: 16,
              endIndent: 16,
              color: t.border,
            ),
            Expanded(flex: 4, child: cells[3]),
          ],
        ),
      ),
    );
  }
}

class _PropCell extends StatelessWidget {
  const _PropCell({
    required this.icon,
    required this.label,
    required this.value,
    this.monoValue = false,
    this.liveDotColor,
    this.onTap,
  });

  final IconData icon;
  final String label;
  final String value;
  final bool monoValue;
  final Color? liveDotColor;
  final OrbitCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final content = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Row(
            children: [
              Icon(icon, size: 14, color: t.textMuted),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: t.textSecondary),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              if (liveDotColor != null) ...[
                OrbitStatusDot(color: liveDotColor!, size: 6.5, glow: true),
                const SizedBox(width: 7),
              ],
              Flexible(
                child: Text(
                  value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: monoValue
                      ? OrbitFonts.mono(
                          context,
                          size: 15,
                          weight: FontWeight.w600,
                          letterSpacing: 0.4,
                        )
                      : TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: t.textPrimary,
                        ),
                ),
              ),
              if (onTap != null) ...[
                const SizedBox(width: 4),
                Icon(
                  LucideIcons.chevronRight,
                  size: 14,
                  color: t.accentPrimary,
                ),
              ],
            ],
          ),
        ],
      ),
    );

    if (onTap == null) return content;
    return OrbitInkWell(
      onTap: onTap,
      mouseCursor: SystemMouseCursors.click,
      hoverColor: t.surface2,
      child: content,
    );
  }
}

class LogRowWidget extends StatefulWidget {
  const LogRowWidget({
    super.key,
    required this.entry,
    required this.narrow,
    this.onCopied,
  });

  final LogEntry entry;
  final bool narrow;
  final OrbitCallback? onCopied;

  @override
  State<LogRowWidget> createState() => _LogRowWidgetState();
}

class _LogRowWidgetState extends State<LogRowWidget> {
  bool _hovered = false;

  Future<void> _copy(LogEntry entry) async {
    try {
      await Clipboard.setData(ClipboardData(text: entry.details));
      if (mounted) widget.onCopied?.call();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('复制失败，请检查剪贴板后重试')));
      }
    }
  }

  Future<void> _showDetails(LogEntry entry) async {
    final copy = await showOrbitModal<bool>(
      context: context,
      title: '错误详情',
      icon: LucideIcons.fileWarning,
      body: SelectableText(entry.details, style: const TextStyle(height: 1.65)),
      actions: [
        OrbitButton(label: '关闭', onPressed: () => Navigator.of(context).pop()),
        OrbitButton(
          label: '复制详情',
          icon: LucideIcons.copy,
          style: OrbitButtonStyle.primary,
          onPressed: () => Navigator.of(context).pop(true),
        ),
      ],
    );
    if (mounted && copy == true) await _copy(entry);
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final entry = widget.entry;
    final narrow = widget.narrow;
    final levelColor = switch (entry.level) {
      LogLevel.info => t.accentSecondary,
      LogLevel.warn => t.warning,
      LogLevel.error => t.error,
    };
    final accentRow = entry.level != LogLevel.info;
    final row = Container(
      decoration: BoxDecoration(
        color: _hovered && widget.onCopied != null
            ? t.surface1
            : (entry.level == LogLevel.error
                  ? t.error.withValues(alpha: 0.06)
                  : entry.level == LogLevel.warn
                  ? t.warning.withValues(alpha: 0.05)
                  : Colors.transparent),
        border: Border(
          left: BorderSide(
            color: accentRow ? levelColor : Colors.transparent,
            width: 2,
          ),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(8, 6, 4, 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: narrow ? 58 : 70,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (widget.onCopied != null && entry.level == LogLevel.error)
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      entry.formattedDate,
                      style: OrbitFonts.mono(
                        context,
                        size: 10.5,
                        color: t.textMuted,
                      ),
                    ),
                  ),
                Text(
                  entry.formattedTime,
                  style: OrbitFonts.mono(
                    context,
                    size: narrow ? 11 : 12,
                    color: t.textMuted,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Container(
            width: narrow ? 44 : 50,
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
            decoration: BoxDecoration(
              color: levelColor.withValues(alpha: 0.13),
              borderRadius: BorderRadius.circular(3),
            ),
            alignment: Alignment.center,
            child: Text(
              entry.level.code,
              style: OrbitFonts.mono(
                context,
                size: narrow ? 10.5 : 11,
                weight: FontWeight.w600,
                color: levelColor,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              widget.onCopied == null
                  ? entry.message.split('\n').first
                  : entry.message,
              style: TextStyle(
                fontSize: narrow ? 12 : 12.5,
                color: entry.level == LogLevel.error
                    ? t.textPrimary
                    : t.textSecondary,
                height: 1.5,
              ),
            ),
          ),
          if (entry.level == LogLevel.error && widget.onCopied != null) ...[
            const SizedBox(width: 4),
            OrbitButton(
              label: '详情',
              compact: true,
              style: OrbitButtonStyle.link,
              onPressed: () => _showDetails(entry),
            ),
          ] else if (widget.onCopied != null && _hovered) ...[
            const SizedBox(width: 6),
            Tooltip(
              message: '复制此条日志',
              child: OrbitInkWell(
                mouseCursor: SystemMouseCursors.click,
                borderRadius: BorderRadius.circular(4),
                onTap: () => _copy(entry),
                child: Padding(
                  padding: const EdgeInsets.all(3),
                  child: Icon(
                    LucideIcons.copy,
                    size: 13,
                    color: t.accentPrimary,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );

    if (widget.onCopied == null) return row;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: row,
    );
  }
}
