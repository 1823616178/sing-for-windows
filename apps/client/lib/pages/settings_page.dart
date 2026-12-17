import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../theme/orbit_theme.dart';
import '../widgets/import_dialogs.dart';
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
                      title: '接入模式',
                      subtitle: snap.effectiveProxyMode == ProxyMode.localProxy
                          ? '本机回环混合代理（HTTP + SOCKS5），无需管理员权限，可配合 Windows 系统代理使用'
                          : (caps.tunServiceInstalled
                                ? 'Wintun 虚拟网卡接管系统路由，支持全部应用流量，已由按需 TUN 服务托管（无需每次弹窗授权）'
                                : 'Wintun 虚拟网卡接管系统路由，支持全部应用流量，启动时申请管理员权限'),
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
                            label: 'TUN 虚拟网卡',
                            icon: LucideIcons.shield,
                          ),
                        ],
                      ),
                    ),
                    OrbitRowLine(
                      title: '本地代理分流模式',
                      subtitle:
                          snap.effectiveRoutingMode ==
                              LocalProxyRoutingMode.global
                          ? '全局模式：所有经本地代理的流量均通过当前所选节点转发（局域网与私有地址直连）'
                          : '规则模式：按配置中的路由规则集智能分流国内直连与海外代理流量',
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
                        ],
                      ),
                    ),
                    OrbitRowLine(
                      title: '本地代理端口',
                      subtitle:
                          '仅监听 127.0.0.1（HTTP / SOCKS5 混合入站，范围 $minLocalProxyPort–$maxLocalProxyPort，默认 $defaultLocalProxyPort）',
                      showTopBorder: true,
                      trailing: _LocalProxyPortEditor(
                        port: prefs.localProxyPort,
                        onApply: controller.setLocalProxyPort,
                      ),
                    ),
                    OrbitRowLine(
                      title: '自动设置 Windows 系统代理',
                      subtitle:
                          '以本地代理模式启动时自动写入当前用户 Internet Settings，断开或退出时自动恢复原设置',
                      showTopBorder: true,
                      trailing: OrbitSwitch(
                        value:
                            snap.phase == ConnectionPhase.connected &&
                                snap.effectiveProxyMode == ProxyMode.localProxy
                            ? snap.systemProxyActive
                            : prefs.autoSetSystemProxy,
                        semanticLabel: '自动设置 Windows 系统代理',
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
                      title: '系统代理绕过本地与局域网地址',
                      subtitle:
                          '绕过 localhost、127.*、10.*、172.16–31.*、192.168.*、*.local 及 <local>',
                      showTopBorder: true,
                      trailing: OrbitSwitch(
                        value: prefs.bypassLocalAddresses,
                        semanticLabel: '系统代理绕过本地与局域网地址',
                        onChanged: (_) =>
                            controller.toggleBypassLocalAddresses(),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
            ],

            _section(context, '窗口与连接'),
            OrbitBox(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Column(
                children: [
                  OrbitRowLine(
                    title: '自动保存 SBM 节点更新',
                    subtitle: '每 15 分钟同步当前账号。仅自动保存通过内核检查的出站更新，路由和 DNS 变化仍需确认。',
                    trailing: OrbitSwitch(
                      value: prefs.portalAutoSave,
                      semanticLabel: '自动保存 SBM 节点更新',
                      onChanged: (value) => controller.updatePreferences(
                        prefs.copyWith(portalAutoSave: value),
                      ),
                    ),
                  ),
                  OrbitRowLine(
                    title: '配置变更后自动重连',
                    subtitle:
                        '当前配置、端口或局域网绕过变更后自动重连，可能短暂断网。启动失败时尝试恢复一次。TUN 未安装服务时需确认授权。',
                    showTopBorder: true,
                    trailing: OrbitSwitch(
                      value: prefs.autoApplyConfig,
                      semanticLabel: '配置变更后自动重连',
                      onChanged: (v) => controller.updatePreferences(
                        prefs.copyWith(autoApplyConfig: v),
                      ),
                    ),
                  ),
                  OrbitRowLine(
                    title: '内核异常退出后自动重连',
                    subtitle: caps.tunServiceInstalled
                        ? '清理后等待 5 秒。本地代理和已安装按需服务的 TUN 自动重连。5 分钟内只尝试一次。'
                        : '清理后等待 5 秒。本地代理自动重连，TUN 需确认管理员授权，后台时通过托盘提醒。5 分钟内只尝试一次。',
                    showTopBorder: true,
                    trailing: OrbitSwitch(
                      value: prefs.autoReconnect,
                      semanticLabel: '内核异常退出后自动重连',
                      onChanged: (v) => controller.updatePreferences(
                        prefs.copyWith(autoReconnect: v),
                      ),
                    ),
                  ),
                  if (caps.supportsTray && caps.canInstallCore)
                    OrbitRowLine(
                      title: '关闭窗口时',
                      subtitle: prefs.closeToTray
                          ? '最小化到系统托盘，保持当前隧道连接'
                          : '安全断开隧道并核查网络恢复后退出',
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

            _section(context, '内核管理'),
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
                      title: 'sing-box 官方内核',
                      subtitle:
                          'v${core.targetVersion} · ${core.targetArch} · 官方校验包 (${(core.downloadSizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB)',
                      trailing: OrbitTag(
                        icon: core.verified
                            ? LucideIcons.shieldCheck
                            : LucideIcons.circleAlert,
                        label: core.verified ? '已校验' : '未安装',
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
                            label: core.verified ? '重新下载校验' : '下载官方内核',
                            icon: LucideIcons.download,
                            style: core.verified
                                ? OrbitButtonStyle.secondary
                                : OrbitButtonStyle.primary,
                            onPressed: uiState.busyAction
                                ? null
                                : controller.downloadOfficialCore,
                          ),
                          OrbitButton(
                            label: '选择官方 ZIP',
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
              OrbitBox(
                padding: const EdgeInsets.all(16),
                child: Text(
                  '移动端模式 · 由系统 VPN 组件接管隧道生命周期',
                  style: TextStyle(fontSize: 13, color: t.textSecondary),
                ),
              ),
              const SizedBox(height: 16),
            ],

            if (caps.canInstallCore) ...[
              _section(context, '应用更新'),
              _AppUpdateCard(
                uiState: uiState,
                controller: controller,
                onExitForUpdate: onExitForUpdate,
              ),
              const SizedBox(height: 16),
            ],

            _section(context, '诊断与存储'),
            OrbitBox(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Column(
                children: [
                  OrbitRowLine(
                    title: '网络恢复核查',
                    subtitle: snap.sessionId != null
                        ? '当前会话正在运行，断开后可重新检查'
                        : snap.recoveryItems.isEmpty
                        ? '未发现未清理的系统代理、虚拟网卡或路由恢复记录'
                        : '检测到 ${snap.recoveryItems.length} 项待确认记录',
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
                              ? '检查 TUN 残留…'
                              : '重新检查',
                          compact: true,
                          onPressed: snap.sessionId == null
                              ? () => requestRecoveryCheck(context, controller)
                              : null,
                        ),
                      ],
                    ),
                  ),
                  OrbitRowLine(
                    title: '启动失败诊断',
                    subtitle: '本机保留最近 20 次启动失败的检查步骤与耗时。清空日志可删除历史记录，不保存内核原始输出。',
                    showTopBorder: true,
                    trailing: const OrbitTag(
                      icon: LucideIcons.hardDrive,
                      label: '已启用',
                    ),
                  ),
                  OrbitRowLine(
                    title: '运行日志',
                    subtitle: '查看运行事件和启动诊断，日志不会自动上传',
                    showTopBorder: true,
                    trailing: OrbitButton(
                      label: '查看日志',
                      icon: LucideIcons.terminal,
                      style: OrbitButtonStyle.link,
                      onPressed: () => controller.setPage(NavPage.logs),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            const OrbitBanner(
              tone: OrbitBannerTone.notice,
              message:
                  '隐私承诺：默认不上传日志、不做后台测速、不读取剪贴板、不自动连接；本机配置原文及远程地址由 Windows DPAPI 当前用户加密保护。',
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              alignment: WrapAlignment.spaceBetween,
              children: [
                Text(
                  '澄流 v${snap.appVersion} · sing-box Windows 客户端',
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
                    label: uiState.downloadingUpdate ? '下载中…' : '下载 MSI 更新',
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
            subtitle: '应用启动后向 GitHub 仓库查询公开发布元数据，不上传本机数据；离线时静默跳过',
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
