import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

Future<void> showIpRoutingDialog(
  BuildContext context,
  IpRouting initial,
  Future<bool> Function(IpRouting) onSave,
) {
  final editor = GlobalKey<_IpEditorState>();
  return showOrbitModal<void>(
    context: context,
    title: '自定义 IP 分流',
    icon: LucideIcons.gitFork,
    barrierDismissible: false,
    body: _IpEditor(key: editor, initial: initial),
    actions: [
      OrbitButton(label: '取消', onPressed: () => Navigator.of(context).pop()),
      OrbitButton(
        label: '保存规则',
        style: OrbitButtonStyle.primary,
        onPressed: () async {
          final state = editor.currentState!;
          final routing = state.finish();
          if (routing == null) return;
          final saved = await onSave(routing);
          if (!state.mounted) return;
          if (saved) {
            Navigator.of(state.context).pop();
          } else {
            state.saveFailed();
          }
        },
      ),
    ],
  );
}

class _IpEditor extends StatefulWidget {
  const _IpEditor({super.key, required this.initial});
  final IpRouting initial;

  @override
  State<_IpEditor> createState() => _IpEditorState();
}

class _IpEditorState extends State<_IpEditor> {
  final address = TextEditingController();
  final scroll = ScrollController();
  late final rules = widget.initial.rules.toList();
  late IpTarget? fallback = widget.initial.fallback;
  IpTarget target = IpTarget.direct;
  int? editing;
  String? error;
  bool saving = false;

  @override
  void dispose() {
    address.dispose();
    scroll.dispose();
    super.dispose();
  }

  void resetInput() {
    address.clear();
    editing = null;
    error = null;
  }

  bool addOrUpdate() {
    final cidr = normalizeIpCidr(address.text);
    if (cidr == null) {
      setState(() => error = '请输入有效 IP 或网段起始地址，例如 198.51.100.0/24');
      return false;
    }
    final duplicate = rules.indexWhere((rule) => rule.cidr == cidr);
    if (duplicate >= 0 && duplicate != editing) {
      setState(() => error = '与第 ${duplicate + 1} 条规则重复，请直接编辑该条规则');
      return false;
    }
    if (editing == null && rules.length >= 1024) {
      setState(() => error = '最多可添加 1024 条 IP 分流规则');
      return false;
    }
    setState(() {
      final rule = (cidr: cidr, target: target);
      if (editing == null) {
        rules.add(rule);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && scroll.hasClients) {
            scroll.jumpTo(scroll.position.maxScrollExtent);
          }
        });
      } else {
        rules[editing!] = rule;
      }
      resetInput();
    });
    return true;
  }

  IpRouting? finish() {
    if (saving) return null;
    if ((editing != null || address.text.trim().isNotEmpty) && !addOrUpdate()) {
      return null;
    }
    setState(() => saving = true);
    return IpRouting(rules: List.unmodifiable(rules), fallback: fallback);
  }

  void saveFailed() => setState(() {
    saving = false;
    error = '保存失败，请检查设置后重试';
  });

  Widget ruleRow(int index) {
    final t = context.orbit;
    final rule = rules[index];
    final direct = rule.target == IpTarget.direct;
    Widget action(String label, IconData icon, VoidCallback? callback) =>
        OrbitIconButton(
          tooltip: label,
          icon: Icon(icon, size: 15),
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(width: 29, height: 32),
          onPressed: editing == null && callback != null
              ? () => setState(callback)
              : null,
        );
    return ColoredBox(
      color: editing == index ? t.accentPrimaryRing : t.appBg,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        child: Row(
          children: [
            Expanded(
              child: Text(rule.cidr, style: OrbitFonts.mono(context, size: 12)),
            ),
            const SizedBox(width: 4),
            Text(
              direct ? '直连' : '代理',
              style: TextStyle(
                fontSize: 12,
                color: direct ? t.textSecondary : t.accentPrimary,
              ),
            ),
            const SizedBox(width: 6),
            action(
              '上移',
              LucideIcons.arrowUp,
              index > 0
                  ? () => rules.insert(index - 1, rules.removeAt(index))
                  : null,
            ),
            action(
              '下移',
              LucideIcons.arrowDown,
              index + 1 < rules.length
                  ? () => rules.insert(index + 1, rules.removeAt(index))
                  : null,
            ),
            action('编辑规则', LucideIcons.pencil, () {
              editing = index;
              address.text = rule.cidr;
              target = rule.target;
              error = null;
            }),
            action('删除规则', LucideIcons.trash2, () {
              rules.removeAt(index);
              if (rules.isEmpty) fallback = null;
              error = null;
            }),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final hint = TextStyle(fontSize: 12, height: 1.5, color: t.textSecondary);
    return AbsorbPointer(
      absorbing: saving,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '适用于本机全部配置。TUN 和本地代理规则模式按目标 IP 从上到下匹配，首条命中生效。本地代理全局和直连模式优先。'
            '保存后按自动重连设置生效，重连时会短暂断网。',
            style: hint,
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('ip-address'),
            controller: address,
            style: OrbitFonts.mono(context, size: 13),
            onSubmitted: (_) => addOrUpdate(),
            onChanged: (_) {
              if (error != null) setState(() => error = null);
            },
            decoration: InputDecoration(
              isDense: true,
              hintText: 'IPv4、IPv6 或 CIDR 网段',
              errorText: error,
              errorMaxLines: 3,
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: OrbitSegmentedControl<IpTarget>(
                  value: target,
                  expand: true,
                  options: const [
                    OrbitSegmentOption(value: IpTarget.direct, label: '直连'),
                    OrbitSegmentOption(value: IpTarget.proxy, label: '代理'),
                  ],
                  onChanged: (value) => setState(() => target = value),
                ),
              ),
              if (editing != null)
                OrbitIconButton(
                  tooltip: '取消编辑',
                  icon: const Icon(LucideIcons.x, size: 16),
                  onPressed: () => setState(resetInput),
                ),
              const SizedBox(width: 8),
              OrbitButton(
                compact: true,
                label: editing == null ? '添加规则' : '确认修改',
                onPressed: () {
                  addOrUpdate();
                },
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (rules.isEmpty)
            Text('还没有自定义规则，当前沿用原配置。', style: hint)
          else ...[
            Text('匹配顺序 · ${rules.length} 条', style: hint),
            const SizedBox(height: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 160),
              child: ListView.separated(
                controller: scroll,
                shrinkWrap: true,
                itemCount: rules.length,
                itemBuilder: (_, index) => ruleRow(index),
                separatorBuilder: (_, _) =>
                    Divider(height: 1, color: t.borderSubtle),
              ),
            ),
            const SizedBox(height: 14),
            Text('未命中规则的流量', style: hint),
            const SizedBox(height: 6),
            OrbitSegmentedControl<IpTarget?>(
              value: fallback,
              expand: true,
              options: const [
                OrbitSegmentOption(value: null, label: '跟随配置'),
                OrbitSegmentOption(value: IpTarget.direct, label: '其余直连'),
                OrbitSegmentOption(value: IpTarget.proxy, label: '其余代理'),
              ],
              onChanged: (value) => setState(() => fallback = value),
            ),
            const SizedBox(height: 8),
            Text(
              fallback == null
                  ? '原配置开头的嗅探、DNS 接管和私网处理优先。未命中或仅提供域名时继续使用原分流规则。'
                  : '仅保留开头的嗅探、DNS 接管和私网处理。后续分流和拦截规则将被跳过。未匹配到 IP 的域名请求也按此选项处理。',
              style: fallback == null ? hint : hint.copyWith(color: t.warning),
            ),
          ],
        ],
      ),
    );
  }
}
