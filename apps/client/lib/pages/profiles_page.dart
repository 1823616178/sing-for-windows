import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../theme/orbit_theme.dart';
import '../widgets/import_dialogs.dart';
import '../widgets/orbit_ui.dart';

class ProfilesPage extends StatelessWidget {
  const ProfilesPage({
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
    final active = snap.savedProfile;
    final canManualImport =
        !snap.capabilities.canInstallCore && snap.capabilities.supportsTun;

    if (snap.profiles.isEmpty) {
      return Align(
        alignment: Alignment.topLeft,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 920),
          child: OrbitBox(
            padding: const EdgeInsets.all(24),
            borderColor: t.accentPrimaryRing.withValues(alpha: 0.6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const OrbitIconTile(icon: LucideIcons.fileText, lit: true),
                    const SizedBox(width: 10),
                    Text('还没有配置', style: OrbitFonts.heading(context, size: 15)),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  canManualImport
                      ? '可以登录账号获取订阅，也可以直接导入 sing-box JSON 配置。'
                      : '登录账号后将自动拉取并保存订阅配置。',
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.5,
                    color: t.textSecondary,
                  ),
                ),
                const SizedBox(height: 16),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OrbitButton(
                      label: '登录账号获取配置',
                      icon: LucideIcons.userRound,
                      style: OrbitButtonStyle.primary,
                      onPressed: () =>
                          showPortalImportFlow(context, controller),
                    ),
                    if (canManualImport)
                      OrbitButton(
                        label: '导入本地 JSON',
                        icon: LucideIcons.fileUp,
                        onPressed: () =>
                            showLocalConfigImportFlow(context, controller),
                      ),
                    if (canManualImport)
                      OrbitButton(
                        label: '导入订阅 URL',
                        icon: LucideIcons.link,
                        onPressed: () =>
                            showRemoteConfigImportFlow(context, controller),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Align(
      alignment: Alignment.topLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 920),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (canManualImport) ...[
              OrbitBox(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      '手动导入配置',
                      style: TextStyle(fontSize: 12, color: t.textSecondary),
                    ),
                    OrbitButton(
                      label: '本地 JSON',
                      icon: LucideIcons.fileUp,
                      compact: true,
                      onPressed: () =>
                          showLocalConfigImportFlow(context, controller),
                    ),
                    OrbitButton(
                      label: '订阅 URL',
                      icon: LucideIcons.link,
                      compact: true,
                      onPressed: () =>
                          showRemoteConfigImportFlow(context, controller),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
            ],
            OrbitBox(
              child: Column(
                children: [
                  for (int i = 0; i < snap.profiles.length; i++) ...[
                    if (i > 0) Divider(height: 1, color: t.border),
                    _ProfileRow(
                      key: ValueKey(snap.profiles[i].id),
                      profile: snap.profiles[i],
                      canDeactivate:
                          snap.sessionId == null &&
                          snap.operationId == null &&
                          snap.recoveryItems.isEmpty &&
                          snap.phase != ConnectionPhase.disconnecting,
                      onDeactivate: () =>
                          controller.deactivateProfile(snap.profiles[i].id),
                      coreReady: snap.core.verified,
                      install: () => controller.setPage(NavPage.settings),
                      onDetail: () =>
                          showProfileDetailDialog(context, snap.profiles[i]),
                      onActivate: () =>
                          _handleActivate(context, snap.profiles[i], snap),
                      onRefresh: () => showRefreshProfileFlow(
                        context,
                        controller,
                        snap.profiles[i],
                      ),
                      onRollback: () =>
                          controller.rollbackProfile(snap.profiles[i].id),
                      onRename: () => _handleRename(context, snap.profiles[i]),
                      onDelete: () => _handleDelete(context, snap.profiles[i]),
                    ),
                  ],
                ],
              ),
            ),
            if (active != null && snap.runningProfile != null) ...[
              const SizedBox(height: 12),
              OrbitBanner(
                tone: OrbitBannerTone.notice,
                message:
                    '当前连接仍在使用第 ${snap.runningProfile!.revision} 版，已保存第 ${active.revision} 版，${controller.configApplyNotice}。',
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _handleActivate(
    BuildContext context,
    ProfileSummary profile,
    AppSnapshot snap,
  ) async {
    if (profile.isActive) return;
    if (snap.phase.isConnectedOrDegraded) {
      final ok = await showOrbitModal<bool>(
        context: context,
        title: '断开并应用「${profile.name}」？',
        icon: LucideIcons.arrowLeftRight,
        body: Text(
          '当前正在连接中。切换配置会先安全断开并还原网络，切换后需手动点击连接。',
          style: TextStyle(fontSize: 12.5, color: context.orbit.textSecondary),
        ),
        actions: [
          OrbitButton(
            label: '取消',
            onPressed: () => Navigator.of(context).pop(false),
          ),
          OrbitButton(
            label: '断开并应用',
            style: OrbitButtonStyle.primary,
            onPressed: () => Navigator.of(context).pop(true),
          ),
        ],
      );
      if (ok != true) return;
      await controller.activateProfile(profile.id, disconnectIfConnected: true);
    } else {
      await controller.activateProfile(
        profile.id,
        disconnectIfConnected: false,
      );
    }
  }

  Future<void> _handleRename(
    BuildContext context,
    ProfileSummary profile,
  ) async {
    var name = profile.name;
    final newName = await showOrbitModal<String>(
      context: context,
      title: '重命名配置',
      icon: LucideIcons.pencil,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '新名称仅用于本机列表区分，不影响远端配置或节点名称。',
            style: TextStyle(fontSize: 12, color: context.orbit.textSecondary),
          ),
          const SizedBox(height: 10),
          TextFormField(
            initialValue: name,
            onChanged: (value) => name = value,
            onFieldSubmitted: (value) =>
                Navigator.of(context).pop(value.trim()),
            autofocus: true,
            style: TextStyle(fontSize: 13, color: context.orbit.textPrimary),
            cursorColor: context.orbit.accentPrimary,
            decoration: InputDecoration(
              hintText: '输入配置名称',
              filled: true,
              fillColor: context.orbit.appBg,
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 11,
                vertical: 11,
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(5),
                borderSide: BorderSide(color: context.orbit.borderControl),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(5),
                borderSide: BorderSide(
                  color: context.orbit.accentPrimary,
                  width: 1.4,
                ),
              ),
            ),
          ),
        ],
      ),
      actions: [
        OrbitButton(label: '取消', onPressed: () => Navigator.of(context).pop()),
        OrbitButton(
          label: '保存',
          style: OrbitButtonStyle.primary,
          onPressed: () => Navigator.of(context).pop(name.trim()),
        ),
      ],
    );
    if (newName != null && newName.isNotEmpty) {
      await controller.renameProfile(profile.id, newName);
    }
  }

  Future<void> _handleDelete(
    BuildContext context,
    ProfileSummary profile,
  ) async {
    final ok = await showOrbitModal<bool>(
      context: context,
      title: '删除配置「${profile.name}」？',
      icon: LucideIcons.trash2,
      body: Text(
        profile.sourceKind == 'sbm_portal'
            ? '将删除本机保存的账号配置、缓存和登录状态。如需同时通知服务器下线，请先点击右上角「退出登录」。'
            : '将删除本机保存的配置和缓存，不会影响电脑上原来的文件或订阅链接本身。',
        style: TextStyle(fontSize: 12.5, color: context.orbit.textSecondary),
      ),
      actions: [
        OrbitButton(
          label: '取消',
          onPressed: () => Navigator.of(context).pop(false),
        ),
        OrbitButton(
          label: '确认删除',
          style: OrbitButtonStyle.danger,
          onPressed: () => Navigator.of(context).pop(true),
        ),
      ],
    );
    if (ok == true) {
      await controller.deleteProfile(profile.id);
    }
  }
}

class _ProfileRow extends StatelessWidget {
  const _ProfileRow({
    super.key,
    required this.profile,
    required this.canDeactivate,
    required this.onDeactivate,
    required this.coreReady,
    required this.install,
    required this.onDetail,
    required this.onActivate,
    required this.onRefresh,
    required this.onRollback,
    required this.onRename,
    required this.onDelete,
  });

  final ProfileSummary profile;
  final bool canDeactivate, coreReady;
  final OrbitCallback onDeactivate, install;
  final OrbitCallback onDetail;
  final OrbitCallback onActivate;
  final OrbitCallback onRefresh;
  final OrbitCallback onRollback;
  final OrbitCallback onRename;
  final OrbitCallback onDelete;

  IconData _sourceIcon() => switch (profile.sourceKind) {
    'sbm_portal' => LucideIcons.cloud,
    'remote_url' => LucideIcons.globe,
    _ => LucideIcons.fileCode,
  };

  String _sourceBadge() => switch (profile.sourceKind) {
    'sbm_portal' => '账号配置',
    'remote_url' => profile.sourceIsHttp ? 'HTTP 订阅' : 'HTTPS 订阅',
    _ => '本地文件',
  };

  String _updatedText() {
    if (profile.updatedAtMs <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(profile.updatedAtMs);
    String pad(int n) => n.toString().padLeft(2, '0');
    return ' · 更新于 ${pad(dt.month)}-${pad(dt.day)} ${pad(dt.hour)}:${pad(dt.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final sourceLabel = _sourceBadge();
    final sub =
        '${profile.nodeCount} 个节点 · 分流规则 ${profile.stagedRuleCount}/${profile.ruleSetCount} · 第 ${profile.revision} 版'
        '${profile.sourceHost != null ? " · ${profile.sourceHost}" : ""}'
        '${_updatedText()}';

    return Container(
      decoration: BoxDecoration(
        color: profile.isActive
            ? t.accentPrimarySoft.withValues(alpha: 0.06)
            : Colors.transparent,
        border: profile.isActive
            ? Border(left: BorderSide(color: t.accentPrimary, width: 2.5))
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          OrbitInkWell(
            onTap: onDetail,
            mouseCursor: SystemMouseCursors.click,
            hoverColor: t.surface2,
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Row(
                children: [
                  OrbitIconTile(icon: _sourceIcon(), lit: profile.isActive),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              profile.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                                color: t.textPrimary,
                              ),
                            ),
                            if (profile.isActive)
                              const OrbitTag(label: '当前')
                            else if (profile.canActivate &&
                                !profile.checkPassed)
                              const OrbitTag(label: '待检查', warning: true)
                            else if (!profile.canActivate)
                              const OrbitTag(label: '仅保存', warning: true)
                            else
                              const OrbitTag(label: '已保存', muted: true),
                            OrbitTag(label: sourceLabel, muted: true),
                          ],
                        ),
                        const SizedBox(height: 5),
                        Text(
                          sub,
                          style: TextStyle(
                            fontSize: 12,
                            color: t.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Wrap(
                    spacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (!profile.isActive &&
                          profile.canActivate &&
                          profile.checkPassed)
                        OrbitButton(
                          label: '设为当前',
                          style: OrbitButtonStyle.tinted,
                          compact: true,
                          onPressed: onActivate,
                        ),
                      if (!profile.isActive &&
                          profile.canActivate &&
                          !profile.checkPassed)
                        OrbitButton(
                          label: coreReady ? '重新检查' : '安装核心',
                          style: OrbitButtonStyle.tinted,
                          compact: true,
                          onPressed: coreReady ? onRefresh : install,
                        ),
                      OrbitAction(
                        round: true,
                        builder: (run, busy) => PopupMenuButton<String>(
                          enabled: !busy,
                          tooltip: '更多操作',
                          color: t.surface2,
                          icon: Icon(
                            LucideIcons.ellipsis,
                            size: 16,
                            color: t.textSecondary,
                          ),
                          onSelected: (v) {
                            switch (v) {
                              case 'deactivate':
                                run(onDeactivate);
                              case 'detail':
                                run(onDetail);
                              case 'refresh':
                                run(onRefresh);
                              case 'rollback':
                                run(onRollback);
                              case 'rename':
                                run(onRename);
                              case 'delete':
                                run(onDelete);
                            }
                          },
                          itemBuilder: (ctx) => [
                            const PopupMenuItem(
                              value: 'detail',
                              child: _MenuRow(
                                icon: LucideIcons.info,
                                label: '查看详情',
                              ),
                            ),
                            const PopupMenuItem(
                              value: 'refresh',
                              child: _MenuRow(
                                icon: LucideIcons.refreshCw,
                                label: '立即更新',
                              ),
                            ),
                            if (profile.hasRollback)
                              PopupMenuItem(
                                value: 'rollback',
                                child: _MenuRow(
                                  icon: LucideIcons.history,
                                  label:
                                      '恢复上一个可用版 (v${profile.lastGoodRevision})',
                                ),
                              ),
                            const PopupMenuItem(
                              value: 'rename',
                              child: _MenuRow(
                                icon: LucideIcons.pencil,
                                label: '重命名',
                              ),
                            ),
                            if (profile.isActive) ...[
                              const PopupMenuDivider(height: 8),
                              PopupMenuItem(
                                value: 'deactivate',
                                enabled: canDeactivate,
                                child: _MenuRow(
                                  icon: LucideIcons.circleOff,
                                  label: canDeactivate ? '停用配置' : '断开连接后可停用',
                                ),
                              ),
                            ],
                            if (!profile.isActive) ...[
                              const PopupMenuDivider(height: 8),
                              PopupMenuItem(
                                value: 'delete',
                                child: _MenuRow(
                                  icon: LucideIcons.trash2,
                                  label: '删除配置',
                                  danger: true,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          // Integrated quick action bar inside the active profile card
          if (profile.isActive)
            Container(
              padding: const EdgeInsets.fromLTRB(52, 8, 14, 12),
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: t.borderSubtle)),
              ),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OrbitButton(
                    label: '立即更新',
                    icon: LucideIcons.refreshCw,
                    compact: true,
                    onPressed: onRefresh,
                  ),
                  OrbitButton(
                    label: '查看配置详情',
                    icon: LucideIcons.info,
                    compact: true,
                    onPressed: onDetail,
                  ),
                  if (profile.hasRollback)
                    OrbitButton(
                      label: '恢复上一个可用版 (v${profile.lastGoodRevision})',
                      icon: LucideIcons.history,
                      compact: true,
                      onPressed: onRollback,
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _MenuRow extends StatelessWidget {
  const _MenuRow({
    required this.icon,
    required this.label,
    this.danger = false,
  });

  final IconData icon;
  final String label;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final color = danger ? t.error : t.textPrimary;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 14.5, color: danger ? t.error : t.textSecondary),
        const SizedBox(width: 9),
        Text(label, style: TextStyle(fontSize: 12.5, color: color)),
      ],
    );
  }
}
