import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../state/portal_controller.dart';
import '../theme/orbit_theme.dart';
import '../widgets/import_dialogs.dart';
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
  final _delays = <String, int?>{};
  int _generation = 0;
  bool _testing = false;
  String? _probingTag;
  bool _sort = false;
  String? _result;

  @override
  void didUpdateWidget(NodesPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget.uiState.snapshot;
    final now = uiState.snapshot;
    if (old.sessionId != now.sessionId ||
        !now.controlApiHealthy ||
        old.activeProfile?.revision != now.activeProfile?.revision) {
      _generation++;
      _delays.clear();
      _result = null;
      _testing = false;
      _probingTag = null;
    }
  }

  void _cancel() {
    setState(() {
      _generation++;
      _testing = false;
      _probingTag = null;
      _result = '已停止测速';
    });
  }

  Future<void> _probeSingle(String tag) async {
    final before = controller.currentSnapshot;
    final sid = before.sessionId;
    if (sid == null ||
        _testing ||
        _probingTag != null ||
        !before.controlApiHealthy) {
      return;
    }
    final generation = ++_generation;
    setState(() => _probingTag = tag);
    try {
      final values = await controller.probeNodes(sid, [tag]);
      if (!mounted || generation != _generation) return;
      setState(() {
        _delays[tag] = values.isEmpty ? null : values.first;
      });
    } catch (_) {
      if (mounted && generation == _generation) {
        setState(() => _delays[tag] = null);
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _probingTag = null);
      }
    }
  }

  Future<void> _probe(List<String> tags, bool choose) async {
    final before = controller.currentSnapshot;
    final sid = before.sessionId;
    if (sid == null || _testing || tags.isEmpty || !before.controlApiHealthy) {
      return;
    }
    final generation = ++_generation;
    bool current() =>
        mounted &&
        generation == _generation &&
        controller.currentSnapshot.sessionId == sid &&
        controller.currentSnapshot.phase == ConnectionPhase.connected &&
        controller.currentSnapshot.controlApiHealthy;
    setState(() {
      _testing = true;
      _probingTag = null;
      _delays.clear();
      _result = null;
    });
    try {
      for (int i = 0; i < tags.length; i += 6) {
        final batch = tags.skip(i).take(6).toList();
        final values = await controller.probeNodes(sid, batch);
        if (!current()) return;
        setState(() {
          for (int k = 0; k < batch.length; k++) {
            _delays[batch[k]] = values[k];
          }
        });
      }
      String? best;
      for (final tag in tags) {
        final ms = _delays[tag];
        if (ms != null &&
            (best == null ||
                ms < _delays[best]! ||
                ms == _delays[best] && tag == before.activeNode)) {
          best = tag;
        }
      }
      if (best == null) {
        _result = '没有节点返回延迟，保留当前节点';
        return;
      }
      _result = '最低延迟 $best · ${_delays[best]} ms';
      if (choose &&
          current() &&
          controller.currentSnapshot.activeNode == before.activeNode &&
          best != before.activeNode) {
        await controller.selectNode(best);
      }
    } catch (e) {
      if (current()) _result = e is ClientError ? e.userMessage : '测速失败，请重试';
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _testing = false);
      }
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
              '登录 SBM 同步授权节点，或导入包含 selector 选择组的 sing-box JSON 后，节点将按组顺序显示在此处。',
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
                  onPressed: () => showPortalImportFlow(context, controller),
                ),
                OrbitButton(
                  label: '添加配置',
                  icon: LucideIcons.fileCode,
                  onPressed: () => showImportConfigFlow(context, controller),
                ),
              ],
            ),
          ],
        ),
      );
    }

    final portal = snap.portalProfile?.id == profile.id
        ? ref.watch(portalProvider.select((s) => s.data))
        : null;
    final recommended =
        portal?.nodes
            .where(
              (n) =>
                  n.ready &&
                  n.serverId == portal.recommended &&
                  portal.inScope(n),
            )
            .map((n) => n.outbound)
            .whereType<String>()
            .toSet() ??
        <String>{};
    final connected = snap.phase == ConnectionPhase.connected;
    final nodes = profile.nodes.toList();
    if (_sort && _delays.isNotEmpty) {
      final order = {for (final (i, n) in nodes.indexed) n.tag: i};
      nodes.sort((a, b) {
        final diff = (_delays[a.tag] ?? 0x100000000).compareTo(
          _delays[b.tag] ?? 0x100000000,
        );
        return diff == 0 ? order[a.tag]!.compareTo(order[b.tag]!) : diff;
      });
    }
    final probeableTags = profile.nodes
        .where(
          (n) => const {
            'TUIC',
            'VLESS',
            'HYSTERIA2',
          }.contains(n.protocol.toUpperCase()),
        )
        .map((n) => n.tag)
        .toSet();
    final tags = probeableTags.toList();
    final enabled = connected && snap.controlApiHealthy && tags.isNotEmpty;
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
                            ? '点击测速将通过各节点访问 www.gstatic.com/generate_204。优选会自动切到最低延迟节点，可能中断现有连接。'
                            : '建立连接后可手动测试节点延迟与优选。默认不做后台自动测速。',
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
                      if (_testing)
                        OrbitButton(
                          key: const ValueKey('cancel-probe'),
                          label: '停止测速',
                          icon: LucideIcons.square,
                          style: OrbitButtonStyle.danger,
                          compact: true,
                          onPressed: _cancel,
                        )
                      else ...[
                        OrbitButton(
                          label: '测试延迟',
                          icon: LucideIcons.activity,
                          compact: true,
                          onPressed: enabled ? () => _probe(tags, false) : null,
                        ),
                        OrbitButton(
                          label: '测速并优选',
                          icon: LucideIcons.zap,
                          style: OrbitButtonStyle.primary,
                          compact: true,
                          onPressed: enabled ? () => _probe(tags, true) : null,
                        ),
                      ],
                      OrbitButton(
                        compact: true,
                        icon: LucideIcons.arrowUpDown,
                        label: _sort ? '恢复配置顺序' : '按延迟排序',
                        onPressed: _testing || _delays.isEmpty
                            ? null
                            : () => setState(() => _sort = !_sort),
                      ),
                    ],
                  ),
                ],
              ),
              if (_testing || _result != null) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Icon(
                      _testing ? LucideIcons.loader : LucideIcons.gauge,
                      size: 13.5,
                      color: t.accentPrimary,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        _testing
                            ? '正在测速 ${_delays.length} / ${tags.length}…'
                            : _result!,
                        style: TextStyle(fontSize: 12, color: t.accentPrimary),
                      ),
                    ),
                  ],
                ),
              ] else if (!enabled) ...[
                const SizedBox(height: 6),
                Text(
                  '建立隧道连接后可手动测速并优选，默认不做后台探测。',
                  style: TextStyle(color: t.textMuted, fontSize: 11.5),
                ),
              ],
              if (_testing) ...[
                const SizedBox(height: 8),
                LinearProgressIndicator(
                  value: tags.isEmpty ? 0 : _delays.length / tags.length,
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
                final hasDelay = _delays.containsKey(node.tag);
                final delayMs = _delays[node.tag];
                final canProbeOne =
                    enabled &&
                    !_testing &&
                    _probingTag == null &&
                    probeableTags.contains(node.tag);
                return SizedBox(
                  key: ValueKey(node.tag),
                  width: itemW,
                  child: _NodeCard(
                    node: node,
                    recommended: recommended.contains(node.tag),
                    hasDelay: hasDelay,
                    delayMs: delayMs,
                    probing: _probingTag == node.tag,
                    onProbeSingle: canProbeOne
                        ? () => _probeSingle(node.tag)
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
          connected ? '切换节点可能中断现有连接，切换结果以内核回读为准。' : '选择的节点将在下次连接时作为首选节点生效。',
          style: TextStyle(fontSize: 12, color: t.textMuted),
        ),
      ],
    );
  }
}

class _NodeCard extends StatefulWidget {
  const _NodeCard({
    required this.node,
    required this.hasDelay,
    required this.delayMs,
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
  final bool hasDelay;
  final int? delayMs;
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

  Color _delayColor(OrbitColorTokens t) {
    if (!widget.hasDelay) return t.textMuted;
    final ms = widget.delayMs;
    if (ms == null) return t.error;
    if (ms < 150) return t.success;
    if (ms < 350) return t.warning;
    return t.error;
  }

  @override
  Widget build(BuildContext context) =>
      OrbitAction(builder: (run, busy) => _content(context, run, busy));

  Widget _content(BuildContext context, OrbitRun run, bool busy) {
    final t = context.orbit;
    final border = _focused
        ? t.accentPrimaryHover
        : widget.isCurrent
        ? t.accentPrimary
        : (_hovered && !widget.disabled ? t.accentPrimaryRing : t.border);
    final bg = widget.isCurrent
        ? t.accentPrimarySoft
        : (_hovered && !widget.disabled ? t.surface2 : t.surface1);

    final delayLabel = widget.probing
        ? '测速中…'
        : widget.hasDelay
        ? (widget.delayMs == null ? '不可达' : '${widget.delayMs} ms')
        : null;

    return Semantics(
      button: true,
      selected: widget.isCurrent,
      label: '${widget.node.tag} ${widget.node.transportSummary}',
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
            onTap: widget.disabled || busy ? null : () => run(widget.onTap),
            child: AnimatedContainer(
              duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
              curve: OrbitMotion.out,
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: border, width: _focused ? 1.4 : 1),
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
                        child: Text(
                          widget.node.tag,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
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
                                  text: '中心推荐 · ',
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
                              child: Text(
                                delayLabel ??
                                    (widget.node.isDefault
                                        ? '默认节点'
                                        : widget.profileName),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: delayLabel != null
                                    ? OrbitFonts.mono(
                                        context,
                                        size: 12,
                                        weight: FontWeight.w600,
                                        color: widget.probing
                                            ? t.accentPrimary
                                            : _delayColor(t),
                                      )
                                    : TextStyle(
                                        fontSize: 12,
                                        color: t.textMuted,
                                      ),
                              ),
                            ),
                            if (widget.onProbeSingle != null && _hovered) ...[
                              const SizedBox(width: 6),
                              Tooltip(
                                message: '单独测速',
                                child: OrbitInkWell(
                                  mouseCursor: SystemMouseCursors.click,
                                  borderRadius: BorderRadius.circular(4),
                                  onTap: widget.onProbeSingle,
                                  child: Padding(
                                    padding: const EdgeInsets.all(2),
                                    child: Icon(
                                      LucideIcons.gauge,
                                      size: 13,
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
    );
  }
}
