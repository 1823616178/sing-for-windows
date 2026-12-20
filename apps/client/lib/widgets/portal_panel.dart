import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../models/portal.dart';
import '../state/client_controller.dart';
import '../state/portal_controller.dart';
import '../theme/orbit_theme.dart';
import 'import_dialogs.dart';
import 'orbit_ui.dart';
import 'portal_account.dart';

class PortalPanel extends ConsumerStatefulWidget {
  const PortalPanel({super.key, required this.profile, this.showNodes = false});
  final ProfileSummary profile;
  final bool showNodes;

  @override
  ConsumerState<PortalPanel> createState() => _PortalPanelState();
}

class _PortalPanelState extends ConsumerState<PortalPanel> {
  bool? _userNodesExpanded;

  @override
  Widget build(BuildContext context) {
    final profile = widget.profile;
    final showNodes = widget.showNodes;
    final state = ref.watch(portalProvider);
    final controller = ref.read(clientControllerProvider.notifier);
    final data = state.data;
    final t = context.orbit;
    final detail = TextStyle(color: t.textSecondary, fontSize: 12);
    final last = state.synced;
    final pending = state.update == PortalUpdate.review;
    final local = ref.watch(
      clientControllerProvider.select((s) => s.snapshot.activeProfile),
    );
    final tags = <String, NodeSummary>{
      if (local?.id == profile.id)
        for (final node in local!.nodes) node.tag: node,
    };
    bool linkedNode(PortalNode node) {
      final match = tags[node.outbound];
      return match != null && node.matches(match.tag, match.portalProfileId);
    }
    final recommended = data?.recommendedNode;
    final published =
        data?.nodes.where((n) => n.ready && data.inScope(n)).toList() ?? [];
    final mismatch =
        profile.isActive &&
        data != null &&
        (published.length != tags.length ||
            published.any(
              (n) => n.outbound != null && !linkedNode(n),
            ));
    final hasUnreadyNodes = data?.nodes.any((n) => !n.ready) ?? false;
    final nodesExpanded =
        _userNodesExpanded ?? (mismatch || hasUnreadyNodes || local == null);

    final running = ref.watch(
      clientControllerProvider.select(
        (ui) => ui.snapshot.runningProfile?.revision,
      ),
    );
    final status = state.busy
        ? '同步中…'
        : switch (state.update) {
            PortalUpdate.unchanged => '配置已是最新',
            PortalUpdate.saved => '配置已更新',
            PortalUpdate.review => '配置有更新',
            null => '',
          };
    final signedOutManually =
        state.expired && (state.message?.contains('退出') ?? false);

    return OrbitBox(
      padding: const EdgeInsets.all(14),
      borderColor: state.expired
          ? t.border
          : (pending ? t.accentPrimaryRing : t.border),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Header row
          Wrap(
            spacing: 10,
            runSpacing: 8,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  OrbitIconTile(
                    icon: showNodes
                        ? LucideIcons.server
                        : LucideIcons.userRound,
                    lit: !state.expired,
                  ),
                  const SizedBox(width: 10),
                  Flexible(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              showNodes
                                  ? '账号可用节点'
                                  : '账号 · ${data?.title ?? profile.name}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: OrbitFonts.heading(context, size: 14.5),
                            ),
                            if (state.expired)
                              OrbitTag(
                                label: signedOutManually ? '已退出' : '登录已过期',
                                muted: signedOutManually,
                                warning: !signedOutManually,
                              )
                            else if (showNodes && data != null)
                              OrbitTag(
                                label:
                                    '${data.appliedCount} / ${data.enabledCount} 已生效',
                                warning: mismatch || hasUnreadyNodes,
                              ),
                          ],
                        ),
                        if (!state.expired && !showNodes && last != null)
                          Text(
                            '账号同步于 ${PortalOverview.dateText(last)}',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: t.textMuted,
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (showNodes && data != null && data.nodes.isNotEmpty)
                    OrbitButton(
                      compact: true,
                      style: OrbitButtonStyle.link,
                      icon: nodesExpanded
                          ? LucideIcons.chevronUp
                          : LucideIcons.chevronDown,
                      label: nodesExpanded ? '收起明细' : '展开明细',
                      onPressed: () =>
                          setState(() => _userNodesExpanded = !nodesExpanded),
                    ),
                  if (state.expired)
                    OrbitButton(
                      label: '重新登录',
                      icon: LucideIcons.logIn,
                      style: OrbitButtonStyle.primary,
                      compact: true,
                      onPressed: () => showPortalImportFlow(
                        context,
                        controller,
                        profile: profile,
                      ),
                    )
                  else
                    OrbitButton(
                      compact: true,
                      label: '同步',
                      icon: LucideIcons.refreshCw,
                      onPressed: state.busy
                          ? null
                          : ref.read(portalProvider.notifier).refresh,
                    ),
                ],
              ),
            ],
          ),

          // Expired / signed-out reassurance panel
          if (state.expired) ...[
            const SizedBox(height: 10),
            OrbitBanner(
              tone: signedOutManually
                  ? OrbitBannerTone.notice
                  : OrbitBannerTone.warning,
              message:
                  '${state.message ?? "当前登录已过期。"} 已保存的节点配置和当前连接不会中断，重新登录后即可继续自动同步。',
            ),
          ],

          // Overview account quota & metadata
          if (data != null && !showNodes) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: t.appBg,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: t.borderSubtle),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    spacing: 12,
                    runSpacing: 6,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Wrap(
                        spacing: 12,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            data.unlimited
                                ? '流量不限'
                                : '剩余 ${PortalOverview.bytes(data.remaining!)}',
                            style: OrbitFonts.heading(
                              context,
                              size: 17,
                            ).copyWith(color: t.accentPrimary),
                          ),
                          Text(
                            '本期已用 ${PortalOverview.bytes(data.used)}${data.unlimited ? "" : " / ${PortalOverview.bytes(data.limit)}"}',
                            style: detail,
                          ),
                        ],
                      ),
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (data.usage != null)
                            Text(
                              '${data.usagePercent}%',
                              style: OrbitFonts.mono(
                                context,
                                size: 11.5,
                                weight: FontWeight.w600,
                                color: data.usage! >= 0.9
                                    ? t.warning
                                    : t.textSecondary,
                              ),
                            ),
                          OrbitButton(
                            compact: true,
                            icon: LucideIcons.server,
                            label:
                                '可用节点 ${data.readyCount}/${data.enabledCount}',
                            style: OrbitButtonStyle.link,
                            onPressed: () => controller.setPage(NavPage.nodes),
                          ),
                        ],
                      ),
                    ],
                  ),
                  if (!data.unlimited) ...[
                    const SizedBox(height: 8),
                    LinearProgressIndicator(
                      value: data.usage,
                      minHeight: 5,
                      color: data.usage! >= 0.98
                          ? t.error
                          : data.usage! >= 0.88
                          ? t.warning
                          : t.accentPrimary,
                      backgroundColor: t.surface2,
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      _MetaPill(
                        icon: LucideIcons.calendar,
                        text: data.expires == null
                            ? '长期有效'
                            : '到期 ${PortalOverview.dateText(data.expires!)}',
                      ),
                      if (data.periodEnd != null)
                        _MetaPill(
                          icon: LucideIcons.clock,
                          text:
                              '本期结束 ${PortalOverview.dateText(data.periodEnd!)}',
                        ),
                      if (data.groups.isNotEmpty)
                        _MetaPill(
                          icon: LucideIcons.users,
                          text: '用户组 ${data.groups.join("、")}',
                        ),
                    ],
                  ),
                  if (data.supportsRouting) ...[
                    const SizedBox(height: 10),
                    Divider(height: 1, color: t.borderSubtle),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Icon(
                              LucideIcons.gitFork,
                              size: 13,
                              color: t.accentPrimary,
                            ),
                            Text(
                              '${profile.isActive && running != null ? '已保存分流（重连生效）' : '分流方式'} · ${data.routingDisplayLabel}',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                                color: t.textPrimary,
                              ),
                            ),
                            OrbitTag(
                              label: data.rulesReady ? '分流规则可用' : '分流规则未就绪',
                              muted: data.rulesReady,
                              warning: !data.rulesReady,
                            ),
                          ],
                        ),
                        if (data.rulesManifest != null &&
                            data.rulesManifest!.files.isNotEmpty)
                          OrbitButton(
                            compact: true,
                            style: OrbitButtonStyle.link,
                            icon: LucideIcons.listChecks,
                            label: '规则明细',
                            onPressed: () => _showRulesManifestDialog(
                              context,
                              data.rulesManifest!,
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final opt in [
                          (null, '默认分流', true),
                          ('cn', '智能分流', data.rulesReady),
                          ('global', '全局代理', true),
                          ('direct', '全局直连', true),
                        ])
                          OrbitButton(
                            label: opt.$2,
                            compact: true,
                            style: data.selectedRouting == opt.$1
                                ? OrbitButtonStyle.tinted
                                : OrbitButtonStyle.secondary,
                            onPressed: state.busy || !opt.$3
                                ? null
                                : () async {
                                    if (data.selectedRouting == opt.$1) return;
                                    await showPortalRoutingSwitchFlow(
                                      context,
                                      controller,
                                      profile,
                                      routing: opt.$1,
                                    );
                                  },
                          ),
                      ],
                    ),
                    if (!data.rulesReady) ...[
                      const SizedBox(height: 6),
                      Text(
                        '服务器尚未准备好分流规则，暂不可切换为「智能分流」。',
                        style: TextStyle(fontSize: 11.5, color: t.textMuted),
                      ),
                    ],
                  ],
                ],
              ),
            ),
          ],

          // Nodes page authorized nodes section
          if (data != null && showNodes) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  '当前可用 ${data.readyCount} / ${data.enabledCount} · ${profile.isActive ? '在下方点击任意节点即可切换' : '启用此配置后可切换节点'}',
                  style: detail,
                ),
                if (data.server != null) ...[
                  OrbitTag(label: '仅此地区 · ${data.server!}', muted: true),
                  OrbitButton(
                    label: '恢复全部地区',
                    compact: true,
                    onPressed: state.busy
                        ? null
                        : () => showPortalScopeFlow(
                            context,
                            controller,
                            profile,
                            null,
                          ),
                  ),
                ],
              ],
            ),
            if (mismatch) ...[
              const SizedBox(height: 8),
              OrbitBanner(
                tone: OrbitBannerTone.warning,
                message: '服务器上的节点列表与本机不同，建议点击「立即更新」同步最新节点。',
                trailing: data.downloadable
                    ? OrbitButton(
                        compact: true,
                        label: '立即更新',
                        style: OrbitButtonStyle.tinted,
                        onPressed: () => showRefreshProfileFlow(
                          context,
                          controller,
                          profile,
                        ),
                      )
                    : null,
              ),
            ],
            if (nodesExpanded && data.nodes.isNotEmpty) ...[
              const SizedBox(height: 10),
              Container(
                constraints: const BoxConstraints(maxHeight: 204),
                decoration: BoxDecoration(
                  color: t.appBg,
                  borderRadius: BorderRadius.circular(5),
                  border: Border.all(color: t.borderSubtle),
                ),
                clipBehavior: Clip.antiAlias,
                child: ListView.separated(
                  primary: false,
                  shrinkWrap: true,
                  itemCount: data.nodes.length,
                  separatorBuilder: (_, _) =>
                      Divider(height: 1, thickness: 1, color: t.borderSubtle),
                  itemBuilder: (context, i) {
                    final n = data.nodes[i];
                    final linked = linkedNode(n);
                    final isRec = n == recommended;
                    return Padding(
                      key: n.profileId.isEmpty ? null : ValueKey(n.profileId),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  n.displayName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: t.textPrimary,
                                    fontSize: 13,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                                Text(
                                  '${n.protocol.toUpperCase()} · ${n.inbound}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: OrbitFonts.mono(
                                    context,
                                    size: 11.5,
                                    color: t.textMuted,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          if (linked) ...[
                            Tooltip(
                              message: '本地节点 · ${n.displayName}',
                              child: Icon(
                                LucideIcons.link,
                                size: 14,
                                color: t.accentSecondary,
                              ),
                            ),
                            const SizedBox(width: 6),
                          ],
                          if (n.ready &&
                              n.serverId != data.server &&
                              data.canExportServer(n.serverId)) ...[
                            _CompactIconAction(
                              tooltip: '仅使用此地区节点 · ${n.serverName}',
                              icon: LucideIcons.download,
                              onPressed: state.busy
                                  ? null
                                  : () => showPortalScopeFlow(
                                      context,
                                      controller,
                                      profile,
                                      n.serverId,
                                    ),
                            ),
                            const SizedBox(width: 6),
                          ],
                          if (isRec) ...[
                            const OrbitTag(
                              label: '推荐',
                              icon: LucideIcons.sparkles,
                              warning: true,
                            ),
                            const SizedBox(width: 6),
                          ],
                          OrbitTag(
                            label: n.label,
                            muted: !n.ready && n.status != 'failed',
                            error:
                                n.status == 'failed' ||
                                n.status == 'rollback_failed',
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ],
          ],

          // Transient / error messages
          if (!state.expired && state.message != null) ...[
            const SizedBox(height: 10),
            OrbitBanner(tone: OrbitBannerTone.warning, message: state.message!),
          ],
          if (profile.isActive && profile.requiresNodeSelection) ...[
            const SizedBox(height: 10),
            OrbitBanner(
              tone: OrbitBannerTone.warning,
              message: running == null
                  ? '首选节点已不在当前配置中，请重新选择节点。'
                  : '新配置中没有原首选节点，请断开后重新选择节点。',
            ),
          ] else if (profile.isActive &&
              running != null &&
              running != profile.revision) ...[
            const SizedBox(height: 10),
            OrbitBanner(
              tone: OrbitBannerTone.notice,
              message:
                  '连接仍使用 v$running，已保存 v${profile.revision}，${controller.configApplyNotice}。',
            ),
          ],

          if (data != null && data.provisioning) ...[
            const SizedBox(height: 10),
            LinearProgressIndicator(
              value: data.enabledCount == 0
                  ? 0
                  : data.appliedCount / data.enabledCount,
              color: t.accentPrimary,
              backgroundColor: t.borderControl,
            ),
            const SizedBox(height: 6),
            Text(
              '已生效 ${data.appliedCount} / ${data.enabledCount} · 每 3 秒刷新',
              style: TextStyle(fontSize: 12, color: t.textSecondary),
            ),
          ],
          // Sync status & update review bar
          if (!state.expired &&
              (status.isNotEmpty || (showNodes && last != null))) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 10,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (showNodes && last != null)
                  Text(
                    '账号同步于 ${PortalOverview.dateText(last)}',
                    style: TextStyle(fontSize: 11.5, color: t.textMuted),
                  ),
                if (status.isNotEmpty)
                  OrbitTag(
                    label: status,
                    warning: pending,
                    muted: !pending && state.update != PortalUpdate.saved,
                  ),
                if (pending &&
                    data?.downloadable == true &&
                    !(showNodes && mismatch))
                  OrbitButton(
                    compact: true,
                    style: OrbitButtonStyle.tinted,
                    icon: LucideIcons.refreshCw,
                    label: '立即更新',
                    onPressed: () =>
                        showRefreshProfileFlow(context, controller, profile),
                  ),
              ],
            ),
          ],

          // Overview account actions & announcement
          if (!showNodes && !state.expired) ...[
            const SizedBox(height: 10),
            PortalActions(
              controller: ref.read(portalProvider.notifier),
              busy: state.busy,
              announcements: state.effectiveAnnouncements,
              unreadAnnouncements: state.unreadAnnouncements,
              display: data?.displayName ?? '',
              overview: data,
            ),
          ],
        ],
      ),
    );
  }
}

Future<void> _showRulesManifestDialog(
  BuildContext context,
  PortalRulesManifest manifest,
) {
  final t = context.orbit;
  return showOrbitModal<void>(
    context: context,
    title: '分流规则明细',
    icon: LucideIcons.listChecks,
    body: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (manifest.successAt != null) ...[
          Text(
            '服务器最近更新于 ${PortalOverview.dateText(manifest.successAt!)}',
            style: TextStyle(fontSize: 12, color: t.textSecondary),
          ),
          const SizedBox(height: 10),
        ],
        OrbitBox(
          backgroundColor: t.appBg,
          borderColor: t.borderSubtle,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: Column(
            children: [
              for (int i = 0; i < manifest.files.length; i++)
                OrbitRowLine(
                  showTopBorder: i > 0,
                  title: PortalOverview.ruleTagLabel(manifest.files[i].tag),
                  subtitle:
                      '${PortalOverview.bytes(BigInt.from(manifest.files[i].bytes))}'
                      '${manifest.files[i].updatedAt != null ? " · 更新于 ${PortalOverview.dateText(manifest.files[i].updatedAt!)}" : ""}',
                  trailing: const OrbitTag(label: '规则', muted: true),
                ),
            ],
          ),
        ),
      ],
    ),
    actions: [
      OrbitButton(
        label: '知道了',
        style: OrbitButtonStyle.primary,
        onPressed: () => Navigator.of(context).pop(),
      ),
    ],
  );
}

class _MetaPill extends StatelessWidget {
  const _MetaPill({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: t.surface1,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: t.borderSubtle),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: t.textMuted),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, color: t.textSecondary),
            ),
          ),
        ],
      ),
    );
  }
}

class _CompactIconAction extends StatefulWidget {
  const _CompactIconAction({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
  });

  final String tooltip;
  final IconData icon;
  final OrbitCallback? onPressed;

  @override
  State<_CompactIconAction> createState() => _CompactIconActionState();
}

class _CompactIconActionState extends State<_CompactIconAction> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) => OrbitAction(
    round: true,
    builder: (run, busy) => _content(context, run, busy),
  );

  Widget _content(BuildContext context, OrbitRun run, bool busy) {
    final t = context.orbit;
    final enabled = widget.onPressed != null;
    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled && !busy ? () => run(widget.onPressed!) : null,
          child: Container(
            width: 26,
            height: 26,
            decoration: BoxDecoration(
              color: _hovered && enabled ? t.accentPrimarySoft : t.surface1,
              borderRadius: BorderRadius.circular(5),
              border: Border.all(
                color: _hovered && enabled ? t.accentPrimaryRing : t.border,
              ),
            ),
            alignment: Alignment.center,
            child: Icon(
              widget.icon,
              size: 13.5,
              color: enabled ? t.accentPrimary : t.textDisabled,
            ),
          ),
        ),
      ),
    );
  }
}
