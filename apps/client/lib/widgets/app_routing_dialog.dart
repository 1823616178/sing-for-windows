import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:path/path.dart' as p;

import '../models/client_models.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

/// Obsidian Gold Windows Per-App / Process routing dialog.
Future<void> showAppRoutingDialog(
  BuildContext context, {
  required AppRouting initial,
  required ProxyMode currentProxyMode,
  required Future<List<WindowsAppEntry>> Function() loadApps,
  required Future<bool> Function(AppRouting) onSave,
}) {
  final editor = GlobalKey<_AppRoutingEditorState>();
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    barrierColor: Colors.black.withValues(alpha: 0.62),
    builder: (ctx) {
      final t = ctx.orbit;
      return Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 660, maxHeight: 740),
          child: Container(
            decoration: BoxDecoration(
              color: t.surface1,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: t.accentPrimaryRing),
              boxShadow: const [
                BoxShadow(
                  color: Color(0xAA000000),
                  blurRadius: 28,
                  offset: Offset(0, 14),
                ),
              ],
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(
                  color: t.surfaceChrome,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 11,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        LucideIcons.layers,
                        size: 17,
                        color: t.accentPrimary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '区分软件代理（Windows 进程分流）',
                          style: OrbitFonts.heading(ctx, size: 15),
                        ),
                      ),
                      OrbitIconButton(
                        tooltip: '关闭',
                        onPressed: () => Navigator.of(ctx).pop(),
                        icon: Icon(
                          LucideIcons.x,
                          size: 16,
                          color: t.textSecondary,
                        ),
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 28,
                          minHeight: 28,
                        ),
                      ),
                    ],
                  ),
                ),
                Divider(height: 1, thickness: 1, color: t.borderSubtle),
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(18, 14, 18, 16),
                    child: _AppRoutingEditor(
                      key: editor,
                      initial: initial,
                      currentProxyMode: currentProxyMode,
                      loadApps: loadApps,
                    ),
                  ),
                ),
                Divider(height: 1, thickness: 1, color: t.borderSubtle),
                Container(
                  color: t.surfaceChrome,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 11,
                  ),
                  child: Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OrbitButton(
                        label: '取消',
                        onPressed: () => Navigator.of(ctx).pop(),
                      ),
                      OrbitButton(
                        label: '保存软件规则',
                        icon: LucideIcons.check,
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
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

class _AppRoutingEditor extends StatefulWidget {
  const _AppRoutingEditor({
    super.key,
    required this.initial,
    required this.currentProxyMode,
    required this.loadApps,
  });

  final AppRouting initial;
  final ProxyMode currentProxyMode;
  final Future<List<WindowsAppEntry>> Function() loadApps;

  @override
  State<_AppRoutingEditor> createState() => _AppRoutingEditorState();
}

class _AppRoutingEditorState extends State<_AppRoutingEditor> {
  final TextEditingController _manualInput = TextEditingController();
  final TextEditingController _searchInput = TextEditingController();

  late final List<AppRule> _rules = widget.initial.rules.toList();
  late IpTarget? _fallback = widget.initial.fallback;

  AppMatchKind _matchKind = AppMatchKind.processName;
  AppRuleTarget _target = AppRuleTarget.direct;
  bool _onlyRunning = true;
  bool _hideSystem = true;
  String _searchQuery = '';
  bool _loadingApps = true;
  bool _saving = false;
  String? _error;
  List<WindowsAppEntry> _discovered = const [];

  @override
  void initState() {
    super.initState();
    _refreshApps();
  }

  @override
  void dispose() {
    _manualInput.dispose();
    _searchInput.dispose();
    super.dispose();
  }

  Future<void> _refreshApps() async {
    setState(() => _loadingApps = true);
    try {
      final list = await widget.loadApps();
      if (!mounted) return;
      setState(() {
        _discovered = list;
        _loadingApps = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loadingApps = false);
    }
  }

  bool _addOrUpdateRule({
    required String rawValue,
    required AppMatchKind matchKind,
    required AppRuleTarget target,
    String? label,
  }) {
    final normalized = normalizeWindowsProcessValue(rawValue, matchKind);
    if (normalized.value == null) {
      setState(() => _error = normalized.error ?? '无效的软件规则');
      return false;
    }
    final value = normalized.value!;
    final existingIdx = _rules.indexWhere(
      (r) =>
          r.matchKind == matchKind &&
          r.value.toLowerCase() == value.toLowerCase(),
    );
    if (existingIdx < 0 && _rules.length >= maxWindowsAppRules) {
      setState(() => _error = '最多可添加 $maxWindowsAppRules 条软件分流规则');
      return false;
    }
    setState(() {
      final cleanLabel = label?.trim();
      final rule = AppRule(
        value: value,
        matchKind: matchKind,
        target: target,
        label: cleanLabel != null && cleanLabel.isNotEmpty ? cleanLabel : null,
      );
      if (existingIdx >= 0) {
        _rules[existingIdx] = rule;
      } else {
        _rules.insert(0, rule);
      }
      _error = null;
    });
    return true;
  }

  bool _addFromManualInput() {
    final ok = _addOrUpdateRule(
      rawValue: _manualInput.text,
      matchKind: _matchKind,
      target: _target,
    );
    if (ok) _manualInput.clear();
    return ok;
  }

  Future<void> _pickExeFile() async {
    const group = XTypeGroup(label: 'Windows 程序 (.exe)', extensions: ['exe']);
    final file = await openFile(acceptedTypeGroups: [group]);
    if (file == null || !mounted) return;
    final fullPath = file.path;
    final exeName = p.basename(fullPath);
    final stem = p.basenameWithoutExtension(fullPath);
    final raw = _matchKind == AppMatchKind.processPath ? fullPath : exeName;
    _addOrUpdateRule(
      rawValue: raw,
      matchKind: _matchKind,
      target: _target,
      label: stem,
    );
  }

  AppRouting? finish() {
    if (_saving) return null;
    if (_manualInput.text.trim().isNotEmpty && !_addFromManualInput()) {
      return null;
    }
    if (_rules.isEmpty && _fallback != null) {
      setState(() => _error = '请先添加至少一个软件，或将其余软件设为「跟随配置」');
      return null;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    return AppRouting(
      rules: List<AppRule>.unmodifiable(_rules),
      fallback: _rules.isEmpty ? null : _fallback,
    );
  }

  void saveFailed() => setState(() {
    _saving = false;
    _error = '保存失败，请检查规则后重试';
  });

  List<WindowsAppEntry> _filteredDiscovered() {
    final q = _searchQuery.trim().toLowerCase();
    return _discovered
        .where((app) {
          if (_onlyRunning && !app.running) return false;
          if (_hideSystem && app.isSystem) return false;
          if (q.isEmpty) return true;
          return app.displayName.toLowerCase().contains(q) ||
              app.processName.toLowerCase().contains(q) ||
              (app.processPath?.toLowerCase().contains(q) ?? false);
        })
        .toList(growable: false);
  }

  AppRuleTarget? _currentTargetFor(WindowsAppEntry app) {
    final val =
        _matchKind == AppMatchKind.processPath && app.processPath != null
        ? app.processPath!
        : app.processName;
    for (final r in _rules) {
      if (r.matchKind == _matchKind &&
          r.value.toLowerCase() == val.toLowerCase()) {
        return r.target;
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final discovered = _filteredDiscovered();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        OrbitBanner(
          tone: widget.currentProxyMode == ProxyMode.tun
              ? OrbitBannerTone.notice
              : OrbitBannerTone.warning,
          message: widget.currentProxyMode == ProxyMode.tun
              ? '当前为全局网卡（TUN）模式：所有软件流量均会经过内核，可按进程名或完整路径精准直连、代理或拦截。'
              : '当前为本地代理模式：仅遵循系统代理或手动填写本地代理地址的软件会经过内核；如需区分游戏、命令行或全部桌面软件，请切至「全局网卡（TUN）」。',
        ),
        const SizedBox(height: 12),
        OrbitBox(
          backgroundColor: t.appBg,
          borderColor: t.borderSubtle,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Wrap(
            spacing: 12,
            runSpacing: 8,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '未列出软件的处理方式',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: t.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    switch (_fallback) {
                      null => '黑名单/混合模式：已添加软件按下方规则，其余软件继续走配置分流',
                      IpTarget.direct => '白名单模式（仅代理已选）：仅设为「代理」的软件走代理，其余软件全部直连',
                      IpTarget.proxy => '除设为「直连/拦截」的软件外，其余软件全部走当前代理节点',
                    },
                    style: TextStyle(fontSize: 11.5, color: t.textSecondary),
                  ),
                ],
              ),
              OrbitSegmentedControl<IpTarget?>(
                value: _fallback,
                onChanged: (next) => setState(() {
                  _fallback = next;
                  _error = null;
                }),
                options: const [
                  OrbitSegmentOption(value: null, label: '跟随配置'),
                  OrbitSegmentOption(
                    value: IpTarget.direct,
                    label: '其余直连（仅代理已选）',
                  ),
                  OrbitSegmentOption(value: IpTarget.proxy, label: '其余代理'),
                ],
              ),
            ],
          ),
        ),
        if (_fallback != null) ...[
          const SizedBox(height: 8),
          const OrbitBanner(
            tone: OrbitBannerTone.notice,
            message: '已启用未列出软件兜底规则：配置原有的宽泛订阅分流将被跳过，上方已配置的软件直连/代理/拦截与自定义 IP 规则仍优先执行。',
          ),
        ],
        if (_error != null) ...[
          const SizedBox(height: 10),
          OrbitBanner(tone: OrbitBannerTone.error, message: _error!),
        ],
        const SizedBox(height: 12),
        // Configured rules list
        Row(
          children: [
            Expanded(
              child: Text(
                '已配置的软件规则（${_rules.length}）',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: t.accentPrimary,
                ),
              ),
            ),
            if (_rules.isNotEmpty)
              OrbitButton(
                label: '清空全部',
                compact: true,
                style: OrbitButtonStyle.link,
                onPressed: () => setState(() {
                  _rules.clear();
                  _fallback = null;
                  _error = null;
                }),
              ),
          ],
        ),
        const SizedBox(height: 6),
        if (_rules.isEmpty)
          OrbitBox(
            backgroundColor: t.appBg,
            borderColor: t.borderSubtle,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            child: Text(
              '尚未添加软件规则。可在下方从运行中/已安装软件一键添加，或选择 .exe / 手动输入进程名。',
              style: TextStyle(fontSize: 12, color: t.textMuted),
            ),
          )
        else
          OrbitBox(
            backgroundColor: t.appBg,
            borderColor: t.borderSubtle,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 190),
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: _rules.length,
                separatorBuilder: (_, _) =>
                    Divider(height: 1, color: t.borderSubtle),
                itemBuilder: (context, index) {
                  final rule = _rules[index];
                  return Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 7,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      rule.displayTitle,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w600,
                                        color: t.textPrimary,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  OrbitTag(
                                    label: rule.matchKind.label,
                                    muted: true,
                                  ),
                                ],
                              ),
                              if (rule.displayTitle != rule.value) ...[
                                const SizedBox(height: 2),
                                Text(
                                  rule.value,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: OrbitFonts.mono(
                                    context,
                                    size: 11,
                                    color: t.textMuted,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        OrbitSegmentedControl<AppRuleTarget>(
                          value: rule.target,
                          onChanged: (next) => setState(() {
                            _rules[index] = rule.copyWith(target: next);
                          }),
                          options: const [
                            OrbitSegmentOption(
                              value: AppRuleTarget.direct,
                              label: '直连',
                            ),
                            OrbitSegmentOption(
                              value: AppRuleTarget.proxy,
                              label: '代理',
                            ),
                            OrbitSegmentOption(
                              value: AppRuleTarget.block,
                              label: '拦截',
                            ),
                          ],
                        ),
                        const SizedBox(width: 4),
                        OrbitIconButton(
                          tooltip: '删除规则',
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 28,
                            minHeight: 28,
                          ),
                          icon: Icon(
                            LucideIcons.trash2,
                            size: 14,
                            color: t.error,
                          ),
                          onPressed: () => setState(() {
                            _rules.removeAt(index);
                            if (_rules.isEmpty) _fallback = null;
                          }),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
        const SizedBox(height: 14),
        // Manual input + .exe picker
        Text(
          '手动添加或浏览程序（.exe）',
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
            color: t.accentPrimary,
          ),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            OrbitSegmentedControl<AppMatchKind>(
              value: _matchKind,
              onChanged: (next) => setState(() => _matchKind = next),
              options: const [
                OrbitSegmentOption(
                  value: AppMatchKind.processName,
                  label: '按进程名',
                ),
                OrbitSegmentOption(
                  value: AppMatchKind.processPath,
                  label: '按完整路径',
                ),
              ],
            ),
            OrbitSegmentedControl<AppRuleTarget>(
              value: _target,
              onChanged: (next) => setState(() => _target = next),
              options: const [
                OrbitSegmentOption(value: AppRuleTarget.direct, label: '直连'),
                OrbitSegmentOption(value: AppRuleTarget.proxy, label: '代理'),
                OrbitSegmentOption(value: AppRuleTarget.block, label: '拦截'),
              ],
            ),
            OrbitButton(
              label: '选择 .exe',
              icon: LucideIcons.fileText,
              compact: true,
              onPressed: _pickExeFile,
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: OrbitTextField(
                controller: _manualInput,
                hintText: _matchKind == AppMatchKind.processName
                    ? '输入进程名，如 chrome.exe、WeChat.exe'
                    : r'输入完整路径，如 C:\Program Files\...\app.exe',
                onSubmitted: (_) => _addFromManualInput(),
              ),
            ),
            const SizedBox(width: 8),
            OrbitButton(
              label: '添加',
              icon: LucideIcons.plus,
              style: OrbitButtonStyle.tinted,
              onPressed: _addFromManualInput,
            ),
          ],
        ),
        const SizedBox(height: 14),
        // Discovered Windows apps quick picker
        Row(
          children: [
            Expanded(
              child: Text(
                '从本机软件一键添加（${discovered.length}）',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: t.accentPrimary,
                ),
              ),
            ),
            OrbitButton(
              label: _loadingApps ? '扫描中…' : '刷新列表',
              icon: LucideIcons.refreshCw,
              compact: true,
              onPressed: _loadingApps ? null : _refreshApps,
            ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 10,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            OrbitSegmentedControl<bool>(
              value: _onlyRunning,
              onChanged: (v) => setState(() => _onlyRunning = v),
              options: const [
                OrbitSegmentOption(value: true, label: '运行中'),
                OrbitSegmentOption(value: false, label: '全部软件'),
              ],
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '隐藏系统进程',
                  style: TextStyle(fontSize: 12, color: t.textSecondary),
                ),
                const SizedBox(width: 6),
                OrbitSwitch(
                  value: _hideSystem,
                  semanticLabel: '隐藏系统进程',
                  onChanged: (v) => setState(() => _hideSystem = v),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 8),
        OrbitTextField(
          controller: _searchInput,
          hintText: '搜索软件名称、进程名或安装路径…',
          prefixIcon: LucideIcons.search,
          onChanged: (v) => setState(() => _searchQuery = v),
        ),
        const SizedBox(height: 8),
        OrbitBox(
          backgroundColor: t.appBg,
          borderColor: t.borderSubtle,
          child: SizedBox(
            height: 210,
            child: _loadingApps
                ? Center(
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: t.accentPrimary,
                    ),
                  )
                : discovered.isEmpty
                ? Center(
                    child: Text(
                      _discovered.isEmpty
                          ? '未扫描到可用程序，可点击「选择 .exe」或上方手动添加'
                          : '当前筛选条件下没有匹配的软件',
                      style: TextStyle(fontSize: 12, color: t.textMuted),
                    ),
                  )
                : ListView.separated(
                    itemCount: discovered.length,
                    separatorBuilder: (_, _) =>
                        Divider(height: 1, color: t.borderSubtle),
                    itemBuilder: (context, index) {
                      final app = discovered[index];
                      final currentTarget = _currentTargetFor(app);
                      final usePath =
                          _matchKind == AppMatchKind.processPath &&
                          app.processPath != null &&
                          app.processPath!.isNotEmpty;
                      final ruleValue = usePath
                          ? app.processPath!
                          : app.processName;
                      final ruleKind = usePath
                          ? AppMatchKind.processPath
                          : AppMatchKind.processName;

                      return Padding(
                        key: ValueKey('windows-app-${app.processName}'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 7,
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Flexible(
                                        child: Text(
                                          app.displayName,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12.5,
                                            fontWeight: FontWeight.w600,
                                            color: t.textPrimary,
                                          ),
                                        ),
                                      ),
                                      if (app.running) ...[
                                        const SizedBox(width: 6),
                                        const OrbitTag(label: '运行中'),
                                      ],
                                      if (app.isSystem) ...[
                                        const SizedBox(width: 6),
                                        const OrbitTag(
                                          label: '系统',
                                          muted: true,
                                        ),
                                      ],
                                    ],
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    app.processPath ?? app.processName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: OrbitFonts.mono(
                                      context,
                                      size: 10.5,
                                      color: t.textMuted,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            Wrap(
                              spacing: 4,
                              children: [
                                for (final act in AppRuleTarget.values)
                                  OrbitButton(
                                    label: act.label,
                                    compact: true,
                                    style: currentTarget == act
                                        ? (act == AppRuleTarget.block
                                              ? OrbitButtonStyle.danger
                                              : OrbitButtonStyle.primary)
                                        : OrbitButtonStyle.secondary,
                                    onPressed: () => _addOrUpdateRule(
                                      rawValue: ruleValue,
                                      matchKind: ruleKind,
                                      target: act,
                                      label: app.displayName,
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
        ),
      ],
    );
  }
}
