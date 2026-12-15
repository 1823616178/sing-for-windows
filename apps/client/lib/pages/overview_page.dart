import 'package:flutter/material.dart';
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
                  label: '重新检查',
                  compact: true,
                  style: OrbitButtonStyle.primary,
                  onPressed: controller.recheckRecovery,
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
        ] else if (uiState.reconnectPending) ...[
          OrbitBanner(
            tone: OrbitBannerTone.warning,
            message: '内核异常退出，网络已清理。5 秒后将尝试重新连接一次。',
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
          OrbitButton(
            label: '查看已保存的配置',
            onPressed: () => controller.setPage(NavPage.profiles),
          ),
          const SizedBox(height: 14),
        ] else if (profile == null) ...[
          OrbitBox(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('还没有配置', style: OrbitFonts.heading(context, size: 15)),
                const SizedBox(height: 6),
                Text(
                  '登录 SBM 获取已分配的节点，或导入本地文件和订阅链接。',
                  style: TextStyle(fontSize: 13, color: t.textSecondary),
                ),
                const SizedBox(height: 14),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OrbitButton(
                      label: '登录 SBM 获取配置',
                      icon: LucideIcons.userRound,
                      style: OrbitButtonStyle.primary,
                      onPressed: () =>
                          showPortalImportFlow(context, controller),
                    ),
                    OrbitButton(
                      label: '添加配置',
                      icon: LucideIcons.plus,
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

        if (profile != null || snap.portalProfile == null) ...[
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
                  connected ? '本机隧道已就绪 · ${snap.reachability.label}' : '未建立隧道',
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
  final VoidCallback onTapNode;
  final VoidCallback onTapDetail;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final connected = snap.phase.isConnectedOrDegraded;
    final cells = [
      _PropCell(
        icon: LucideIcons.server,
        label: connected ? '当前节点' : '首选节点',
        value: snap.displayNodeName,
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
        label: '路由规则',
        value: '${profile.routeRuleCount} 条规则',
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
    this.onTap,
  });

  final IconData icon;
  final String label;
  final String value;
  final bool monoValue;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final content = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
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
    return InkWell(onTap: onTap, hoverColor: t.surface2, child: content);
  }
}

class LogRowWidget extends StatelessWidget {
  const LogRowWidget({super.key, required this.entry, required this.narrow});

  final LogEntry entry;
  final bool narrow;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final levelColor = switch (entry.level) {
      LogLevel.info => t.accentSecondary,
      LogLevel.warn => t.warning,
      LogLevel.error => t.error,
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: narrow ? 58 : 70,
            child: Text(
              entry.formattedTime,
              style: OrbitFonts.mono(
                context,
                size: narrow ? 11 : 12,
                color: t.textMuted,
              ),
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: narrow ? 42 : 48,
            child: Text(
              entry.level.code,
              style: OrbitFonts.mono(
                context,
                size: narrow ? 11 : 12,
                weight: FontWeight.w600,
                color: levelColor,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              entry.message,
              style: TextStyle(
                fontSize: narrow ? 12 : 12.5,
                color: t.textSecondary,
                height: 1.5,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
