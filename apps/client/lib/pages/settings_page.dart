import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../bridge/android_vpn_bridge.dart';
import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../theme/orbit_theme.dart';
import '../widgets/dns_whitelist_dialog.dart';
import '../widgets/import_dialogs.dart';
import '../widgets/ip_routing_dialog.dart';
import '../widgets/orbit_ui.dart';
import '../widgets/update_dialog.dart';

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
                      title: '个人直连白名单',
                      subtitle: snap.portalProfileId == null
                          ? '登录账号后可同步直连域名和 IP 网段'
                          : '域名使用直连 DNS，域名和 IP 规则随当前账号同步',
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
                        : LucideIcons.shieldAlert,
                    label: vpnGranted ? 'VPN 权限已授权' : '待授权 VPN',
                    warning: !vpnGranted,
                    muted: vpnGranted,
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
