import 'dart:io';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../bridge/android_vpn_bridge.dart';
import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../theme/orbit_theme.dart';
import 'announcement_widgets.dart';
import 'cap_cat.dart';
import 'import_dialogs.dart';
import 'orbit_ui.dart';
import 'portal_login.dart';

/// Standalone sign-in page for first launch and explicit logout.
class UnauthenticatedWelcomeView extends StatefulWidget {
  const UnauthenticatedWelcomeView({
    super.key,
    required this.uiState,
    required this.controller,
  });

  final ClientUiState uiState;
  final ClientController controller;

  @override
  State<UnauthenticatedWelcomeView> createState() =>
      _UnauthenticatedWelcomeViewState();
}

class _UnauthenticatedWelcomeViewState
    extends State<UnauthenticatedWelcomeView> {
  final ScrollController _scrollController = ScrollController();
  bool _provisioning = false;

  void _setProvisioning(bool active) {
    if (!mounted || _provisioning == active) return;
    setState(() => _provisioning = active);
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final uiState = widget.uiState;
    final controller = widget.controller;
    final snap = uiState.snapshot;

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 720;

        return Stack(
          children: [
            // Subtle Obsidian Gold ambient glow behind the welcome stage
            Positioned.fill(
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: const Alignment(-0.55, -0.55),
                      radius: 1.05,
                      colors: [
                        t.accentPrimary.withValues(alpha: 0.08),
                        Colors.transparent,
                      ],
                    ),
                  ),
                ),
              ),
            ),
            Positioned.fill(
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: const Alignment(0.75, 0.75),
                      radius: 0.9,
                      colors: [
                        t.accentSecondary.withValues(alpha: 0.05),
                        Colors.transparent,
                      ],
                    ),
                  ),
                ),
              ),
            ),
            Positioned.fill(
              child: Scrollbar(
                controller: _scrollController,
                thumbVisibility: true,
                interactive: true,
                child: SingleChildScrollView(
                  controller: _scrollController,
                  primary: false,
                  padding: EdgeInsets.symmetric(
                    horizontal: wide ? 36 : 16,
                    vertical: wide ? 36 : 16,
                  ),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 880),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          PublicAnnouncementsBanner(
                            controller: controller,
                            portalBaseUrl: snap.preferences.portalBaseUrl,
                            dismissedTokens:
                                snap.preferences.dismissedPublicAnnouncements,
                          ),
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
                          if (snap.phase ==
                              ConnectionPhase.recoveryPending) ...[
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
                                    onPressed: () => requestRecoveryCheck(
                                      context,
                                      controller,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 14),
                          ],
                          if (wide)
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  flex: 10,
                                  child: Padding(
                                    padding: const EdgeInsets.only(
                                      top: 8,
                                      right: 28,
                                    ),
                                    child: _BrandColumn(
                                      snap: snap,
                                      controller: controller,
                                      provisioning: _provisioning,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  flex: 11,
                                  child: _AuthCard(
                                    controller: controller,
                                    onProvisioningChanged: _setProvisioning,
                                  ),
                                ),
                              ],
                            )
                          else ...[
                            _CompactBrandHeader(
                              snap: snap,
                              controller: controller,
                              provisioning: _provisioning,
                            ),
                            const SizedBox(height: 16),
                            _AuthCard(
                              controller: controller,
                              onProvisioningChanged: _setProvisioning,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _BrandColumn extends StatelessWidget {
  const _BrandColumn({
    required this.snap,
    required this.controller,
    required this.provisioning,
  });

  final AppSnapshot snap;
  final ClientController controller;
  final bool provisioning;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              width: 60,
              height: 60,
              decoration: BoxDecoration(
                color: t.surface1,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: t.accentPrimaryRing),
                boxShadow: [
                  BoxShadow(
                    color: t.accentPrimary.withValues(alpha: 0.16),
                    blurRadius: 20,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              alignment: Alignment.center,
              child: Image.asset(
                'assets/chengliu.png',
                width: 44,
                height: 44,
                filterQuality: FilterQuality.medium,
                excludeFromSemantics: true,
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text('澄流', style: OrbitFonts.heading(context, size: 26)),
                      const SizedBox(width: 8),
                      OrbitTag(label: 'v${snap.appVersion}', muted: true),
                    ],
                  ),
                  Text(
                    Platform.isAndroid
                        ? '轻巧安全的 Android 代理客户端'
                        : (Platform.isMacOS
                              ? '轻巧安全的 macOS 代理客户端'
                              : '轻巧安全的 Windows 代理客户端'),
                    style: TextStyle(fontSize: 12.5, color: t.textSecondary),
                  ),
                ],
              ),
            ),
          ],
        ),
        Align(
          alignment: Alignment.center,
          child: CapCat(size: 164, starting: provisioning),
        ),
        Container(
          width: 40,
          height: 2,
          decoration: BoxDecoration(
            color: t.accentPrimary,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(height: 14),
        Text(
          '欢迎使用澄流。登录账号后将自动拉取并保存订阅配置，开箱即用。',
          style: TextStyle(fontSize: 13, height: 1.65, color: t.textSecondary),
        ),
        const SizedBox(height: 22),
        const _FeatureItem(
          icon: LucideIcons.shieldCheck,
          title: '安全可靠',
          subtitle: '自动检查配置安全，分流规则本地缓存，登录状态在本机加密保存',
        ),
        const SizedBox(height: 14),
        const _FeatureItem(
          icon: LucideIcons.zap,
          title: '多协议与一键测速',
          subtitle: '支持主流高速代理协议，一键测延迟并切换到更快的节点',
        ),
        const SizedBox(height: 14),
        const _FeatureItem(
          icon: LucideIcons.hardDrive,
          title: '本机故障记录',
          subtitle: '仅在本机保存最近 20 次启动失败记录，方便排查问题，可随时清空',
        ),
        if (snap.capabilities.canInstallCore) ...[
          const SizedBox(height: 24),
          _CoreStatusPill(snap: snap, controller: controller),
        ],
        if (Platform.isAndroid) ...[
          const SizedBox(height: 24),
          const _AndroidRuntimeCard(),
        ],
      ],
    );
  }
}

class _CompactBrandHeader extends StatelessWidget {
  const _CompactBrandHeader({
    required this.snap,
    required this.controller,
    required this.provisioning,
  });

  final AppSnapshot snap;
  final ClientController controller;
  final bool provisioning;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: t.surface1,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: t.accentPrimaryRing),
              ),
              alignment: Alignment.center,
              child: Image.asset(
                'assets/chengliu.png',
                width: 32,
                height: 32,
                filterQuality: FilterQuality.medium,
                excludeFromSemantics: true,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text('澄流', style: OrbitFonts.heading(context, size: 20)),
                      const SizedBox(width: 8),
                      OrbitTag(label: 'v${snap.appVersion}', muted: true),
                    ],
                  ),
                  Text(
                    '登录账号自动拉取并保存订阅配置',
                    style: TextStyle(fontSize: 12, color: t.textSecondary),
                  ),
                ],
              ),
            ),
          ],
        ),
        Center(child: CapCat(size: 78, starting: provisioning)),
        if (snap.capabilities.canInstallCore && !snap.core.verified) ...[
          const SizedBox(height: 12),
          _CoreStatusPill(snap: snap, controller: controller),
        ],
        if (Platform.isAndroid) ...[
          const SizedBox(height: 12),
          const _AndroidRuntimeCard(),
        ],
      ],
    );
  }
}

class _AndroidRuntimeCard extends StatefulWidget {
  const _AndroidRuntimeCard();

  @override
  State<_AndroidRuntimeCard> createState() => _AndroidRuntimeCardState();
}

class _AndroidRuntimeCardState extends State<_AndroidRuntimeCard> {
  final AndroidVpnBridge _bridge = AndroidVpnBridge();
  AndroidVpnStatus? _status;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _refresh();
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

  Future<void> _requestPermission() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _bridge.requestPermission();
      final status = await _bridge.status();
      if (mounted) setState(() => _status = status);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final status = _status;
    final runtimeReady = status?.runtimeAvailable == true;
    final permissionReady = status?.vpnPermission == true;
    final title = runtimeReady ? 'Android 运行时已加载' : 'Android 运行时待检查';
    final message = status == null
        ? '正在读取 libbox 和 VPN 权限状态…'
        : runtimeReady
        ? '官方 sing-box libbox ${status.runtimeVersion.isEmpty ? '' : 'v${status.runtimeVersion}'} 已随 APK 加载。${permissionReady ? 'VPN 权限已授权。' : '还需要授权 VPN。'}'
        : '未能加载 Android libbox。请重新检查 APK 架构和运行时文件。';
    final color = runtimeReady ? t.accentSecondary : t.warning;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: runtimeReady ? t.accentSecondarySoft : t.accentPrimarySoft,
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: color.withValues(alpha: 0.32)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                runtimeReady ? LucideIcons.circleCheck : LucideIcons.smartphone,
                size: 16,
                color: color,
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: color,
                  ),
                ),
              ),
              if (_busy)
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 1.8,
                    color: color,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 5),
          Text(
            message,
            style: TextStyle(
              fontSize: 11.5,
              height: 1.45,
              color: t.textSecondary,
            ),
          ),
          const SizedBox(height: 9),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OrbitButton(
                label: '检查运行时',
                compact: true,
                onPressed: _busy ? null : _refresh,
              ),
              OrbitButton(
                label: permissionReady ? 'VPN 已授权' : '授权 VPN',
                compact: true,
                style: OrbitButtonStyle.secondary,
                onPressed: _busy || permissionReady ? null : _requestPermission,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _FeatureItem extends StatelessWidget {
  const _FeatureItem({
    required this.icon,
    required this.title,
    required this.subtitle,
  });

  final IconData icon;
  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: OrbitIconTile(icon: icon, lit: true),
        ),
        const SizedBox(width: 11),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: t.textPrimary,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style: TextStyle(
                  fontSize: 12,
                  height: 1.45,
                  color: t.textMuted,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _CoreStatusPill extends StatelessWidget {
  const _CoreStatusPill({required this.snap, required this.controller});

  final AppSnapshot snap;
  final ClientController controller;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final verified = snap.core.verified;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: verified ? t.accentSecondarySoft : t.accentPrimarySoft,
        borderRadius: BorderRadius.circular(7),
        border: Border.all(
          color: verified
              ? t.accentSecondary.withValues(alpha: 0.32)
              : t.accentPrimaryRing,
        ),
      ),
      child: Row(
        children: [
          Icon(
            verified ? LucideIcons.circleCheck : LucideIcons.cpu,
            size: 16,
            color: verified ? t.accentSecondary : t.warning,
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  verified
                      ? '代理核心 v${snap.core.targetVersion} 已就绪'
                      : '尚未安装代理核心（sing-box）',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: verified ? t.accentSecondary : t.warning,
                  ),
                ),
                if (!verified)
                  Text(
                    snap.core.bundled
                        ? '安装包已内置核心，前往设置页即可离线一键恢复'
                        : '可先登录自动拉取配置，连接前再去设置页一键安装即可',
                    style: TextStyle(fontSize: 11.5, color: t.textSecondary),
                  ),
              ],
            ),
          ),
          if (!verified) ...[
            const SizedBox(width: 8),
            OrbitButton(
              label: snap.core.bundled ? '前往恢复' : '前往安装',
              compact: true,
              style: OrbitButtonStyle.secondary,
              onPressed: () => controller.setPage(NavPage.settings),
            ),
          ],
        ],
      ),
    );
  }
}

class _AuthCard extends StatelessWidget {
  const _AuthCard({
    required this.controller,
    required this.onProvisioningChanged,
  });

  final ClientController controller;
  final ValueChanged<bool> onProvisioningChanged;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return Container(
      decoration: BoxDecoration(
        color: t.surface1,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: t.accentPrimaryRing.withValues(alpha: 0.7)),
        boxShadow: const [
          BoxShadow(
            color: Color(0x70000000),
            blurRadius: 26,
            offset: Offset(0, 12),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Top subtle Obsidian Gold hairline bar
          Container(
            height: 2,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [
                  t.accentPrimary.withValues(alpha: 0.25),
                  t.accentPrimary,
                  t.accentSecondary.withValues(alpha: 0.65),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(22, 18, 22, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      LucideIcons.userRound,
                      size: 16,
                      color: t.accentPrimary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '账号登录',
                        style: OrbitFonts.heading(context, size: 16),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                PortalLoginForm(
                  controller: controller,
                  compactHeader: true,
                  onProvisioningChanged: onProvisioningChanged,
                  onPreviewReady: (preview) => completeImportPreviewFlow(
                    context,
                    controller,
                    preview,
                    showErrorToast: false,
                  ),
                ),
                if (controller.currentSnapshot.profiles.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  OrbitButton(
                    label: '使用已有配置',
                    icon: LucideIcons.folderOpen,
                    expand: true,
                    onPressed: () => controller.setPage(NavPage.profiles),
                  ),
                ],
                if (Platform.isAndroid) ...[
                  const SizedBox(height: 12),
                  Text(
                    '也可以直接导入 sing-box JSON，Android 会自动接入 TUN 服务。',
                    style: TextStyle(fontSize: 11.5, color: t.textSecondary),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OrbitButton(
                        label: '导入本地 JSON',
                        icon: LucideIcons.fileUp,
                        compact: true,
                        onPressed: () =>
                            showLocalConfigImportFlow(context, controller),
                      ),
                      OrbitButton(
                        label: '导入订阅 URL',
                        icon: LucideIcons.link,
                        compact: true,
                        onPressed: () =>
                            showRemoteConfigImportFlow(context, controller),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
