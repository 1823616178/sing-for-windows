import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../state/node_probe_controller.dart';
import '../state/portal_controller.dart';
import '../theme/orbit_theme.dart';
import '../widgets/import_dialogs.dart';
import '../widgets/node_delay.dart';
import '../widgets/node_title.dart';
import '../widgets/orbit_ui.dart';
import '../widgets/portal_panel.dart';

/// Page 1: Full selector group member grid (always shows full group; sidebar filter is separate).
class NodesPage extends ConsumerStatefulWidget {
  const NodesPage({super.key, required this.uiState, required this.controller});

  final ClientUiState uiState;
  final ClientController controller;

  @override
  ConsumerState<NodesPage> createState() => _NodesPageState();
}

class _NodesPageState extends ConsumerState<NodesPage> {
  ClientController get controller => widget.controller;
  ClientUiState get uiState => widget.uiState;
  bool _sort = false;

  Future<void> _chooseFastest(NodeProbeController probe) async {
    final before = controller.currentSnapshot;
    final best = await probe.probe();
    if (!mounted || best == null || best == before.activeNode) return;
    final now = controller.currentSnapshot;
    if (ref.read(clientControllerProvider).page == NavPage.nodes &&
        ref.read(nodeProbeProvider.notifier) == probe &&
        now.activeNode == before.activeNode) {
      await controller.selectNode(best);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final snap = uiState.snapshot;
    final profile = snap.activeProfile;

    if (profile == null || profile.nodes.isEmpty) {
      if (snap.portalProfile case final sbm?) {
        return PortalPanel(profile: sbm, showNodes: true);
      }
      return OrbitBox(
        padding: const EdgeInsets.all(24),
        borderColor: t.accentPrimaryRing.withValues(alpha: 0.6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const OrbitIconTile(icon: LucideIcons.network, lit: true),
                const SizedBox(width: 10),
                Text('暂无可选节点', style: OrbitFonts.heading(context, size: 15)),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '登录账号后将自动拉取并保存可用节点配置。',
              style: TextStyle(
                fontSize: 13,
                height: 1.5,
                color: t.textSecondary,
              ),
            ),
            const SizedBox(height: 16),
            OrbitButton(
              label: '登录账号获取配置',
              icon: LucideIcons.userRound,
              style: OrbitButtonStyle.primary,
              onPressed: () => showPortalImportFlow(context, controller),
            ),
          ],
        ),
      );
    }

    final portal = snap.portalProfile?.id == profile.id
        ? ref.watch(portalProvider.select((s) => s.data))
        : null;
    final recommended = portal?.recommendedNode;
    final connected = snap.phase == ConnectionPhase.connected;
    final results = ref.watch(nodeProbeProvider);
    final probe = ref.read(nodeProbeProvider.notifier);
    final measurements = results.measurements;
    final tags = probe.tags;
    final enabled = probe.enabled;
    final nodes = profile.nodes.toList();
    if (_sort && measurements.isNotEmpty) {
      final order = {for (final (i, n) in nodes.indexed) n.tag: i};
      nodes.sort((a, b) {
        final diff = (measurements[a.tag]?.ms ?? 0x100000000).compareTo(
          measurements[b.tag]?.ms ?? 0x100000000,
        );
        return diff == 0 ? order[a.tag]!.compareTo(order[b.tag]!) : diff;
      });
    }
    final switchingBlocked =
        snap.phase.isBusyStarting ||
        snap.phase == ConnectionPhase.controlApiLost ||
        snap.phase == ConnectionPhase.disconnecting;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (snap.portalProfile case final sbm?) ...[
          PortalPanel(profile: sbm, showNodes: true),
          const SizedBox(height: 12),
        ],
        // Unified compact toolbar: group header + latency probe + sort
        OrbitBox(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 10,
                runSpacing: 8,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '本地可切换 · ${nodes.length}',
                        style: OrbitFonts.heading(context, size: 14.5),
                      ),
                      const SizedBox(width: 6),
                      Tooltip(
                        message: enabled
                            ? '域名由系统 DNS 解析，服务器 IP 归属地在本地查询。\n点「测速并优选」会自动切到最快的节点（可能短暂断网）。'
                            : '连接成功后即可测速并自动选择最快节点，软件不会在后台偷偷测速。',
                        child: Icon(
                          LucideIcons.info,
                          size: 14,
                          color: t.textMuted,
                        ),
                      ),
                    ],
                  ),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (results.testing)
                        OrbitButton(
                          key: const ValueKey('cancel-probe'),
                          label: '停止测速',
                          icon: LucideIcons.square,
                          style: OrbitButtonStyle.danger,
                          compact: true,
                          onPressed: probe.cancel,
                        )
                      else ...[
                        OrbitButton(
                          label: '测试延迟',
                          icon: LucideIcons.activity,
                          compact: true,
                          onPressed: enabled && !results.busy
                              ? () => probe.probe()
                              : null,
                        ),
                        OrbitButton(
                          label: '测速并优选',
                          icon: LucideIcons.zap,
                          style: OrbitButtonStyle.primary,
                          compact: true,
                          onPressed: enabled && !results.busy
                              ? () => _chooseFastest(probe)
                              : null,
                        ),
                      ],
                      OrbitButton(
                        compact: true,
                        icon: LucideIcons.arrowUpDown,
                        label: _sort ? '恢复配置顺序' : '按延迟排序',
                        onPressed: results.testing || measurements.isEmpty
                            ? null
                            : () => setState(() => _sort = !_sort),
                      ),
                    ],
                  ),
                ],
              ),
              if (results.testing || results.result != null) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Icon(
                      results.testing ? LucideIcons.loader : LucideIcons.gauge,
                      size: 13.5,
                      color: t.accentPrimary,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        results.testing
                            ? '正在测速 ${measurements.length} / ${tags.length}…'
                            : results.result!,
                        style: TextStyle(fontSize: 12, color: t.accentPrimary),
                      ),
                    ),
                  ],
                ),
              ] else if (!enabled) ...[
                const SizedBox(height: 6),
                Text(
                  '连接成功后即可一键测速并自动优选最快节点。',
                  style: TextStyle(color: t.textMuted, fontSize: 11.5),
                ),
              ],
              if (results.testing) ...[
                const SizedBox(height: 8),
                LinearProgressIndicator(
                  value: tags.isEmpty ? 0 : measurements.length / tags.length,
                  color: t.accentPrimary,
                  backgroundColor: t.surface2,
                  borderRadius: BorderRadius.circular(4),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),
        LayoutBuilder(
          builder: (ctx, constraints) {
            final width = constraints.maxWidth;
            final cols = width >= 860
                ? 3
                : width >= 540
                ? 2
                : 1;
            const gap = 12.0;
            final itemW = (width - gap * (cols - 1)) / cols;
            return Wrap(
              spacing: gap,
              runSpacing: gap,
              children: nodes.map((node) {
                final isCurrent = connected
                    ? (snap.activeNode == node.tag)
                    : (snap.preferredNode == node.tag || node.isSelected);
                final canProbeOne =
                    enabled && !results.busy && tags.contains(node.tag);
                return SizedBox(
                  key: ValueKey(node.key),
                  width: itemW,
                  child: _NodeCard(
                    node: node,
                    recommended: recommended != null &&
                        portal!.inScope(recommended) &&
                        recommended.matches(node.tag, node.portalProfileId),
                    measurement: measurements[node.tag],
                    probing: results.probingTag == node.tag,
                    onProbeSingle: canProbeOne
                        ? () => probe.probe(single: node.tag)
                        : null,
                    profileName: profile.name,
                    isCurrent: isCurrent,
                    connected: connected,
                    disabled: switchingBlocked,
                    onTap: () => isCurrent
                        ? controller.showToast('已选中该节点')
                        : selectWithConsent(context, controller, node),
                  ),
                );
              }).toList(),
            );
          },
        ),
        const SizedBox(height: 14),
        Text(
          connected ? '切换节点时，正在进行的下载或通话可能会短暂中断。' : '点选的节点会设为首选，下次连接时自动使用。',
          style: TextStyle(fontSize: 12, color: t.textMuted),
        ),
      ],
    );
  }
}

class _NodeCard extends StatefulWidget {
  const _NodeCard({
    required this.node,
    required this.measurement,
    required this.probing,
    required this.onProbeSingle,
    required this.recommended,
    required this.profileName,
    required this.isCurrent,
    required this.connected,
    required this.disabled,
    required this.onTap,
  });

  final NodeSummary node;
  final NodeMeasurement? measurement;
  final bool probing;
  final OrbitCallback? onProbeSingle;
  final bool recommended;
  final String profileName;
  final bool isCurrent;
  final bool connected;
  final bool disabled;
  final OrbitCallback onTap;

  @override
  State<_NodeCard> createState() => _NodeCardState();
}

class _NodeCardState extends State<_NodeCard> {
  bool _hovered = false;
  bool _focused = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) =>
      OrbitAction(builder: (run, busy) => _content(context, run, busy));

  Widget _content(BuildContext context, OrbitRun run, bool busy) {
    final t = context.orbit;
    final reduced = OrbitMotion.reduced(context);
    final canTap = !widget.disabled && !busy;
    final border = _focused
        ? t.accentPrimaryHover
        : widget.isCurrent
        ? t.accentPrimary
        : (_hovered && !widget.disabled ? t.accentPrimaryRing : t.border);
    final bg = widget.isCurrent
        ? t.accentPrimarySoft
        : (_hovered && !widget.disabled ? t.surface2 : t.surface1);

    return Semantics(
      button: true,
      selected: widget.isCurrent,
      label: '${widget.node.displayName} ${widget.node.transportSummary}',
      child: FocusableActionDetector(
        enabled: !widget.disabled,
        onShowHoverHighlight: (v) => setState(() => _hovered = v),
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        actions: !widget.disabled
            ? <Type, Action<Intent>>{
                ActivateIntent: CallbackAction<ActivateIntent>(
                  onInvoke: (_) {
                    run(widget.onTap);
                    return null;
                  },
                ),
              }
            : const <Type, Action<Intent>>{},
        child: MouseRegion(
          cursor: widget.disabled
              ? SystemMouseCursors.basic
              : SystemMouseCursors.click,
          child: GestureDetector(
            onTapDown: canTap ? (_) => setState(() => _pressed = true) : null,
            onTapUp: canTap ? (_) => setState(() => _pressed = false) : null,
            onTapCancel: () => setState(() => _pressed = false),
            onTap: canTap ? () => run(widget.onTap) : null,
            child: AnimatedScale(
              scale: reduced ? 1.0 : (_pressed ? 0.975 : 1.0),
              duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
              curve: OrbitMotion.out,
              child: AnimatedContainer(
                duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                curve: OrbitMotion.out,
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: bg,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: border, width: _focused ? 1.4 : 1),
                  boxShadow: widget.isCurrent
                      ? [
                          BoxShadow(
                            color: t.accentPrimaryRing.withValues(alpha: 0.25),
                            blurRadius: 10,
                          ),
                        ]
                      : null,
                ),
                child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      OrbitIconTile(
                        icon: LucideIcons.server,
                        lit: widget.isCurrent,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: NodeTitle(
                          tag: widget.node.displayName,
                          measurement: widget.measurement,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: t.textPrimary,
                          ),
                        ),
                      ),
                      if (widget.isCurrent) ...[
                        if (widget.connected) ...[
                          OrbitStatusDot(
                            color: t.accentSecondary,
                            size: 6,
                            glow: true,
                          ),
                          const SizedBox(width: 6),
                        ],
                        OrbitTag(
                          icon: LucideIcons.check,
                          label: widget.connected ? '使用中' : '首选',
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 10),
                  if (widget.recommended)
                    Row(
                      children: [
                        Icon(
                          LucideIcons.sparkles,
                          size: 12.5,
                          color: t.accentPrimary,
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text.rich(
                            TextSpan(
                              children: [
                                TextSpan(
                                  text: '推荐线路 · ',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: t.accentPrimary,
                                  ),
                                ),
                                TextSpan(
                                  text: widget.node.transportSummary,
                                  style: OrbitFonts.mono(
                                    context,
                                    size: 12,
                                    color: t.textSecondary,
                                  ),
                                ),
                              ],
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    )
                  else
                    Text(
                      widget.node.transportSummary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: OrbitFonts.mono(
                        context,
                        size: 12,
                        color: t.textSecondary,
                      ),
                    ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: widget.probing || widget.measurement != null
                                  ? NodeDelay(
                                      ms: widget.measurement?.ms,
                                      probing: widget.probing,
                                    )
                                  : Text(
                                      widget.node.isDefault
                                          ? '默认节点'
                                          : widget.profileName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: t.textMuted,
                                      ),
                                    ),
                            ),
                            if (widget.onProbeSingle != null &&
                                (_hovered ||
                                    Platform.isAndroid ||
                                    Platform.isIOS ||
                                    MediaQuery.sizeOf(context).width <
                                        760)) ...[
                              const SizedBox(width: 6),
                              Tooltip(
                                message: '单独测速',
                                child: OrbitInkWell(
                                  mouseCursor: SystemMouseCursors.click,
                                  borderRadius: BorderRadius.circular(4),
                                  onTap: widget.onProbeSingle,
                                  child: Padding(
                                    padding: const EdgeInsets.all(4),
                                    child: Icon(
                                      LucideIcons.gauge,
                                      size: 14,
                                      color: t.accentPrimary,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      Text(
                        widget.isCurrent
                            ? '已选中'
                            : (widget.connected ? '切换节点 ›' : '设为首选 ›'),
                        style: TextStyle(
                          fontSize: 12,
                          color: t.accentPrimary,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
    );
  }
}
