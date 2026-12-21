import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

String formatUpdateBytes(int? bytes) {
  if (bytes == null || bytes <= 0) return '—';
  if (bytes >= 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  if (bytes >= 1024) {
    return '${(bytes / 1024).toStringAsFixed(0)} KB';
  }
  return '$bytes B';
}

String formatPublishedAt(String? raw) {
  if (raw == null || raw.trim().isEmpty) return '—';
  final parsed = DateTime.tryParse(raw)?.toLocal();
  if (parsed == null) return raw;
  String two(int n) => n.toString().padLeft(2, '0');
  return '${parsed.year}-${two(parsed.month)}-${two(parsed.day)} '
      '${two(parsed.hour)}:${two(parsed.minute)}';
}

/// Modal directing users to manually download a specific release from GitHub Releases.
Future<void> showManualUpdateDialog(
  BuildContext context,
  ClientController controller,
) {
  return showOrbitModal<void>(
    context: context,
    title: '手动更新',
    icon: LucideIcons.download,
    body: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '手动更新请自行前往 $defaultReleasePageUrl 下载对应的版本',
          style: TextStyle(
            fontSize: 13,
            height: 1.55,
            color: context.orbit.textPrimary,
          ),
        ),
        const SizedBox(height: 12),
        OrbitBox(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          backgroundColor: context.orbit.appBg,
          child: SelectableText(
            defaultReleasePageUrl,
            style: OrbitFonts.mono(
              context,
              size: 12,
              color: context.orbit.accentPrimary,
            ),
          ),
        ),
      ],
    ),
    actions: [
      OrbitButton(label: '关闭', onPressed: () => Navigator.of(context).pop()),
      OrbitButton(
        label: '复制链接',
        icon: LucideIcons.copy,
        onPressed: () async {
          await Clipboard.setData(
            const ClipboardData(text: defaultReleasePageUrl),
          );
          controller.showToast('已复制发布页链接');
        },
      ),
      OrbitButton(
        label: '前往下载页',
        icon: LucideIcons.externalLink,
        style: OrbitButtonStyle.primary,
        onPressed: () async {
          await controller.openReleasePage();
          if (context.mounted) Navigator.of(context).pop();
        },
      ),
    ],
  );
}

/// Interactive Obsidian Gold modal for checking, reviewing release notes,
/// downloading the verified MSI package, and handing off to Windows Installer.
Future<void> showAppUpdateDialog(
  BuildContext context, {
  Future<void> Function()? onExitForUpdate,
}) {
  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierColor: Colors.black.withValues(alpha: 0.62),
    builder: (ctx) => _AppUpdateModal(onExitForUpdate: onExitForUpdate),
  );
}

class _AppUpdateModal extends ConsumerStatefulWidget {
  const _AppUpdateModal({this.onExitForUpdate});

  final Future<void> Function()? onExitForUpdate;

  @override
  ConsumerState<_AppUpdateModal> createState() => _AppUpdateModalState();
}

class _AppUpdateModalState extends ConsumerState<_AppUpdateModal> {
  bool _launchingInstaller = false;

  Future<void> _installNow(ClientController ctrl) async {
    if (_launchingInstaller || ctrl.stoppingForExit) return;
    final exitForUpdate = widget.onExitForUpdate;
    final isDesktop = ctrl.currentSnapshot.capabilities.canInstallCore;
    var handedOff = false;
    setState(() => _launchingInstaller = true);
    try {
      if (isDesktop) {
        final reason = await ctrl.prepareForExit();
        if (!mounted) return;
        if (reason != null) {
          ctrl.showToast('暂不能升级。$reason');
          return;
        }
      } else if (ctrl.currentSnapshot.phase.isConnectedOrDegraded) {
        await ctrl.disconnectActive();
        if (!mounted) return;
      }
      final launched = await ctrl.launchAppUpdateInstaller();
      if (!launched) return;
      // Once MSI is running, the desktop host owns exit even if the route
      // was removed while the bridge was rechecking the installer.
      if (isDesktop && exitForUpdate != null) {
        await exitForUpdate();
        handedOff = true;
      }
      if (mounted && ModalRoute.of(context)?.isCurrent == true) {
        Navigator.of(context).pop();
      }
    } finally {
      if (isDesktop && !handedOff) ctrl.resumeAfterExitCancelled();
      if (mounted) setState(() => _launchingInstaller = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_launchingInstaller,
    child: _buildDialog(context),
  );

  Widget _buildDialog(BuildContext context) {
    final t = context.orbit;
    final uiState = ref.watch(clientControllerProvider);
    final ctrl = ref.read(clientControllerProvider.notifier);
    final snap = uiState.snapshot;
    final update = snap.appUpdate;
    final busy =
        uiState.checkingUpdate ||
        uiState.downloadingUpdate ||
        _launchingInstaller;

    final tagInfo = switch (update.status) {
      UpdateCheckStatus.downloaded => ('安装包已就绪', false, false),
      UpdateCheckStatus.updateAvailable => ('发现新版本', true, false),
      UpdateCheckStatus.upToDate => ('已是最新', false, false),
      UpdateCheckStatus.error => ('检查失败', false, true),
      UpdateCheckStatus.idle => ('未检查', false, false),
    };

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Container(
          decoration: BoxDecoration(
            color: t.surface1,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: t.accentPrimaryRing),
            boxShadow: const [
              BoxShadow(
                color: Color(0xAA000000),
                blurRadius: 28,
                offset: Offset(0, 14),
              ),
            ],
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Header
              Container(
                color: t.surfaceChrome,
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 11,
                ),
                child: Row(
                  children: [
                    Icon(
                      LucideIcons.arrowUpCircle,
                      size: 17,
                      color: t.accentPrimary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '应用更新',
                        style: OrbitFonts.heading(context, size: 15),
                      ),
                    ),
                    OrbitTag(
                      label: tagInfo.$1,
                      warning: tagInfo.$2,
                      error: tagInfo.$3,
                      muted: update.status == UpdateCheckStatus.idle,
                    ),
                    const SizedBox(width: 6),
                    OrbitIconButton(
                      tooltip: '关闭',
                      onPressed: busy
                          ? null
                          : () => Navigator.of(context).pop(),
                      icon: Icon(
                        LucideIcons.x,
                        size: 16,
                        color: t.textSecondary,
                      ),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 28,
                        minHeight: 28,
                      ),
                    ),
                  ],
                ),
              ),
              Divider(height: 1, thickness: 1, color: t.borderSubtle),
              // Body
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      OrbitBox(
                        padding: const EdgeInsets.all(14),
                        backgroundColor: t.appBg,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Text(
                                  update.latestVersion != null
                                      ? 'v${update.currentVersion}  →  v${update.latestVersion}'
                                      : '当前版本 v${update.currentVersion}',
                                  style: OrbitFonts.mono(
                                    context,
                                    size: 14,
                                    color: update.hasUpdate
                                        ? t.accentPrimary
                                        : t.textPrimary,
                                  ),
                                ),
                                if (update.publishedAt != null)
                                  OrbitTag(
                                    label: formatPublishedAt(
                                      update.publishedAt,
                                    ),
                                    muted: true,
                                  ),
                              ],
                            ),
                            if (update.message != null) ...[
                              const SizedBox(height: 6),
                              Text(
                                update.message!,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color:
                                      update.status == UpdateCheckStatus.error
                                      ? t.error
                                      : t.textSecondary,
                                ),
                              ),
                            ],
                            if (update.assetName != null) ...[
                              const SizedBox(height: 10),
                              Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                children: [
                                  OrbitTag(
                                    icon: LucideIcons.package,
                                    label: update.assetName!,
                                    muted: true,
                                  ),
                                  if (update.assetSizeBytes != null)
                                    OrbitTag(
                                      label: formatUpdateBytes(
                                        update.assetSizeBytes,
                                      ),
                                      muted: true,
                                    ),
                                  if (update.assetSha256 != null &&
                                      update.assetSha256!.length >= 12)
                                    OrbitTag(
                                      icon: LucideIcons.fingerprintPattern,
                                      label:
                                          'SHA-256 ${update.assetSha256!.substring(0, 12)}…',
                                      muted: true,
                                    ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                      if (uiState.updateProgress != null) ...[
                        const SizedBox(height: 14),
                        Text(
                          uiState.updateProgress!.label,
                          style: TextStyle(
                            fontSize: 12,
                            color: t.accentSecondary,
                          ),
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
                      if (update.releaseNotes != null &&
                          update.releaseNotes!.trim().isNotEmpty) ...[
                        const SizedBox(height: 14),
                        Text(
                          '版本说明',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: t.textSecondary,
                          ),
                        ),
                        const SizedBox(height: 6),
                        OrbitBox(
                          padding: const EdgeInsets.all(12),
                          backgroundColor: t.appBg,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxHeight: 200),
                            child: SingleChildScrollView(
                              child: SelectableText(
                                update.releaseNotes!,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  height: 1.5,
                                  color: t.textPrimary,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                      if (update.isDownloaded) ...[
                        const SizedBox(height: 12),
                        OrbitBanner(
                          tone: OrbitBannerTone.notice,
                          message: snap.capabilities.canInstallCore
                              ? (snap.phase.isConnectedOrDegraded
                                    ? '澄流会先断开代理并还原网络，启动安装向导后自动退出。Windows 可能会请求管理员授权。'
                                    : '启动安装向导后，澄流会自动退出。Windows 可能会请求管理员授权。')
                              : (snap.phase.isConnectedOrDegraded
                                    ? '澄流会先断开当前 VPN 代理，随后拉起 Android 系统安装程序完成升级。'
                                    : '点击后将拉起 Android 系统安装程序，按提示完成升级。'),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              Divider(height: 1, thickness: 1, color: t.borderSubtle),
              // Footer actions
              Container(
                color: t.surfaceChrome,
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 11,
                ),
                child: Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OrbitButton(
                      label: '手动更新',
                      icon: LucideIcons.externalLink,
                      style: OrbitButtonStyle.link,
                      onPressed: _launchingInstaller
                          ? null
                          : () => showManualUpdateDialog(context, ctrl),
                    ),
                    OrbitButton(
                      label: uiState.checkingUpdate ? '检查中…' : '重新检查',
                      icon: LucideIcons.refreshCw,
                      onPressed: busy ? null : () => ctrl.checkAppUpdate(),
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
                        onPressed: busy ? null : ctrl.downloadAppUpdate,
                      )
                    else if (update.isDownloaded)
                      OrbitButton(
                        label: _launchingInstaller
                            ? '正在启动安装…'
                            : (snap.phase.isConnectedOrDegraded
                                  ? '断开并安装更新'
                                  : '立即安装更新'),
                        icon: LucideIcons.rocket,
                        style: OrbitButtonStyle.primary,
                        onPressed: busy ? null : () => _installNow(ctrl),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
