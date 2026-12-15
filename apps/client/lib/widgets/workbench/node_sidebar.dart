part of '../workbench_shell.dart';

class _NodeSidebar extends StatelessWidget {
  const _NodeSidebar({
    required this.uiState,
    required this.controller,
    required this.searchCtrl,
    required this.compact,
    required this.onSelectNode,
    required this.onImport,
    required this.onManageProfiles,
    required this.onCloseDrawer,
  });

  final ClientUiState uiState;
  final ClientController controller;
  final TextEditingController searchCtrl;
  final bool compact;
  final ValueChanged<NodeSummary> onSelectNode;
  final VoidCallback onImport;
  final VoidCallback onManageProfiles;
  final VoidCallback onCloseDrawer;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final snap = uiState.snapshot;
    final profile = snap.activeProfile;
    final allNodes = profile?.nodes ?? const <NodeSummary>[];

    final query = uiState.searchQuery.trim().toLowerCase();
    final filter = uiState.protocolFilter;
    final filtered = allNodes
        .where((n) {
          if (filter != '全部' && !n.protocol.toUpperCase().startsWith(filter)) {
            return false;
          }
          if (query.isNotEmpty &&
              !'${n.tag} ${n.protocol} ${n.transportSummary}'
                  .toLowerCase()
                  .contains(query)) {
            return false;
          }
          return true;
        })
        .toList(growable: false);

    final protocols = <String>['全部', 'TUIC', 'VLESS'];
    for (final n in allNodes) {
      final p = n.protocol.toUpperCase();
      if (p.isNotEmpty && !protocols.contains(p)) {
        protocols.add(p);
      }
    }

    final connected = snap.phase == ConnectionPhase.connected;

    return Container(
      decoration: BoxDecoration(
        color: t.surface1,
        border: Border(right: BorderSide(color: t.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(12, 10, 8, 8),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: t.borderSubtle)),
            ),
            child: Row(
              children: [
                Icon(LucideIcons.network, size: 15, color: t.accentPrimary),
                const SizedBox(width: 7),
                Text(
                  '节点列表',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: t.textPrimary,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '${allNodes.length}',
                  style: OrbitFonts.mono(
                    context,
                    size: 12,
                    color: t.textSecondary,
                  ),
                ),
                const Spacer(),
                if (!compact)
                  IconButton(
                    tooltip: '管理配置',
                    onPressed: onManageProfiles,
                    icon: Icon(
                      LucideIcons.fileText,
                      size: 15,
                      color: t.textSecondary,
                    ),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 26,
                      minHeight: 26,
                    ),
                  )
                else
                  IconButton(
                    tooltip: '关闭节点列表',
                    onPressed: onCloseDrawer,
                    icon: Icon(LucideIcons.x, size: 16, color: t.textSecondary),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 32,
                      minHeight: 32,
                    ),
                  ),
              ],
            ),
          ),

          // Search box (height 34 / compact 42)
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 8),
            child: SizedBox(
              height: compact ? 42 : 34,
              child: TextField(
                controller: searchCtrl,
                onChanged: controller.setSearchQuery,
                style: TextStyle(fontSize: 12.5, color: t.textPrimary),
                cursorColor: t.accentPrimary,
                decoration: InputDecoration(
                  hintText: '搜索节点或协议',
                  suffixIconConstraints: const BoxConstraints(
                    maxHeight: 32,
                    maxWidth: 32,
                  ),
                  suffixIcon: searchCtrl.text.isEmpty
                      ? null
                      : IconButton(
                          tooltip: '清除搜索',
                          padding: EdgeInsets.zero,
                          icon: const Icon(LucideIcons.x, size: 14),
                          onPressed: () {
                            searchCtrl.clear();
                            controller.setSearchQuery('');
                          },
                        ),
                  hintStyle: TextStyle(fontSize: 12.5, color: t.textMuted),
                  prefixIcon: Icon(
                    LucideIcons.search,
                    size: 14,
                    color: t.textMuted,
                  ),
                  prefixIconConstraints: const BoxConstraints(
                    minWidth: 34,
                    minHeight: 34,
                  ),
                  filled: true,
                  fillColor: t.appBg,
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(vertical: 8),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(5),
                    borderSide: BorderSide(color: t.borderControl),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(5),
                    borderSide: BorderSide(color: t.accentPrimary, width: 1.4),
                  ),
                ),
              ),
            ),
          ),

          // Protocol filter chips
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Wrap(
              spacing: 5,
              runSpacing: 5,
              children: protocols.map((g) {
                final active = g == filter;
                return InkWell(
                  onTap: () => controller.setProtocolFilter(g),
                  borderRadius: BorderRadius.circular(4),
                  child: Container(
                    padding: EdgeInsets.symmetric(
                      horizontal: compact ? 12 : 9,
                      vertical: compact ? 7 : 3,
                    ),
                    decoration: BoxDecoration(
                      color: active ? t.accentPrimarySoft : Colors.transparent,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(
                        color: active ? t.accentPrimaryRing : t.borderControl,
                      ),
                    ),
                    child: Text(
                      g,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: active ? t.accentPrimary : t.textSecondary,
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
          const SizedBox(height: 8),

          // Node list
          Expanded(
            child: filtered.isEmpty
                ? Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text(
                      allNodes.isEmpty ? '尚未加载配置节点' : '没有匹配的节点',
                      style: TextStyle(fontSize: 12, color: t.textMuted),
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    itemCount: filtered.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 4),
                    itemBuilder: (ctx, idx) {
                      final node = filtered[idx];
                      final isCurrent = connected
                          ? (snap.activeNode == node.tag)
                          : (snap.preferredNode == node.tag || node.isSelected);
                      return InkWell(
                        onTap: () => onSelectNode(node),
                        borderRadius: BorderRadius.circular(5),
                        hoverColor: t.surface2,
                        child: Container(
                          constraints: BoxConstraints(
                            minHeight: compact ? 54 : 46,
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            color: isCurrent
                                ? t.accentPrimarySoft
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(5),
                            border: Border.all(
                              color: isCurrent
                                  ? t.accentPrimaryRing
                                  : Colors.transparent,
                            ),
                          ),
                          child: Row(
                            children: [
                              OrbitIconTile(
                                icon: LucideIcons.server,
                                lit: isCurrent,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Text(
                                      node.tag,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13,
                                        color: isCurrent
                                            ? t.accentPrimaryHover
                                            : t.textPrimary,
                                      ),
                                    ),
                                    Text(
                                      node.transportSummary,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: OrbitFonts.mono(
                                        context,
                                        size: 11.5,
                                        color: isCurrent
                                            ? t.textSecondary
                                            : t.textMuted,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              if (isCurrent && connected)
                                OrbitStatusDot(
                                  color: t.accentSecondary,
                                  size: 7,
                                  glow: true,
                                )
                              else if (isCurrent)
                                Icon(
                                  LucideIcons.check,
                                  size: 15,
                                  color: t.accentPrimary,
                                ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),

          // Fixed bottom primary action ("添加配置")
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: t.borderSubtle)),
            ),
            child: OrbitButton(
              label: '添加配置',
              icon: LucideIcons.plus,
              style: OrbitButtonStyle.primary,
              expand: true,
              onPressed: onImport,
            ),
          ),
        ],
      ),
    );
  }
}
