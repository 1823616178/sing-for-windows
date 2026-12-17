import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../theme/orbit_theme.dart';
import '../widgets/import_dialogs.dart';
import '../widgets/orbit_ui.dart';
import '../widgets/portal_panel.dart';
import '../widgets/traffic_chart.dart';

class OverviewPage extends StatelessWidget {
  const OverviewPage({
    super.key,
    required this.uiState,
    required this.controller,
    required this.narrow,
  });

  final ClientUiState uiState;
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
            title: '恢复待确认',
            message: '检测到网络设置变化，请核对受影响的网卡。',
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
                      ? '检查 TUN 残留…'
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
            title: '控制接口失联',
            message: '已暂停显示速率和节点切换，可重新同步或经助手安全断开。',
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
                ? '本地代理设置待应用'
                : '正在使用 v${snap.runningProfile!.revision}，已保存 v${snap.savedProfile?.revision}',
            message: snap.needsTunConsent
                ? '重连会短暂断网，Windows 可能要求管理员授权。确认前保留当前连接。'
                : '${controller.configApplyNotice}。重连会短暂中断网络。',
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
                      ? '内核异常退出，网络已清理。${uiState.reconnectSeconds} 秒后将通过按需 TUN 服务尝试重新连接一次。'
                      : '内核异常退出，${uiState.reconnectSeconds} 秒后将提示确认 TUN 重连，需要管理员权限。')
                : '内核异常退出，网络已清理。${uiState.reconnectSeconds} 秒后将尝试重新连接一次。',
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
            title: '尚未准备 sing-box 内核',
            message:
                '首版使用官方校验版 v${snap.core.targetVersion} (${snap.core.targetArch})。准备内核前仍可预览和导入配置。',
            trailing: OrbitButton(
              label: '前往设置安装',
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
                        '配置已保存，尚未设为当前活动配置',
                        style: OrbitFonts.heading(context, size: 14),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        snap.core.verified
                            ? '请前往配置管理启用已保存的 SBM 配置，随后即可建立连接。'
                            : '请先在设置安装官方内核，再前往配置管理完成检查并启用。',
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
                      snap.profiles.isEmpty ? '还没有配置' : '尚未选用活动配置',
                      style: OrbitFonts.heading(context, size: 15),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  snap.profiles.isEmpty
                      ? '登录 SBM 获取已分配的节点，或导入本地文件和订阅链接。'
                      : '本地已保存 ${snap.profiles.length} 份配置，请选择一份设为当前配置或导入新配置。',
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
                        label: '登录 SBM 获取配置',
                        icon: LucideIcons.userRound,
                        style: OrbitButtonStyle.primary,
                        onPressed: () =>
                            showPortalImportFlow(context, controller),
                      ),
                    OrbitButton(
                      label: '添加配置',
                      icon: LucideIcons.fileCode,
                      onPressed: () =>
                          showImportConfigFlow(context, controller),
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
              snap: snap,
              profile: profile,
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
              final data = ref.watch(
                clientControllerProvider.select(
                  (s) => (
                    s.snapshot.downloadBps,
                    s.snapshot.uploadBps,
                    s.snapshot.trafficHistory,
                  ),
                ),
              );
              return TrafficPanel(
                connectedAndHealthy: healthyTraffic,
                downloadBps: data.$1,
                uploadBps: data.$2,
                history: data.$3,
                narrow: narrow,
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
                            ? '本地代理已就绪 (:${snap.effectiveLocalProxyPort}) · ${snap.reachability.label}'
                            : '本机隧道已就绪 · ${snap.reachability.label}')
                      : '未建立连接',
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

class _ProxyModeCard extends StatelessWidget {
  const _ProxyModeCard({
    required this.snap,
    required this.profile,
    required this.controller,
    required this.narrow,
  });

  final AppSnapshot snap;
  final ProfileSummary profile;
  final ClientController controller;
  final bool narrow;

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
                onChanged: (next) =>
                    confirmSwitchProxyMode(context, controller, next),
                options: const [
                  OrbitSegmentOption(
                    value: ProxyMode.localProxy,
                    label: '本地代理',
                    icon: LucideIcons.globe,
                  ),
                  OrbitSegmentOption(
                    value: ProxyMode.tun,
                    label: 'TUN 虚拟网卡',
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
                  label: profile.autoRoute ? '自动路由' : '手动路由',
                  muted: true,
                ),
                OrbitTag(
                  label: profile.strictRoute ? '严格路由开' : '严格路由关',
                  warning: !profile.strictRoute,
                  muted: profile.strictRoute,
                ),
                if (snap.capabilities.tunServiceInstalled)
                  OrbitTag(
                    icon: LucideIcons.shieldCheck,
                    label: '按需服务免 UAC',
                    muted: !connected,
                  ),
              ],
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
                      : controller.setSystemProxy,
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
            ? (snap.effectiveRoutingMode == LocalProxyRoutingMode.global
                  ? '全局代理'
                  : '规则 · ${profile.routeRuleCount} 条')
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
