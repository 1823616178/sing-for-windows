import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../state/client_controller.dart';
import '../theme/orbit_theme.dart';
import '../widgets/import_dialogs.dart';
import '../widgets/orbit_ui.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.uiState,
    required this.controller,
  });

  final ClientUiState uiState;
  final ClientController controller;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final snap = uiState.snapshot;
    final prefs = snap.preferences;
    final caps = snap.capabilities;
    final core = snap.core;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _section(context, '外观'),
        OrbitBox(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: OrbitRowLine(
            title: '黑曜金高对比度',
            subtitle: '提高文字、边框与选中状态的对比度，实时生效不中断连接',
            trailing: OrbitButton(
              label: prefs.highContrast ? '恢复标准' : '高对比度',
              style: prefs.highContrast
                  ? OrbitButtonStyle.primary
                  : OrbitButtonStyle.secondary,
              onPressed: controller.toggleHighContrast,
            ),
          ),
        ),
        const SizedBox(height: 14),

        _section(context, '窗口与连接'),
        OrbitBox(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: OrbitRowLine(
            title: '自动保存 SBM 节点更新',
            subtitle:
                '每 15 分钟同步当前账号。开启后仅自动保存通过内核检查的出站更新，连接中下次重连生效。路由和 DNS 变化仍需确认。',
            trailing: Switch(
              value: prefs.portalAutoSave,
              onChanged: (value) => controller.updatePreferences(
                prefs.copyWith(portalAutoSave: value),
              ),
            ),
          ),
        ),
        const SizedBox(height: 14),

        OrbitBox(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: OrbitRowLine(
            title: '内核异常退出后自动重连',
            subtitle: '网络清理完成后等待 5 秒重连一次，可能弹出管理员授权。5 分钟内不重复尝试。主动断开不会重连。',
            trailing: Switch(
              value: prefs.autoReconnect,
              onChanged: (v) => controller.updatePreferences(
                prefs.copyWith(autoReconnect: v),
              ),
            ),
          ),
        ),
        const SizedBox(height: 14),
        if (caps.supportsTray && caps.canInstallCore) ...[
          OrbitBox(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: OrbitRowLine(
              title: '关闭窗口时',
              subtitle: prefs.closeToTray ? '保留当前连接' : '断开隧道后退出',
              trailing: DropdownButton<bool>(
                value: prefs.closeToTray,
                underline: const SizedBox.shrink(),
                dropdownColor: t.surface2,
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: t.textPrimary),
                items: const [
                  DropdownMenuItem(value: true, child: Text('最小化到托盘')),
                  DropdownMenuItem(value: false, child: Text('断开并退出')),
                ],
                onChanged: (value) {
                  if (value != null && value != prefs.closeToTray) {
                    controller.toggleCloseToTray();
                  }
                },
              ),
            ),
          ),
          const SizedBox(height: 14),
        ],
        _section(context, '内核管理'),
        // Desktop-only core & tray settings (hidden when capabilities don't support them, U01!)
        if (caps.canInstallCore) ...[
          OrbitBox(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                OrbitRowLine(
                  title: 'sing-box 官方内核',
                  subtitle:
                      'v${core.targetVersion} · ${core.targetArch} · 官方校验包 (${(core.downloadSizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB)',
                  trailing: OrbitTag(
                    label: core.verified ? '已校验' : '未安装',
                    warning: !core.verified,
                  ),
                ),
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
                          valueColor: AlwaysStoppedAnimation(t.accentPrimary),
                          minHeight: 4,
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
          const SizedBox(height: 14),
        ] else ...[
          OrbitBox(
            padding: const EdgeInsets.all(16),
            child: Text(
              '移动端模式 · 由系统 VPN 组件接管隧道生命周期',
              style: TextStyle(fontSize: 13, color: t.textSecondary),
            ),
          ),
          const SizedBox(height: 14),
        ],

        _section(context, '诊断与恢复'),
        OrbitBox(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: Column(
            children: [
              OrbitRowLine(
                title: '网络恢复核查',
                subtitle: snap.sessionId != null
                    ? '当前会话正在运行，断开后可重新检查'
                    : snap.recoveryItems.isEmpty
                    ? '未发现未清理的虚拟网卡或路由恢复记录'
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
                      label: '重新检查',
                      compact: true,
                      onPressed: snap.sessionId == null
                          ? controller.recheckRecovery
                          : null,
                    ),
                  ],
                ),
              ),
              OrbitRowLine(
                title: '运行日志',
                subtitle: '查看内存中的脱敏会话事件，默认不自动上传或测速',
                showTopBorder: true,
                trailing: OrbitButton(
                  label: '查看日志',
                  style: OrbitButtonStyle.link,
                  onPressed: () => controller.setPage(NavPage.logs),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        const OrbitBanner(
          tone: OrbitBannerTone.notice,
          message:
              '隐私承诺：默认不上传日志、不做后台测速、不读取剪贴板、不自动连接；本机配置原文及远程地址由 Windows DPAPI 当前用户加密保护。',
        ),
      ],
    );
  }
}

Widget _section(BuildContext context, String title) => Padding(
  padding: const EdgeInsets.only(top: 4, bottom: 8),
  child: Text(
    title,
    style: OrbitFonts.heading(
      context,
      size: 14,
    ).copyWith(color: context.orbit.accentPrimary),
  ),
);
