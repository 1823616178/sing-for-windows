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
                  '从 SBM 账号获取授权配置，或导入本地 sing-box JSON 与远程订阅链接。所有配置均先预览校验再保存。',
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
            OrbitBox(
              child: Column(
                children: [
                  for (int i = 0; i < snap.profiles.length; i++) ...[
                    if (i > 0) Divider(height: 1, color: t.border),
                    _ProfileRow(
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
                    '当前连接仍使用 v${snap.runningProfile!.revision}，已保存的 v${active.revision} 将在下次连接时生效。',
              ),
            ],
            if (active != null &&
                (active.sourceIsHttp || active.hasHttpRules)) ...[
              const SizedBox(height: 12),
              OrbitBanner(
                tone: OrbitBannerTone.warning,
                title: '当前配置包含 HTTP 来源',
                message:
                    '${active.sourceIsHttp ? "配置来源" : ""}${active.sourceIsHttp && active.hasHttpRules ? "和 " : ""}${active.hasHttpRules ? "${active.ruleSources.where((r) => r.isRemote && r.isHttp).length} 个规则集" : ""}使用明文传输。当前版本已固定为本地快照，后续更新需重新预览确认。',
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
          '当前处于连接状态。应用新配置前将先断开现有隧道并核查网络恢复，不会自动重新连接。',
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
            ? '将删除本地配置、快照和登录令牌。若需撤销中心会话，请先退出登录。'
            : '删除后会移除本地保存的版本、规则快照关联与首选节点，原本地文件及远端资源保持不变。',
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
  final VoidCallback onDeactivate, install;
  final VoidCallback onDetail;
  final VoidCallback onActivate;
  final VoidCallback onRefresh;
  final VoidCallback onRollback;
  final VoidCallback onRename;
  final VoidCallback onDelete;

  IconData _sourceIcon() => switch (profile.sourceKind) {
    'sbm_portal' => LucideIcons.cloud,
    'remote_url' => LucideIcons.globe,
    _ => LucideIcons.fileCode,
  };

  (String, bool) _sourceBadge() => switch (profile.sourceKind) {
    'sbm_portal' => ('SBM 门户', false),
    'remote_url' => (
      profile.sourceIsHttp ? 'HTTP 订阅' : 'HTTPS 订阅',
      profile.sourceIsHttp,
    ),
    _ => ('本地文件', false),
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
    final (sourceLabel, sourceWarn) = _sourceBadge();
    final sub =
        '${profile.nodeCount} 节点 · 规则快照 ${profile.stagedRuleCount}/${profile.ruleSetCount} · v${profile.revision}'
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
          InkWell(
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
                              const OrbitTag(label: '待内核检查', warning: true)
                            else if (!profile.canActivate)
                              const OrbitTag(label: '仅保存', warning: true)
                            else
                              const OrbitTag(label: '已保存', muted: true),
                            OrbitTag(
                              label: sourceLabel,
                              muted: !sourceWarn,
                              warning: sourceWarn,
                            ),
                            if (profile.hasHttpRules)
                              const OrbitTag(label: '含 HTTP 规则', warning: true),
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
                          label: coreReady ? '重新检查' : '安装内核',
                          style: OrbitButtonStyle.tinted,
                          compact: true,
                          onPressed: coreReady ? onRefresh : install,
                        ),
                      PopupMenuButton<String>(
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
                              onDeactivate();
                            case 'detail':
                              onDetail();
                            case 'refresh':
                              onRefresh();
                            case 'rollback':
                              onRollback();
                            case 'rename':
                              onRename();
                            case 'delete':
                              onDelete();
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
                              label: '预览更新',
                            ),
                          ),
                          if (profile.hasRollback)
                            PopupMenuItem(
                              value: 'rollback',
                              child: _MenuRow(
                                icon: LucideIcons.history,
                                label: '恢复上一成功版 (v${profile.lastGoodRevision})',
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
                                label: canDeactivate ? '取消选用' : '断开后可取消选用',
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
                    label: '预览更新',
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
                      label: '恢复上一成功版 (v${profile.lastGoodRevision})',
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
