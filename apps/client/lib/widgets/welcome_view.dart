import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../theme/orbit_theme.dart';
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
                                    onPressed: () =>
                                        requestRecoveryCheck(context, controller),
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
                    '轻巧安全的 Windows 代理客户端',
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
          '欢迎使用澄流。登录账号即可自动同步节点和流量额度，也可以导入自己的配置文件或订阅链接。',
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
                    '登录账号同步节点，或导入本地配置',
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
      ],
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
                        : '可先登录预览配置，连接前再去设置页一键安装即可',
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
                  onPreviewReady: (preview) {
                    completeImportPreviewFlow(context, controller, preview);
                  },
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
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(child: Divider(height: 1, color: t.border)),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      child: Text(
                        '或导入其他配置',
                        style: TextStyle(fontSize: 11.5, color: t.textMuted),
                      ),
                    ),
                    Expanded(child: Divider(height: 1, color: t.border)),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: OrbitButton(
                        label: '本地配置文件',
                        icon: LucideIcons.fileCode,
                        compact: true,
                        onPressed: () =>
                            importFromLocalFileFlow(context, controller),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OrbitButton(
                        label: '订阅链接导入',
                        icon: LucideIcons.globe,
                        compact: true,
                        onPressed: () => importFromUrlFlow(context, controller),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
