part of '../workbench_shell.dart';

class _NodeSidebar extends ConsumerWidget {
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
  final OrbitValueCallback<NodeSummary> onSelectNode;
  final OrbitCallback onImport;
  final OrbitCallback onManageProfiles;
  final OrbitCallback onCloseDrawer;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final results = ref.watch(nodeProbeProvider);
    final probe = ref.read(nodeProbeProvider.notifier);
    final t = context.orbit;
    final snap = uiState.snapshot;
    final profile = snap.activeProfile;
    final allNodes = profile?.nodes ?? const <NodeSummary>[];

    final query = uiState.searchQuery.trim().toLowerCase();
    final filter = uiState.protocolFilter;
    final protocols = <String>['全部'];
    for (final n in allNodes) {
      final p = n.protocol.toUpperCase();
      if (p.isNotEmpty && !protocols.contains(p)) {
        protocols.add(p);
      }
    }
    final activeFilter = protocols.contains(filter) ? filter : '全部';

    final filtered = allNodes
        .where((n) {
          if (activeFilter != '全部' &&
              !n.protocol.toUpperCase().startsWith(activeFilter)) {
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

    final connected = snap.phase == ConnectionPhase.connected;

    return Container(
      decoration: BoxDecoration(
        color: t.surface1,
        border: Border(right: BorderSide(color: t.border)),
      ),
      child: Material(
        type: MaterialType.transparency,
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
                  OrbitIconButton(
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
                  OrbitIconButton(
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

          if (allNodes.isNotEmpty) ...[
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
                    suffixIcon: uiState.searchQuery.isEmpty
                        ? null
                        : OrbitIconButton(
                            tooltip: '清除搜索',
                            padding: EdgeInsets.zero,
                            icon: Icon(
                              LucideIcons.x,
                              size: 14,
                              color: t.textMuted,
                            ),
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
                      borderSide: BorderSide(
                        color: t.accentPrimary,
                        width: 1.4,
                      ),
                    ),
                  ),
                ),
              ),
            ),

            // Protocol filter chips (only shown when > 1 protocol exists)
            if (protocols.length > 2)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Wrap(
                  spacing: 5,
                  runSpacing: 5,
                  children: protocols.map((g) {
                    final active = g == activeFilter;
                    return OrbitInkWell(
                      onTap: () => controller.setProtocolFilter(g),
                      mouseCursor: SystemMouseCursors.click,
                      borderRadius: BorderRadius.circular(4),
                      child: Container(
                        padding: EdgeInsets.symmetric(
                          horizontal: compact ? 12 : 9,
                          vertical: compact ? 7 : 3,
                        ),
                        decoration: BoxDecoration(
                          color: active
                              ? t.accentPrimarySoft
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(
                            color: active
                                ? t.accentPrimaryRing
                                : t.borderControl,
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
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
              child: _SidebarProbeButton(
                probe: probe,
                results: results,
                showSummary: compact || uiState.page != NavPage.nodes,
              ),
            ),
          ],

          // Node list
          Expanded(
            child: filtered.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 38,
                            height: 38,
                            decoration: BoxDecoration(
                              color: t.surface2,
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: t.border),
                            ),
                            alignment: Alignment.center,
                            child: Icon(
                              allNodes.isEmpty
                                  ? LucideIcons.serverOff
                                  : LucideIcons.searchX,
                              size: 17,
                              color: t.textMuted,
                            ),
                          ),
                          const SizedBox(height: 10),
                          Text(
                            allNodes.isEmpty ? '尚未加载配置节点' : '没有匹配的节点',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                              color: t.textSecondary,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            allNodes.isEmpty
                                ? '登录 SBM 或导入配置后显示'
                                : '尝试更换搜索词或筛选条件',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 11.5, color: t.textMuted),
                          ),
                        ],
                      ),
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
                      final probing = results.probingTag == node.tag;
                      final measured = results.delays.containsKey(node.tag);
                      final isCurrent = connected
                          ? (snap.activeNode == node.tag)
                          : (snap.preferredNode == node.tag || node.isSelected);
                      return OrbitInkWell(
                        key: ValueKey(node.tag),
                        onTap: () => onSelectNode(node),
                        mouseCursor: SystemMouseCursors.click,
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
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            node.transportSummary,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: OrbitFonts.mono(
                                              context,
                                              size: 11.5,
                                              color: isCurrent ? t.textSecondary : t.textMuted,
                                            ),
                                          ),
                                        ),
                                        if (measured || probing) ...[
                                          const SizedBox(width: 6),
                                          ConstrainedBox(
                                            constraints: const BoxConstraints(maxWidth: 78),
                                            child: NodeDelay(
                                              ms: results.delays[node.tag],
                                              probing: probing,
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                              if (measured || probing || isCurrent)
                                SizedBox(
                                  width: 18,
                                  child: Center(
                                    child: !isCurrent
                                        ? null
                                        : connected
                                        ? OrbitStatusDot(
                                            color: t.accentSecondary,
                                            size: 7,
                                            glow: true,
                                          )
                                        : Icon(
                                            LucideIcons.check,
                                            size: 15,
                                            color: t.accentPrimary,
                                          ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),

          // Fixed bottom action ("添加配置") — tinted gold when profiles exist so page CTA wins focus
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: t.borderSubtle)),
            ),
            child: OrbitButton(
              label: '添加配置',
              icon: LucideIcons.fileCode,
              style: OrbitButtonStyle.tinted,
              expand: true,
              onPressed: onImport,
            ),
          ),
        ],
      ),
      ),
    );
  }
}

class _SidebarProbeButton extends StatelessWidget {
  const _SidebarProbeButton({
    required this.probe,
    required this.results,
    required this.showSummary,
  });

  final bool showSummary;

  final NodeProbeController probe;
  final NodeProbeState results;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final running = results.testing;
    final completed = results.delays.length;
    final total = probe.tags.length;
    final hint = !probe.enabled
        ? '连接后可测试 TUIC、VLESS 和 Hysteria2 节点的延迟'
        : '通过全部支持的节点访问 www.gstatic.com/generate_204 测试延迟，不切换当前节点';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Tooltip(
          message: running ? '停止后将保留已完成的测速结果' : hint,
          child: OrbitButton(
            key: ValueKey(running),
            label: running ? '停止测速 · $completed/$total' : '一键测速',
            icon: running ? LucideIcons.square : LucideIcons.gauge,
            compact: true,
            expand: true,
            style: running ? OrbitButtonStyle.danger : OrbitButtonStyle.secondary,
            onPressed: running
                ? probe.cancel
                : probe.enabled && !results.busy ? () => probe.probe() : null,
          ),
        ),
        if (running) ...[
          const SizedBox(height: 6),
          LinearProgressIndicator(
            value: completed / total,
            minHeight: 2,
            color: t.accentPrimary,
            backgroundColor: t.surface2,
          ),
        ] else if (results.result case final summary? when showSummary) ...[
          const SizedBox(height: 5),
          Tooltip(
            message: summary,
            child: Text(
              summary,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, color: t.textSecondary),
            ),
          ),
        ],
      ],
    );
  }
}
