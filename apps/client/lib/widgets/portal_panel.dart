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

class PortalPanel extends ConsumerWidget {
  const PortalPanel({super.key, required this.profile, this.showNodes = false});
  final ProfileSummary profile;
  final bool showNodes;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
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
    final tags = local?.id == profile.id
        ? local!.nodes.map((n) => n.tag).toSet()
        : <String>{};
    final published =
        data?.nodes.where((n) => n.ready && data.inScope(n)).toList() ?? [];
    final mismatch =
        profile.isActive &&
        data != null &&
        (published.length != tags.length ||
            published.any(
              (n) => n.outbound != null && !tags.contains(n.outbound),
            ));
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

    return OrbitBox(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                showNodes ? LucideIcons.server : LucideIcons.userRound,
                size: 16,
                color: t.accentPrimary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  showNodes
                      ? 'SBM 授权节点'
                      : 'SBM · ${data?.title ?? profile.sourceHost ?? profile.name}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: OrbitFonts.heading(context, size: 14),
                ),
              ),
              const SizedBox(width: 6),
              if (state.expired)
                OrbitButton(
                  label: '重新登录',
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
          if (data != null && !showNodes) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 16,
              runSpacing: 6,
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

                OrbitButton(
                  compact: true,
                  label: '授权节点 ${data.readyCount}/${data.nodes.length}',
                  style: OrbitButtonStyle.link,
                  onPressed: () => controller.setPage(NavPage.nodes),
                ),
              ],
            ),
            if (!data.unlimited) ...[
              const SizedBox(height: 9),
              LinearProgressIndicator(
                value: data.usage,
                minHeight: 5,
                color: data.usage! >= 0.9 ? t.warning : t.accentPrimary,
                backgroundColor: t.surface2,
                borderRadius: BorderRadius.circular(4),
              ),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 16,
              runSpacing: 6,
              children: [
                Text(
                  data.expires == null
                      ? '长期有效'
                      : '到期 ${PortalOverview.dateText(data.expires!)}',
                  style: detail,
                ),
                if (data.periodEnd != null)
                  Text(
                    '本期结束 ${PortalOverview.dateText(data.periodEnd!)}',
                    style: detail,
                  ),
                if (data.groups.isNotEmpty)
                  Text(
                    '用户组 ${data.groups.join("、")}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: detail,
                  ),
              ],
            ),
          ],
          if (data != null && showNodes) ...[
            const SizedBox(height: 8),
            Text(
              '已生效且兼容 ${data.readyCount} / ${data.nodes.length} · ${profile.isActive ? '下方本地节点可用于切换' : '启用配置后可切换节点'}',
              style: detail,
            ),
            if (data.server != null)
              Text('当前配置仅同步服务器 ${data.server!}', style: detail),
            if (mismatch)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  '中心授权与本地节点不同，请核对发布状态和配置版本。',
                  style: detail.copyWith(color: t.warning),
                ),
              ),
            if (data.nodes.isNotEmpty) ...[
              const SizedBox(height: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 220),
                child: ListView.builder(
                  primary: false,
                  shrinkWrap: true,
                  itemCount: data.nodes.length,
                  itemBuilder: (context, i) {
                    final n = data.nodes[i];
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 7),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  n.serverName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: t.textPrimary,
                                    fontSize: 13,
                                  ),
                                ),
                                Text(
                                  '${n.protocol.toUpperCase()} · ${n.inbound}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: detail,
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 6),
                          if (n.outbound != null && tags.contains(n.outbound))
                            Tooltip(
                              message: '本地节点 · ${n.outbound!}',
                              child: Icon(
                                LucideIcons.link,
                                size: 14,
                                color: t.accentSecondary,
                              ),
                            ),
                          if (n.ready && profile.sourceHost != null)
                            IconButton(
                              tooltip: '仅导入此服务器 · ${n.serverName}',
                              icon: Icon(
                                LucideIcons.download,
                                size: 15,
                                color: t.accentPrimary,
                              ),
                              onPressed: state.busy
                                  ? null
                                  : () => showPortalImportFlow(
                                      context,
                                      controller,
                                      server: n.serverId,
                                      host: profile.sourceHost,
                                    ),
                            ),
                          if (n.ready && n.serverId == data.recommended)
                            Text(
                              '推荐  ',
                              style: detail.copyWith(color: t.accentPrimary),
                            ),
                          Text(
                            n.label,
                            style: detail.copyWith(
                              color: n.ready ? t.success : t.textMuted,
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ],
          ],
          if (state.message != null) ...[
            const SizedBox(height: 10),
            Text(state.message!, style: detail.copyWith(color: t.warning)),
          ],
          if (running != null && running != profile.revision) ...[
            const SizedBox(height: 8),
            Text(
              '连接仍使用 v$running，已保存的 v${profile.revision} 将在重连后生效。',
              style: detail,
            ),
          ],
          if (!state.expired) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 12,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (last != null)
                  Text('账号同步于 ${PortalOverview.dateText(last)}', style: detail),
                if (status.isNotEmpty)
                  Text(
                    status,
                    style: detail.copyWith(
                      color: pending ? t.accentPrimary : t.textSecondary,
                    ),
                  ),
                if ((pending || (showNodes && mismatch)) &&
                    data?.downloadable == true)
                  OrbitButton(
                    compact: true,
                    label: '预览更新',
                    onPressed: () =>
                        showRefreshProfileFlow(context, controller, profile),
                  ),
              ],
            ),
          ],
          if (!showNodes && !state.expired) ...[
            const SizedBox(height: 8),
            PortalActions(
              controller: ref.read(portalProvider.notifier),
              busy: state.busy,
              profile: profile.name,
              announcement: data?.announcement ?? '',
              display: data?.displayName ?? '',
            ),
          ],
        ],
      ),
    );
  }
}
