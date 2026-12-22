import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../bridge/android_vpn_bridge.dart';
import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../theme/orbit_theme.dart';
import '../widgets/app_routing_dialog.dart';
import '../widgets/dns_whitelist_dialog.dart';
import '../widgets/import_dialogs.dart';
import '../widgets/ip_routing_dialog.dart';
import '../widgets/orbit_ui.dart';
import '../widgets/update_dialog.dart';
import 'connections_page.dart';
import 'mobile_diversion_page.dart';
import 'per_app_proxy_page.dart';
import 'traffic_stats_page.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.uiState,
    required this.controller,
    this.onExitForUpdate,
  });

  final ClientUiState uiState;
  final ClientController controller;
  final Future<void> Function()? onExitForUpdate;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final snap = uiState.snapshot;
    final prefs = snap.preferences;
    final caps = snap.capabilities;
    final core = snap.core;

    return Align(
      alignment: Alignment.topLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 880),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _section(context, '外观'),
            OrbitBox(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: OrbitRowLine(
                title: '黑曜金高对比度',
                subtitle: '提高文字、边框与选中状态的对比度，实时生效不中断连接',
                trailing: OrbitSegmentedControl<bool>(
                  value: prefs.highContrast,
                  onChanged: (high) {
                    if (high != prefs.highContrast) {
                      return controller.toggleHighContrast();
                    }
                  },
                  options: const [
                    OrbitSegmentOption(
                      value: false,
                      label: '标准',
                      swatch: Color(0xFFD4AF63),
                    ),
                    OrbitSegmentOption(
                      value: true,
                      label: '高对比度',
                      swatch: Color(0xFFEAC87A),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),

            if (caps.supportsLocalProxy && caps.canInstallCore) ...[
              _section(context, '代理与网络'),
              OrbitBox(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                child: Column(
                  children: [
                    OrbitRowLine(
                      title: '代理方式',
                      subtitle: snap.effectiveProxyMode == ProxyMode.localProxy
                          ? '本地代理（推荐）：自动接管浏览器和常用软件，无需管理员权限'
                          : (caps.tunServiceInstalled
                                ? '全局网卡（TUN）：接管整台电脑所有软件流量（含游戏和命令行），已安装后台服务，开启免弹窗授权'
                                : '全局网卡（TUN）：接管整台电脑所有软件流量（含游戏和命令行），开启时需要点一下管理员授权'),
                      trailing: OrbitSegmentedControl<ProxyMode>(
                        value: snap.effectiveProxyMode,
                        enabled:
                            !snap.phase.isBusyStarting &&
                            snap.phase != ConnectionPhase.disconnecting,
                        onChanged: (mode) =>
                            confirmSwitchProxyMode(context, controller, mode),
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
                    ),
                    OrbitRowLine(
                      title: '本地代理分流方式',
                      subtitle: switch (snap.effectiveRoutingMode) {
                        LocalProxyRoutingMode.global =>
                          '全局模式：除局域网外，所有经本地代理的网络流量都走当前节点',
                        LocalProxyRoutingMode.direct =>
                          '直连模式：所有经本地代理的网络流量都直接连接目标',
                        LocalProxyRoutingMode.rule => '规则模式：按自定义 IP 规则和当前配置分流',
                      },
                      showTopBorder: true,
                      trailing: OrbitSegmentedControl<LocalProxyRoutingMode>(
                        value: snap.effectiveRoutingMode,
                        enabled:
                            !snap.phase.isBusyStarting &&
                            snap.phase != ConnectionPhase.disconnecting &&
                            snap.phase != ConnectionPhase.controlApiLost &&
                            !(snap.phase == ConnectionPhase.connected &&
                                snap.effectiveProxyMode == ProxyMode.tun),
                        onChanged: (mode) {
                          if (mode != snap.effectiveRoutingMode) {
                            return controller.setRoutingMode(mode);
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
                    ),
                    OrbitRowLine(
                      title: '个人直连白名单',
                      subtitle: snap.portalProfileId == null
                          ? '登录账号后可同步直连域名和 IP 网段'
                          : '域名使用直连 DNS，域名和 IP 规则随当前账号同步',
                      showTopBorder: true,
                      trailing: OrbitButton(
                        label: '管理白名单',
                        compact: true,
                        onPressed: snap.portalProfileId == null
                            ? null
                            : () => showDnsWhitelistDialog(
                                context,
                                snap.portalProfileId!,
                                controller,
                              ),
                      ),
                    ),
                    OrbitRowLine(
                      title: '自定义 IP 分流',
                      subtitle: prefs.ipRouting.rules.isEmpty
                          ? '按 IP 或网段选择直连或代理，适用于 TUN 和本地代理规则模式'
                          : '${prefs.ipRouting.rules.length} 条规则 · '
                                '${prefs.ipRouting.fallbackLabel} · 本机全部配置',
                      showTopBorder: true,
                      trailing: OrbitButton(
                        label: '管理规则',
                        compact: true,
                        onPressed: () => showIpRoutingDialog(
                          context,
                          prefs.ipRouting,
                          controller.setIpRouting,
                        ),
                      ),
                    ),
                    OrbitRowLine(
                      title: '区分软件代理（按进程分流）',
                      subtitle: prefs.appRouting.rules.isEmpty
                          ? '按软件进程名或完整路径选择直连、代理或拦截（TUN 模式可覆盖游戏与命令行）'
                          : '${prefs.appRouting.summary} · 本机全部配置',
                      showTopBorder: true,
                      trailing: OrbitButton(
                        label: '管理软件',
                        icon: LucideIcons.layers,
                        compact: true,
                        onPressed: () => showAppRoutingDialog(
                          context,
                          initial: prefs.appRouting,
                          currentProxyMode: snap.effectiveProxyMode,
                          loadApps: controller.listWindowsApps,
                          onSave: controller.setAppRouting,
                        ),
                      ),
                    ),
                    OrbitRowLine(
                      title: '本地代理端口',
                      subtitle:
                          '仅本机 127.0.0.1 可用，一般保持默认 $defaultLocalProxyPort 即可；如提示端口被占用可改用 $minLocalProxyPort–$maxLocalProxyPort',
                      showTopBorder: true,
                      trailing: _LocalProxyPortEditor(
                        port: prefs.localProxyPort,
                        onApply: controller.setLocalProxyPort,
                      ),
                    ),
                    OrbitRowLine(
                      title: '自动开启 Windows 系统代理',
                      subtitle:
                          '使用本地代理连接时自动配置浏览器和系统代理，断开或退出时自动还原',
                      showTopBorder: true,
                      trailing: OrbitSwitch(
                        value:
                            snap.phase == ConnectionPhase.connected &&
                                snap.effectiveProxyMode == ProxyMode.localProxy
                            ? snap.systemProxyActive
                            : prefs.autoSetSystemProxy,
                        semanticLabel: '自动开启 Windows 系统代理',
                        onChanged:
                            (snap.phase.isBusyStarting ||
                                snap.phase == ConnectionPhase.disconnecting ||
                                snap.phase == ConnectionPhase.controlApiLost ||
                                (snap.phase == ConnectionPhase.connected &&
                                    snap.effectiveProxyMode == ProxyMode.tun))
                            ? null
                            : controller.setSystemProxy,
                      ),
                    ),
                    OrbitRowLine(
                      title: '局域网和本机地址直连',
                      subtitle:
                          '仅控制 Windows 系统代理绕过本机和局域网地址，不影响 TUN 分流',
                      showTopBorder: true,
                      trailing: OrbitSwitch(
                        value: prefs.bypassLocalAddresses,
                        semanticLabel: '局域网和本机地址直连',
                        onChanged: (_) =>
                            controller.toggleBypassLocalAddresses(),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
            ] else if (caps.supportsTun) ...[
              _section(context, '分流与规则'),
              OrbitBox(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                child: Column(
                  children: [
                    OrbitRowLine(
                      title: '代理分流模式',
                      subtitle: switch (snap.effectiveRoutingMode) {
                        LocalProxyRoutingMode.global =>
                          '全局模式：除私有网络与白名单外，全部流量走当前节点（实时切换不断连）',
                        LocalProxyRoutingMode.direct =>
                          '直连模式：全部流量直接连接目标，保留 VPN 隧道以便随时切回',
                        LocalProxyRoutingMode.rule =>
                          '规则模式：按本地白名单、自定义规则、分流预设和配置规则智能分流',
                      },
                      trailing: OrbitSegmentedControl<LocalProxyRoutingMode>(
                        value: snap.effectiveRoutingMode,
                        enabled:
                            !snap.phase.isBusyStarting &&
                            snap.phase != ConnectionPhase.disconnecting &&
                            snap.phase != ConnectionPhase.controlApiLost,
                        onChanged: (mode) {
                          if (mode != snap.effectiveRoutingMode) {
                            return controller.setRoutingMode(mode);
                          }
                        },
                        options: const [
                          OrbitSegmentOption(
                            value: LocalProxyRoutingMode.rule,
                            label: '规则',
                            icon: LucideIcons.gitFork,
                          ),
                          OrbitSegmentOption(
                            value: LocalProxyRoutingMode.global,
                            label: '全局',
                            icon: LucideIcons.earth,
                          ),
                          OrbitSegmentOption(
                            value: LocalProxyRoutingMode.direct,
                            label: '直连',
                            icon: LucideIcons.arrowRight,
                          ),
                        ],
                      ),
                    ),
                    OrbitRowLine(
                      title: '区分软件代理（分应用）',
                      subtitle: prefs.mobile.perApp.mode == PerAppMode.off
                          ? '当前：全部应用经隧道，可切换黑名单绕过或白名单仅代理'
                          : '当前：${prefs.mobile.perApp.mode.label} · 已选 ${prefs.mobile.perApp.packages.length} 个应用',
                      showTopBorder: true,
                      trailing: OrbitButton(
                        label: '选择应用',
                        icon: LucideIcons.smartphone,
                        compact: true,
                        onPressed: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) =>
                                PerAppProxyPage(controller: controller),
                          ),
                        ),
                      ),
                    ),
                    OrbitRowLine(
                      title: '本地白名单、分流预设与规则诊断',
                      subtitle:
                          '本地白名单 ${prefs.mobile.totalWhitelistCount} 项 · 预设 ${prefs.mobile.enabledPresets.length} 项 · 自定义规则 ${prefs.mobile.customRules.length} 条',
                      showTopBorder: true,
                      trailing: OrbitButton(
                        label: '进入分流中心',
                        icon: LucideIcons.gitFork,
                        compact: true,
                        onPressed: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) =>
                                MobileDiversionPage(controller: controller),
                          ),
                        ),
                      ),
                    ),
                    OrbitRowLine(
                      title: '实时连接与本地流量统计',
                      subtitle:
                          '查看活跃连接、按应用/规则/域名统计流量，并支持一键拉白与重置网络',
                      showTopBorder: true,
                      trailing: Wrap(
                        spacing: 6,
                        children: [
                          OrbitButton(
                            label: '实时连接',
                            compact: true,
                            onPressed: () => Navigator.of(context).push(
                              MaterialPageRoute<void>(
                                builder: (_) =>
                                    ConnectionsPage(controller: controller),
                              ),
                            ),
                          ),
                          OrbitButton(
                            label: '流量统计',
                            compact: true,
                            onPressed: () => Navigator.of(context).push(
                              MaterialPageRoute<void>(
                                builder: (_) =>
                                    TrafficStatsPage(controller: controller),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    OrbitRowLine(
                      title: '个人直连白名单',
                      subtitle: snap.portalProfileId == null
                          ? '登录账号后可同步直连域名和 IP 网段'
                          : '域名使用直连 DNS，域名和 IP 规则随当前账号同步',
                      showTopBorder: true,
                      trailing: OrbitButton(
                        label: '管理白名单',
                        compact: true,
                        onPressed: snap.portalProfileId == null
                            ? null
                            : () => showDnsWhitelistDialog(
                                context,
                                snap.portalProfileId!,
                                controller,
                              ),
                      ),
                    ),
                    OrbitRowLine(
                      title: '自定义 IP 分流',
                      subtitle: prefs.ipRouting.rules.isEmpty
                          ? '按 IP 或网段选择直连或代理，适用于本机全部配置'
                          : '${prefs.ipRouting.rules.length} 条规则 · '
                                '${prefs.ipRouting.fallbackLabel} · 本机全部配置',
                      showTopBorder: true,
                      trailing: OrbitButton(
                        label: '管理规则',
                        compact: true,
                        onPressed: () => showIpRoutingDialog(
                          context,
                          prefs.ipRouting,
                          controller.setIpRouting,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),

              _section(context, 'TUN 与高级网络'),
              _MobileTunAdvancedCard(
                mobile: prefs.mobile,
                controller: controller,
              ),
              const SizedBox(height: 16),

              _section(context, '系统集成与保活'),
              _MobileSystemIntegrationCard(
                mobile: prefs.mobile,
                controller: controller,
              ),
              const SizedBox(height: 16),
            ],

            _section(context, caps.supportsTray ? '窗口与连接' : '连接设置'),
            OrbitBox(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Column(
                children: [
                  OrbitRowLine(
                    title: '自动保存账号节点更新',
                    subtitle: '检测到节点备注变化时同步检查配置。仅自动保存安全的节点列表更新，路由或 DNS 变动仍需确认。',
                    trailing: OrbitSwitch(
                      value: prefs.portalAutoSave,
                      semanticLabel: '自动保存账号节点更新',
                      onChanged: (value) => controller.updatePreferences(
                        prefs.copyWith(portalAutoSave: value),
                      ),
                    ),
                  ),
                  OrbitRowLine(
                    title: '修改配置后自动重连',
                    subtitle: caps.supportsLocalProxy
                        ? '更新配置、IP 分流、端口或局域网直连后自动重连，可能短暂断网。启动失败时尝试恢复原连接。'
                        : '更新配置或自定义 IP 分流后自动重连，可能短暂断网。启动失败时尝试恢复原连接。',
                    showTopBorder: true,
                    trailing: OrbitSwitch(
                      value: prefs.autoApplyConfig,
                      semanticLabel: '修改配置后自动重连',
                      onChanged: (v) => controller.updatePreferences(
                        prefs.copyWith(autoApplyConfig: v),
                      ),
                    ),
                  ),
                  OrbitRowLine(
                    title: '意外断开后自动重连',
                    subtitle: caps.tunServiceInstalled
                        ? '若代理核心意外退出，清理网络 5 秒后自动尝试重连一次（5 分钟内最多一次）。'
                        : '若代理核心意外退出，5 秒后自动尝试重连（本地代理静默重连，全局网卡会弹出授权提示；5 分钟内最多一次）。',
                    showTopBorder: true,
                    trailing: OrbitSwitch(
                      value: prefs.autoReconnect,
                      semanticLabel: '意外断开后自动重连',
                      onChanged: (v) => controller.updatePreferences(
                        prefs.copyWith(autoReconnect: v),
                      ),
                    ),
                  ),
                  if (caps.supportsTray && caps.canInstallCore)
                    OrbitRowLine(
                      title: '关闭窗口时',
                      subtitle: prefs.closeToTray
                          ? '缩小到右下角系统托盘，保持后台连接不断开'
                          : '安全断开代理并还原网络设置后退出程序',
                      showTopBorder: true,
                      trailing: OrbitSegmentedControl<bool>(
                        value: prefs.closeToTray,
                        onChanged: (value) {
                          if (value != prefs.closeToTray) {
                            return controller.toggleCloseToTray();
                          }
                        },
                        options: const [
                          OrbitSegmentOption(
                            value: true,
                            label: '最小化到托盘',
                            icon: LucideIcons.panelBottomClose,
                          ),
                          OrbitSegmentOption(
                            value: false,
                            label: '断开并退出',
                            icon: LucideIcons.powerOff,
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            _section(context, '代理核心'),
            // Desktop-only core settings (hidden when capabilities don't support them, U01!)
            if (caps.canInstallCore) ...[
              OrbitBox(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 6,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    OrbitRowLine(
                      title: '代理核心组件（sing-box）',
                      subtitle: core.bundled
                          ? 'v${core.targetVersion} · ${core.targetArch} · 已内置于安装包（离线自动安全校验）'
                          : 'v${core.targetVersion} · ${core.targetArch} · 约 ${(core.downloadSizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB（自动进行安全校验）',
                      trailing: OrbitTag(
                        icon: core.verified
                            ? LucideIcons.shieldCheck
                            : LucideIcons.circleAlert,
                        label: core.verified
                            ? (core.bundled ? '内置 · 已就绪' : '已就绪')
                            : '未安装',
                        warning: !core.verified,
                      ),
                    ),
                    if (core.verified &&
                        (core.buildTags.isNotEmpty ||
                            core.exeSha256.isNotEmpty)) ...[
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            if (core.exeSha256.length >= 12)
                              OrbitTag(
                                icon: LucideIcons.fingerprintPattern,
                                label:
                                    'SHA-256 ${core.exeSha256.substring(0, 12)}…',
                                muted: true,
                              ),
                            for (final tag in core.buildTags)
                              OrbitTag(label: tag, muted: true),
                          ],
                        ),
                      ),
                    ],
                    if (uiState.coreProgress != null) ...[
                      Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              uiState.coreProgress!.label,
                              style: TextStyle(
                                fontSize: 12,
                                color: t.accentSecondary,
                              ),
                            ),
                            const SizedBox(height: 6),
                            LinearProgressIndicator(
                              value: uiState.coreProgress!.progress,
                              backgroundColor: t.surface2,
                              valueColor: AlwaysStoppedAnimation(
                                t.accentPrimary,
                              ),
                              minHeight: 4,
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ],
                        ),
                      ),
                    ],
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          OrbitButton(
                            label: core.bundled
                                ? (core.verified ? '重新校验内置核心' : '从内置包恢复安装')
                                : (core.verified ? '重新下载安装' : '一键下载安装'),
                            icon: core.bundled
                                ? LucideIcons.shieldCheck
                                : LucideIcons.download,
                            style: core.verified
                                ? OrbitButtonStyle.secondary
                                : OrbitButtonStyle.primary,
                            onPressed: uiState.busyAction
                                ? null
                                : controller.downloadOfficialCore,
                          ),
                          OrbitButton(
                            label: '离线导入 ZIP 包',
                            icon: LucideIcons.folderArchive,
                            onPressed: uiState.busyAction
                                ? null
                                : () async {
                                    const group = XTypeGroup(
                                      label: 'ZIP',
                                      extensions: ['zip'],
                                    );
                                    final f = await openFile(
                                      acceptedTypeGroups: [group],
                                    );
                                    if (f != null) {
                                      await controller.importCoreZip(f.path);
                                    }
                                  },
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
            ] else ...[
              _MobileRuntimeSettingsCard(
                core: core,
                controller: controller,
              ),
              const SizedBox(height: 16),
            ],

            if (caps.canInstallCore || (caps.supportsTun && !caps.supportsLocalProxy)) ...[
              _section(context, '应用更新'),
              _AppUpdateCard(
                uiState: uiState,
                controller: controller,
                onExitForUpdate: onExitForUpdate,
              ),
              const SizedBox(height: 16),
            ],

            _section(context, '故障排查与数据管理'),
            OrbitBox(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Column(
                children: [
                  if (caps.canInstallCore || snap.recoveryItems.isNotEmpty)
                    OrbitRowLine(
                      title: '网络恢复检查',
                      subtitle: snap.sessionId != null
                          ? '当前正在连接，断开后可点击检查'
                          : snap.recoveryItems.isEmpty
                          ? '系统代理、虚拟网卡和路由状态正常，没有发现残留'
                          : '发现 ${snap.recoveryItems.length} 项未还原的网络设置',
                      trailing: Wrap(
                        spacing: 6,
                        children: [
                          if (snap.recoveryItems.isNotEmpty)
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
                            onPressed: snap.sessionId == null
                                ? () =>
                                      requestRecoveryCheck(context, controller)
                                : null,
                          ),
                        ],
                      ),
                    ),
                  OrbitRowLine(
                    title: '启动故障记录',
                    subtitle: '仅在本机保存最近 20 次连接失败原因，方便排查问题；在日志页点清空即可删除。',
                    showTopBorder:
                        caps.canInstallCore || snap.recoveryItems.isNotEmpty,
                    trailing: const OrbitTag(
                      icon: LucideIcons.hardDrive,
                      label: '已开启',
                    ),
                  ),
                  OrbitRowLine(
                    title: '运行日志',
                    subtitle: '查看运行记录和故障排查信息，软件不会自动上传',
                    showTopBorder: true,
                    trailing: OrbitButton(
                      label: '查看日志',
                      icon: LucideIcons.terminal,
                      style: OrbitButtonStyle.link,
                      onPressed: () => controller.setPage(NavPage.logs),
                    ),
                  ),
                  OrbitRowLine(
                    title: '清除全部数据',
                    subtitle: '一键清空账号登录状态、全部配置与节点、分流规则缓存、日志与设置，恢复到初始状态',
                    showTopBorder: true,
                    trailing: OrbitButton(
                      label: '一键清除全部数据',
                      icon: LucideIcons.trash2,
                      style: OrbitButtonStyle.danger,
                      compact: true,
                      onPressed:
                          (uiState.busyAction ||
                              uiState.downloadingUpdate ||
                              uiState.signingOut ||
                              snap.phase == ConnectionPhase.disconnecting)
                          ? null
                          : () => _confirmClearAllData(
                              context,
                              uiState,
                              controller,
                            ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            const OrbitBanner(
              tone: OrbitBannerTone.notice,
              message:
                  '隐私说明：澄流不会上传日志或上网记录，不会在后台偷偷测速，也不会读取剪贴板；账号与配置仅在本机加密保存。',
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              alignment: WrapAlignment.spaceBetween,
              children: [
                Text(
                  '澄流 v${snap.appVersion} · sing-box ${Platform.isAndroid ? 'Android' : (Platform.isMacOS ? 'macOS' : 'Windows')} 客户端',
                  style: TextStyle(fontSize: 11.5, color: t.textMuted),
                ),
                Text(
                  'Obsidian Gold Theme',
                  style: OrbitFonts.mono(
                    context,
                    size: 11,
                    color: t.textDisabled,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '代理核心：SagerNet/sing-box v${core.targetVersion}（GPLv3 协议，源码见 github.com/SagerNet/sing-box/tree/v${core.targetVersion}；本软件与 sing-box 官方无隶属关系）',
              style: TextStyle(fontSize: 11, color: t.textDisabled),
            ),
          ],
        ),
      ),
    );
  }
}

Widget _section(BuildContext context, String title) => Padding(
  padding: const EdgeInsets.only(top: 2, bottom: 8),
  child: Text(
    title,
    style: OrbitFonts.heading(
      context,
      size: 14,
    ).copyWith(color: context.orbit.accentPrimary),
  ),
);

Future<void> _confirmClearAllData(
  BuildContext context,
  ClientUiState uiState,
  ClientController controller,
) async {
  final snap = uiState.snapshot;
  final canClearCore = snap.capabilities.canInstallCore && snap.core.installed;
  var clearCore = false;
  final confirmed = await showOrbitModal<bool>(
    context: context,
    title: '清除全部本机数据？',
    icon: LucideIcons.shieldAlert,
    body: StatefulBuilder(
      builder: (ctx, setModalState) {
        final t = ctx.orbit;
        final itemStyle = TextStyle(
          fontSize: 12.5,
          height: 1.55,
          color: t.textSecondary,
        );
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '执行后将彻底清除本机全部使用痕迹并恢复初始状态：',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w500,
                color: t.textPrimary,
              ),
            ),
            const SizedBox(height: 10),
            OrbitBox(
              backgroundColor: t.appBg,
              borderColor: t.borderSubtle,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    snap.capabilities.canInstallCore
                        ? '• 断开当前连接，并自动还原系统代理和网络设置'
                        : '• 断开当前 VPN 代理隧道',
                    style: itemStyle,
                  ),
                  Text('• 退出当前账号登录，并清除本机保存的登录状态', style: itemStyle),
                  Text('• 删除所有已保存的账号配置、本地配置、订阅和节点', style: itemStyle),
                  Text('• 清空分流规则缓存、运行缓存和已下载的更新安装包', style: itemStyle),
                  Text('• 清空运行日志与故障记录，所有设置恢复为默认', style: itemStyle),
                ],
              ),
            ),
            if (canClearCore) ...[
              const SizedBox(height: 12),
              OrbitBox(
                backgroundColor: t.appBg,
                borderColor: t.borderSubtle,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            snap.core.bundled
                                ? '同时删除已安装的代理核心（sing-box）'
                                : '同时删除已下载的代理核心（sing-box）',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: t.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            snap.core.bundled
                                ? '默认保留代理核心以便下次直接使用；开启后会清理已解压核心（下次可从内置包离线恢复，无需重新下载）'
                                : '默认保留代理核心以便下次直接使用；开启后会一并删除（下次需重新下载 ${(snap.core.downloadSizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB）',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: t.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    OrbitSwitch(
                      value: clearCore,
                      semanticLabel: '同时删除已下载的代理核心（sing-box）',
                      onChanged: (v) => setModalState(() => clearCore = v),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 12),
            OrbitBanner(
              tone: OrbitBannerTone.error,
              message: snap.capabilities.canInstallCore
                  ? '清除后无法撤销。你电脑上原有的本地配置文件不会受影响。'
                  : '清除后无法撤销。设备原有的本地配置文件不会受影响。',
            ),
          ],
        );
      },
    ),
    actions: [
      OrbitButton(
        label: '取消',
        onPressed: () => Navigator.of(context).pop(false),
      ),
      OrbitButton(
        label: '确认清除全部数据',
        icon: LucideIcons.trash2,
        style: OrbitButtonStyle.danger,
        onPressed: () => Navigator.of(context).pop(true),
      ),
    ],
  );
  if (confirmed == true) {
    await controller.clearAllData(clearCore: clearCore);
  }
}

class _AppUpdateCard extends StatelessWidget {
  const _AppUpdateCard({
    required this.uiState,
    required this.controller,
    this.onExitForUpdate,
  });

  final ClientUiState uiState;
  final ClientController controller;
  final Future<void> Function()? onExitForUpdate;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final snap = uiState.snapshot;
    final prefs = snap.preferences;
    final update = snap.appUpdate;
    final busy = uiState.checkingUpdate || uiState.downloadingUpdate;

    final statusLabel = switch (update.status) {
      UpdateCheckStatus.downloaded => 'v${update.latestVersion ?? ''} 已就绪',
      UpdateCheckStatus.updateAvailable => '发现 v${update.latestVersion ?? ''}',
      UpdateCheckStatus.upToDate => '已是最新',
      UpdateCheckStatus.error => '检查失败',
      UpdateCheckStatus.idle => '未检查',
    };
    final subtitle =
        update.message ?? '当前版本 v${snap.appVersion} · 发布源 GitHub Releases';

    return OrbitBox(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          OrbitRowLine(
            title: '澄流客户端 v${snap.appVersion}',
            subtitle: subtitle,
            trailing: OrbitTag(
              icon: update.hasUpdate
                  ? LucideIcons.arrowUpCircle
                  : update.status == UpdateCheckStatus.error
                  ? LucideIcons.circleAlert
                  : LucideIcons.shieldCheck,
              label: statusLabel,
              warning: update.status == UpdateCheckStatus.updateAvailable,
              error: update.status == UpdateCheckStatus.error,
              muted: update.status == UpdateCheckStatus.idle,
            ),
          ),
          if (uiState.updateProgress != null) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    uiState.updateProgress!.label,
                    style: TextStyle(fontSize: 12, color: t.accentSecondary),
                  ),
                  const SizedBox(height: 6),
                  LinearProgressIndicator(
                    value: uiState.updateProgress!.progress,
                    backgroundColor: t.surface2,
                    valueColor: AlwaysStoppedAnimation(t.accentPrimary),
                    minHeight: 4,
                    borderRadius: BorderRadius.circular(4),
                  ),
                ],
              ),
            ),
          ],
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                OrbitButton(
                  label: uiState.checkingUpdate ? '正在检查…' : '检查更新',
                  icon: LucideIcons.refreshCw,
                  style: update.hasUpdate
                      ? OrbitButtonStyle.secondary
                      : OrbitButtonStyle.tinted,
                  onPressed: busy ? null : () => controller.checkAppUpdate(),
                ),
                OrbitButton(
                  label: '手动更新',
                  icon: LucideIcons.externalLink,
                  onPressed: () => showManualUpdateDialog(context, controller),
                ),
                if (update.canDownload)
                  OrbitButton(
                    label: uiState.downloadingUpdate
                        ? '下载中…'
                        : (snap.capabilities.canInstallCore
                              ? '下载更新安装包'
                              : '下载 APK 安装包'),
                    icon: LucideIcons.download,
                    style: OrbitButtonStyle.primary,
                    onPressed: busy ? null : controller.downloadAppUpdate,
                  ),
                if (update.isDownloaded)
                  OrbitButton(
                    label: '立即安装更新',
                    icon: LucideIcons.rocket,
                    style: OrbitButtonStyle.primary,
                    onPressed: busy
                        ? null
                        : () => showAppUpdateDialog(
                            context,
                            onExitForUpdate: onExitForUpdate,
                          ),
                  ),
                if (update.hasUpdate)
                  OrbitButton(
                    label: '更新详情',
                    icon: LucideIcons.fileText,
                    onPressed: () => showAppUpdateDialog(
                      context,
                      onExitForUpdate: onExitForUpdate,
                    ),
                  ),
              ],
            ),
          ),
          OrbitRowLine(
            title: '启动时自动检查更新',
            subtitle: '打开软件时自动查询是否有新版本，不上传任何本机数据；断网时自动跳过',
            showTopBorder: true,
            trailing: OrbitSwitch(
              value: prefs.autoCheckUpdates,
              semanticLabel: '启动时自动检查更新',
              onChanged: (_) => controller.toggleAutoCheckUpdates(),
            ),
          ),
        ],
      ),
    );
  }
}

class _LocalProxyPortEditor extends StatefulWidget {
  const _LocalProxyPortEditor({required this.port, required this.onApply});

  final int port;
  final Future<bool> Function(int port) onApply;

  @override
  State<_LocalProxyPortEditor> createState() => _LocalProxyPortEditorState();
}

class _LocalProxyPortEditorState extends State<_LocalProxyPortEditor> {
  late final TextEditingController _ctrl = TextEditingController(
    text: widget.port.toString(),
  );

  @override
  void didUpdateWidget(covariant _LocalProxyPortEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.port != widget.port && _ctrl.text != widget.port.toString()) {
      _ctrl.text = widget.port.toString();
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  bool _submitting = false;

  Future<void> _submit() async {
    if (_submitting) return;
    setState(() => _submitting = true);
    try {
      await widget.onApply(int.tryParse(_ctrl.text.trim()) ?? -1);
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: 82,
          height: 30,
          child: TextField(
            controller: _ctrl,
            keyboardType: TextInputType.number,
            inputFormatters: [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(5),
            ],
            onSubmitted: (_) => _submit(),
            style: OrbitFonts.mono(context, size: 12.5),
            textAlign: TextAlign.center,
            decoration: InputDecoration(
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 8,
                vertical: 6,
              ),
              filled: true,
              fillColor: t.appBg,
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(5),
                borderSide: BorderSide(color: t.borderControl),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(5),
                borderSide: BorderSide(color: t.accentPrimary),
              ),
            ),
          ),
        ),
        const SizedBox(width: 6),
        OrbitButton(
          label: '应用',
          compact: true,
          loading: _submitting,
          onPressed: _submit,
        ),
      ],
    );
  }
}

class _MobileTunAdvancedCard extends StatelessWidget {
  const _MobileTunAdvancedCard({
    required this.mobile,
    required this.controller,
  });

  final MobileProxySettings mobile;
  final ClientController controller;

  Future<void> _editNumberModal(
    BuildContext context, {
    required String title,
    required String hint,
    required int currentValue,
    required int min,
    required int max,
    required bool allowZero,
    required Future<void> Function(int value) onApply,
  }) async {
    final ctrl = TextEditingController(
      text: currentValue == 0 ? '' : currentValue.toString(),
    );
    final result = await showOrbitModal<int>(
      context: context,
      title: title,
      icon: LucideIcons.slidersHorizontal,
      body: OrbitTextField(
        controller: ctrl,
        hintText: hint,
        keyboardType: TextInputType.number,
        autofocus: true,
      ),
      actions: [
        OrbitButton(
          label: '取消',
          onPressed: () => Navigator.of(context).pop(),
        ),
        OrbitButton(
          label: '保存',
          style: OrbitButtonStyle.primary,
          onPressed: () {
            final raw = ctrl.text.trim();
            if (raw.isEmpty && allowZero) {
              Navigator.of(context).pop(0);
              return;
            }
            final parsed = int.tryParse(raw);
            if (parsed == null || parsed < min || parsed > max) {
              controller.showToast(
                allowZero
                    ? '请输入 $min–$max 之间的整数，或留空使用默认值'
                    : '请输入 $min–$max 之间的整数',
              );
              return;
            }
            Navigator.of(context).pop(parsed);
          },
        ),
      ],
    );
    ctrl.dispose();
    if (result != null) {
      await onApply(result);
    }
  }

  Future<void> _editLanShareAuth(BuildContext context) async {
    final portCtrl = TextEditingController(
      text: mobile.tun.lanSharePort.toString(),
    );
    final userCtrl = TextEditingController(text: mobile.tun.lanShareUsername);
    final passCtrl = TextEditingController(text: mobile.tun.lanSharePassword);

    final updated = await showOrbitModal<MobileTunSettings>(
      context: context,
      title: '局域网代理共享设置',
      icon: LucideIcons.wifi,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          OrbitTextField(
            controller: portCtrl,
            label: '共享端口（1024–65535）',
            hintText: '$defaultMobileLanSharePort',
            keyboardType: TextInputType.number,
          ),
          const SizedBox(height: 10),
          OrbitTextField(
            controller: userCtrl,
            label: '认证用户名（可选，留空免密）',
            hintText: '可选',
          ),
          const SizedBox(height: 10),
          OrbitTextField(
            controller: passCtrl,
            label: '认证密码（可选）',
            hintText: '可选',
            obscureText: true,
            showPasswordToggle: true,
          ),
        ],
      ),
      actions: [
        OrbitButton(
          label: '取消',
          onPressed: () => Navigator.of(context).pop(),
        ),
        OrbitButton(
          label: '保存',
          style: OrbitButtonStyle.primary,
          onPressed: () {
            final port = int.tryParse(portCtrl.text.trim());
            if (port == null || port < 1024 || port > 65535) {
              controller.showToast('共享端口需在 1024–65535 之间');
              return;
            }
            Navigator.of(context).pop(
              mobile.tun.copyWith(
                lanSharePort: port,
                lanShareUsername: userCtrl.text.trim(),
                lanSharePassword: passCtrl.text.trim(),
              ),
            );
          },
        ),
      ],
    );
    portCtrl.dispose();
    userCtrl.dispose();
    passCtrl.dispose();
    if (updated != null) {
      await controller.updateMobileSettings(
        mobile.copyWith(tun: updated),
        toastLabel: '局域网代理共享参数',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final tun = mobile.tun;
    return OrbitBox(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Column(
        children: [
          OrbitRowLine(
            title: 'TUN 协议栈',
            subtitle: '默认使用 gVisor 用户态协议栈（兼容 Android 14–17 及分应用白名单）；如需调试可切换 Mixed / System',
            trailing: OrbitSegmentedControl<MobileTunStack>(
              value: tun.stack,
              onChanged: (stack) => controller.updateMobileSettings(
                mobile.copyWith(tun: tun.copyWith(stack: stack)),
                toastLabel: 'TUN 协议栈',
              ),
              options: const [
                OrbitSegmentOption(
                  value: MobileTunStack.gvisor,
                  label: 'gVisor',
                ),
                OrbitSegmentOption(value: MobileTunStack.mixed, label: 'Mixed'),
                OrbitSegmentOption(
                  value: MobileTunStack.system,
                  label: 'System',
                ),
              ],
            ),
          ),
          OrbitRowLine(
            title: 'IPv4 / IPv6 策略',
            subtitle: '默认仅 IPv4 以避免弱 IPv6 环境断流，双栈网络可按需切换',
            showTopBorder: true,
            trailing: OrbitSegmentedControl<MobileIpStrategy>(
              value: tun.ipStrategy,
              onChanged: (strategy) => controller.updateMobileSettings(
                mobile.copyWith(tun: tun.copyWith(ipStrategy: strategy)),
                toastLabel: 'IP 协议策略',
              ),
              options: const [
                OrbitSegmentOption(
                  value: MobileIpStrategy.ipv4Only,
                  label: '仅v4',
                ),
                OrbitSegmentOption(
                  value: MobileIpStrategy.preferIpv4,
                  label: '优v4',
                ),
                OrbitSegmentOption(
                  value: MobileIpStrategy.preferIpv6,
                  label: '优v6',
                ),
                OrbitSegmentOption(
                  value: MobileIpStrategy.ipv6Only,
                  label: '仅v6',
                ),
              ],
            ),
          ),
          OrbitRowLine(
            title: '严格路由（Strict Route）',
            subtitle: tun.enableLanShare
                ? '已开启局域网代理共享时会自动放宽严格路由，以便局域网设备接入'
                : '防止 DNS 与直连探测泄漏，若热点共享或投屏异常可关闭',
            showTopBorder: true,
            trailing: OrbitSwitch(
              value: tun.strictRoute,
              semanticLabel: '严格路由',
              onChanged: (v) => controller.updateMobileSettings(
                mobile.copyWith(tun: tun.copyWith(strictRoute: v)),
                toastLabel: '严格路由设置',
              ),
            ),
          ),
          OrbitRowLine(
            title: '允许应用绕过 VPN（Allow Bypass）',
            subtitle: '允许需要直连底层网卡的系统服务（如 VoWiFi / 车机互联）主动绕过 VPN',
            showTopBorder: true,
            trailing: OrbitSwitch(
              value: tun.allowBypass,
              semanticLabel: '允许应用绕过 VPN',
              onChanged: (v) => controller.updateMobileSettings(
                mobile.copyWith(tun: tun.copyWith(allowBypass: v)),
                toastLabel: 'Allow Bypass 设置',
              ),
            ),
          ),
          OrbitRowLine(
            title: '自定义 MTU',
            subtitle: tun.mtu == 0
                ? '当前使用配置默认 MTU（通常 9000 / 1500）'
                : '当前强制指定 MTU = ${tun.mtu}（蜂窝弱网可尝试 1400 / 1280）',
            showTopBorder: true,
            trailing: OrbitButton(
              label: tun.mtu == 0 ? '自动' : '${tun.mtu}',
              compact: true,
              onPressed: () => _editNumberModal(
                context,
                title: '自定义 TUN MTU',
                hint: '1280–9000（留空恢复自动）',
                currentValue: tun.mtu,
                min: 1280,
                max: 9000,
                allowZero: true,
                onApply: (v) => controller.updateMobileSettings(
                  mobile.copyWith(tun: tun.copyWith(mtu: v)),
                  toastLabel: 'TUN MTU',
                ),
              ),
            ),
          ),
          OrbitRowLine(
            title: '附加系统 HTTP 代理（Android 10+）',
            subtitle: '向系统暴露本地混合代理并配置绕过列表，提升部分应用的代理兼容性',
            showTopBorder: true,
            trailing: OrbitSwitch(
              value: tun.appendHttpProxy,
              semanticLabel: '附加系统 HTTP 代理',
              onChanged: (v) => controller.updateMobileSettings(
                mobile.copyWith(tun: tun.copyWith(appendHttpProxy: v)),
                toastLabel: '附加 HTTP 代理设置',
              ),
            ),
          ),
          OrbitRowLine(
            title: '局域网代理共享',
            subtitle: tun.enableLanShare
                ? '监听 0.0.0.0:${tun.lanSharePort}（HTTP/SOCKS5${tun.lanShareUsername.isNotEmpty ? ' · 已启用认证' : ''}），供同一 Wi-Fi 下其他设备连接'
                : '开启后允许同局域网电脑、游戏机等设备通过本机代理上网',
            showTopBorder: true,
            trailing: Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                OrbitButton(
                  label: '端口与认证',
                  compact: true,
                  onPressed: () => _editLanShareAuth(context),
                ),
                OrbitSwitch(
                  value: tun.enableLanShare,
                  semanticLabel: '局域网代理共享',
                  onChanged: (v) => controller.updateMobileSettings(
                    mobile.copyWith(tun: tun.copyWith(enableLanShare: v)),
                    toastLabel: '局域网代理共享',
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _MobileSystemIntegrationCard extends StatefulWidget {
  const _MobileSystemIntegrationCard({
    required this.mobile,
    required this.controller,
  });

  final MobileProxySettings mobile;
  final ClientController controller;

  @override
  State<_MobileSystemIntegrationCard> createState() =>
      _MobileSystemIntegrationCardState();
}

class _MobileSystemIntegrationCardState
    extends State<_MobileSystemIntegrationCard> {
  MobileSystemStatus? _sysStatus;

  @override
  void initState() {
    super.initState();
    _loadStatus();
  }

  Future<void> _loadStatus() async {
    try {
      final status = await widget.controller.getMobileSystemStatus();
      if (mounted) setState(() => _sysStatus = status);
    } catch (_) {}
  }

  Future<void> _editAutomationPackages(BuildContext context) async {
    final sys = widget.mobile.system;
    final ctrl = TextEditingController(
      text: sys.allowedAutomationPackages.join('\n'),
    );
    final saved = await showOrbitModal<List<String>>(
      context: context,
      title: '自动化广播白名单（Tasker / MacroDroid）',
      icon: LucideIcons.zap,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '允许指定自动化应用通过广播控制连接：\n'
            '• dev.chengliu.chengliu.action.CONNECT\n'
            '• dev.chengliu.chengliu.action.DISCONNECT\n'
            '• dev.chengliu.chengliu.action.RECONNECT',
            style: OrbitFonts.mono(
              context,
              size: 11,
              color: context.orbit.textSecondary,
            ),
          ),
          const SizedBox(height: 10),
          OrbitTextField(
            controller: ctrl,
            label: '允许调用的包名（逗号或换行分隔，留空为关闭）',
            hintText: '例如：net.dinglisch.android.taskerm, com.arlosoft.macrodroid',
          ),
        ],
      ),
      actions: [
        OrbitButton(
          label: '取消',
          onPressed: () => Navigator.of(context).pop(),
        ),
        OrbitButton(
          label: '保存白名单',
          style: OrbitButtonStyle.primary,
          onPressed: () {
            final pkgs = ctrl.text
                .split(RegExp(r'[\s,;\n]+'))
                .map((e) => e.trim())
                .where((e) => e.isNotEmpty)
                .toSet()
                .toList(growable: false);
            Navigator.of(context).pop(pkgs);
          },
        ),
      ],
    );
    ctrl.dispose();
    if (saved != null) {
      await widget.controller.updateMobileSettings(
        widget.mobile.copyWith(
          system: sys.copyWith(allowedAutomationPackages: saved),
        ),
        toastLabel: '自动化广播白名单',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final mobile = widget.mobile;
    final sys = mobile.system;
    final batteryOk = _sysStatus?.ignoringBatteryOptimizations ?? true;

    return OrbitBox(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Column(
        children: [
          OrbitRowLine(
            title: '通知栏显示实时速率',
            subtitle: '常驻通知动态显示上下行速率与活跃连接数（锁屏与后台自动降频省电）',
            trailing: OrbitSwitch(
              value: sys.showNotificationSpeed,
              semanticLabel: '通知栏显示实时速率',
              onChanged: (v) => widget.controller.updateMobileSettings(
                mobile.copyWith(
                  system: sys.copyWith(showNotificationSpeed: v),
                ),
                toastLabel: '通知栏速率设置',
              ),
            ),
          ),
          OrbitRowLine(
            title: '从最近任务列表隐藏',
            subtitle: '开启后在系统多任务卡片中隐藏澄流，避免误划关闭后台服务',
            showTopBorder: true,
            trailing: OrbitSwitch(
              value: sys.excludeFromRecents,
              semanticLabel: '从最近任务列表隐藏',
              onChanged: (v) => widget.controller.updateMobileSettings(
                mobile.copyWith(system: sys.copyWith(excludeFromRecents: v)),
                toastLabel: '隐藏最近任务设置',
              ),
            ),
          ),
          OrbitRowLine(
            title: '保持 CPU 唤醒锁（WakeLock）',
            subtitle: '在熄屏时防止部分系统休眠掐断长连接（略微增加耗电）',
            showTopBorder: true,
            trailing: OrbitSwitch(
              value: sys.wakeLock,
              semanticLabel: '保持 CPU 唤醒锁',
              onChanged: (v) => widget.controller.updateMobileSettings(
                mobile.copyWith(system: sys.copyWith(wakeLock: v)),
                toastLabel: '唤醒锁设置',
              ),
            ),
          ),
          OrbitRowLine(
            title: '开机自动连接',
            subtitle: '设备重启完成后若已授予 VPN 权限且存在已保存配置，自动恢复连接',
            showTopBorder: true,
            trailing: OrbitSwitch(
              value: sys.autoConnectAtBoot,
              semanticLabel: '开机自动连接',
              onChanged: (v) => widget.controller.updateMobileSettings(
                mobile.copyWith(system: sys.copyWith(autoConnectAtBoot: v)),
                toastLabel: '开机自动连接设置',
              ),
            ),
          ),
          OrbitRowLine(
            title: '忽略电池优化（后台保活）',
            subtitle: batteryOk
                ? '系统已允许澄流后台运行，降低熄屏断连概率'
                : '当前受系统电池优化限制，建议允许不受限制以防后台断流',
            showTopBorder: true,
            trailing: Wrap(
              spacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                OrbitTag(
                  icon: batteryOk
                      ? LucideIcons.circleCheck
                      : LucideIcons.circleAlert,
                  label: batteryOk ? '已忽略优化' : '受限',
                  warning: !batteryOk,
                ),
                if (!batteryOk)
                  OrbitButton(
                    label: '申请白名单',
                    compact: true,
                    style: OrbitButtonStyle.primary,
                    onPressed: () async {
                      await widget.controller
                          .requestIgnoreBatteryOptimizations();
                      await _loadStatus();
                    },
                  ),
              ],
            ),
          ),
          OrbitRowLine(
            title: '自动化广播控制（Tasker / MacroDroid）',
            subtitle: sys.allowedAutomationPackages.isEmpty
                ? '默认关闭；添加信任包名后可通过广播一键连接、断开或重连'
                : '已授权 ${sys.allowedAutomationPackages.length} 个应用：${sys.allowedAutomationPackages.join(', ')}',
            showTopBorder: true,
            trailing: OrbitButton(
              label: '配置白名单',
              compact: true,
              onPressed: () => _editAutomationPackages(context),
            ),
          ),
          const OrbitRowLine(
            title: '下拉快捷设置磁贴（Quick Settings Tile）',
            subtitle: '可在系统下拉控制中心点击「编辑」将「澄流 VPN」磁贴添加到快捷开关，无需打开 App 一键启停',
            showTopBorder: true,
            trailing: OrbitTag(
              icon: LucideIcons.shieldCheck,
              label: '已支持',
            ),
          ),
        ],
      ),
    );
  }
}

class _MobileRuntimeSettingsCard extends StatefulWidget {
  const _MobileRuntimeSettingsCard({
    required this.core,
    required this.controller,
  });

  final CoreInfo core;
  final ClientController controller;

  @override
  State<_MobileRuntimeSettingsCard> createState() =>
      _MobileRuntimeSettingsCardState();
}

class _MobileRuntimeSettingsCardState
    extends State<_MobileRuntimeSettingsCard> {
  final AndroidVpnBridge _bridge = AndroidVpnBridge();
  AndroidVpnStatus? _status;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    if (Platform.isAndroid) {
      _refresh();
    }
  }

  Future<void> _refresh() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final status = await _bridge.status();
      if (mounted) setState(() => _status = status);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _requestVpnPermission() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final granted = await _bridge.requestPermission();
      final status = await _bridge.status();
      if (mounted) {
        setState(() => _status = status);
        widget.controller.showToast(
          granted ? 'Android VPN 权限已授权' : '未完成 Android VPN 授权',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final core = widget.core;
    final status = _status;
    final runtimeVersion = status?.runtimeVersion.isNotEmpty == true
        ? status!.runtimeVersion
        : core.targetVersion;
    final runtimeReady = status?.runtimeAvailable ?? core.verified;
    final vpnGranted = status?.vpnPermission == true;

    return OrbitBox(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          OrbitRowLine(
            title: '移动端模式 · 由系统 VPN 组件接管隧道生命周期',
            subtitle:
                '内置 sing-box libbox v$runtimeVersion · ${core.targetArch}',
            trailing: OrbitTag(
              icon: runtimeReady
                  ? LucideIcons.shieldCheck
                  : LucideIcons.circleAlert,
              label: runtimeReady ? '内置 · 已就绪' : '未就绪',
              warning: !runtimeReady,
            ),
          ),
          if (Platform.isAndroid) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  OrbitTag(
                    icon: vpnGranted
                        ? LucideIcons.circleCheck
                        : LucideIcons.shield,
                    label: vpnGranted ? 'VPN 权限已授权' : '连接时自动授权 VPN',
                    muted: true,
                  ),
                  if (status?.supportedAbis.isNotEmpty == true)
                    OrbitTag(
                      label: status!.supportedAbis.first,
                      muted: true,
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OrbitButton(
                    label: _busy ? '检查中…' : '检查运行时',
                    icon: LucideIcons.refreshCw,
                    compact: true,
                    onPressed: _busy ? null : _refresh,
                  ),
                  OrbitButton(
                    label: vpnGranted ? 'VPN 已授权' : '授权 VPN 权限',
                    icon: LucideIcons.shield,
                    style: vpnGranted
                        ? OrbitButtonStyle.secondary
                        : OrbitButtonStyle.primary,
                    compact: true,
                    onPressed: _busy || vpnGranted
                        ? null
                        : _requestVpnPermission,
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
