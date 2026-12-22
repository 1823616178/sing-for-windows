import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../theme/orbit_theme.dart';
import '../widgets/orbit_ui.dart';

/// Full-screen Android Per-App Proxy selector (blacklist / whitelist / off).
class PerAppProxyPage extends StatefulWidget {
  const PerAppProxyPage({super.key, required this.controller});

  final ClientController controller;

  @override
  State<PerAppProxyPage> createState() => _PerAppProxyPageState();
}

class _PerAppProxyPageState extends State<PerAppProxyPage> {
  late PerAppMode _mode;
  late Set<String> _selected;
  late bool _hideSystemApps;
  late bool _hideAppIcons;

  final TextEditingController _searchController = TextEditingController();
  String _query = '';
  bool _loading = true;
  bool _saving = false;
  bool _permissionRestricted = false;
  List<InstalledAppInfo> _installedApps = const [];
  final Map<String, Future<AppIconBytes?>> _iconFutures = {};

  @override
  void initState() {
    super.initState();
    final initial = widget.controller.currentSnapshot.preferences.mobile.perApp;
    _mode = initial.mode;
    _selected = initial.packages
        .where((pkg) => pkg != chengliuAndroidPackageId)
        .toSet();
    _hideSystemApps = initial.hideSystemApps;
    _hideAppIcons = initial.hideAppIcons;
    _loadApps();
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadApps() async {
    setState(() => _loading = true);
    try {
      final result = await widget.controller.listInstalledApps();
      if (!mounted) return;
      setState(() {
        _installedApps = result.apps
            .where((app) => app.packageName != chengliuAndroidPackageId)
            .toList(growable: false);
        _permissionRestricted = result.permissionRestricted;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  Future<AppIconBytes?> _iconFor(String packageName) {
    return _iconFutures.putIfAbsent(
      packageName,
      () => widget.controller.getAppIcon(packageName),
    );
  }

  List<InstalledAppInfo> _visibleApps() {
    final installedSet = {for (final app in _installedApps) app.packageName};
    final removedSelected =
        _selected
            .where((pkg) => !installedSet.contains(pkg))
            .map(
              (pkg) => InstalledAppInfo(
                packageName: pkg,
                appName: pkg,
                isSystem: false,
                isRemoved: true,
              ),
            )
            .toList()
          ..sort((a, b) => a.packageName.compareTo(b.packageName));

    final q = _query.trim().toLowerCase();
    bool matches(InstalledAppInfo app) {
      if (!app.isRemoved && _hideSystemApps && app.isSystem) {
        if (!_selected.contains(app.packageName)) return false;
      }
      if (q.isEmpty) return true;
      return app.appName.toLowerCase().contains(q) ||
          app.packageName.toLowerCase().contains(q);
    }

    final installedFiltered = _installedApps.where(matches).toList();
    final selectedInstalled = <InstalledAppInfo>[];
    final unselectedInstalled = <InstalledAppInfo>[];
    for (final app in installedFiltered) {
      if (_selected.contains(app.packageName)) {
        selectedInstalled.add(app);
      } else {
        unselectedInstalled.add(app);
      }
    }
    int byName(InstalledAppInfo a, InstalledAppInfo b) =>
        a.appName.toLowerCase().compareTo(b.appName.toLowerCase());
    selectedInstalled.sort(byName);
    unselectedInstalled.sort(byName);

    return [
      ...removedSelected.where(matches),
      ...selectedInstalled,
      ...unselectedInstalled,
    ];
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final sorted = _selected.toList()..sort();
      final current = widget.controller.currentSnapshot.preferences.mobile;
      final next = current.copyWith(
        perApp: PerAppSettings(
          mode: _mode,
          packages: List<String>.unmodifiable(sorted),
          hideSystemApps: _hideSystemApps,
          hideAppIcons: _hideAppIcons,
        ),
      );
      final ok = await widget.controller.updateMobileSettings(
        next,
        toastLabel: '分应用代理设置',
      );
      if (mounted && ok) {
        Navigator.of(context).pop(true);
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _exportSelection() async {
    final sorted = _selected.toList()..sort();
    await Clipboard.setData(ClipboardData(text: sorted.join('\n')));
    widget.controller.showToast(
      sorted.isEmpty
          ? '当前没有已选应用'
          : '已复制 ${sorted.length} 个应用包名到剪贴板',
    );
  }

  Future<void> _importSelection() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = data?.text ?? '';
    if (raw.trim().isEmpty) {
      widget.controller.showToast('剪贴板为空，未导入包名');
      return;
    }
    final tokens = raw
        .split(RegExp(r'[\s,;]+'))
        .map((e) => e.trim())
        .where(
          (e) =>
              e.isNotEmpty &&
              e.contains('.') &&
              e != chengliuAndroidPackageId &&
              RegExp(r'^[a-zA-Z0-9_.-]+$').hasMatch(e),
        )
        .toSet();
    if (tokens.isEmpty) {
      widget.controller.showToast('剪贴板中未找到有效的应用包名');
      return;
    }
    setState(() => _selected.addAll(tokens));
    widget.controller.showToast('已导入 ${tokens.length} 个应用包名');
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final visible = _visibleApps();
    final modeHint = switch (_mode) {
      PerAppMode.off => '关闭分应用过滤：所有已安装应用（澄流自身除外）均按全局/规则模式经过代理隧道。',
      PerAppMode.exclude =>
        '黑名单（绕过已选）：勾选的应用直接绕过 VPN 隧道走本机直连网络，适合银行、政务或国内高频应用。',
      PerAppMode.include =>
        '白名单（仅代理已选）：仅勾选的应用进入 VPN 隧道，其余应用全部直连。',
    };

    return Scaffold(
      backgroundColor: t.appBg,
      appBar: AppBar(
        backgroundColor: t.surfaceChrome,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        leading: OrbitIconButton(
          tooltip: '返回',
          icon: Icon(LucideIcons.arrowLeft, size: 18, color: t.textPrimary),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: Text('分应用代理', style: OrbitFonts.heading(context, size: 16)),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: OrbitButton(
              label: '保存',
              icon: LucideIcons.check,
              style: OrbitButtonStyle.primary,
              compact: true,
              loading: _saving,
              onPressed: _save,
            ),
          ),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Divider(height: 1, thickness: 1, color: t.borderSubtle),
        ),
      ),
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  OrbitBox(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        OrbitSegmentedControl<PerAppMode>(
                          value: _mode,
                          expand: true,
                          onChanged: (next) => setState(() => _mode = next),
                          options: const [
                            OrbitSegmentOption(
                              value: PerAppMode.off,
                              label: '关闭',
                            ),
                            OrbitSegmentOption(
                              value: PerAppMode.exclude,
                              label: '黑名单绕过',
                            ),
                            OrbitSegmentOption(
                              value: PerAppMode.include,
                              label: '白名单代理',
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Text(
                          modeHint,
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.45,
                            color: t.textSecondary,
                          ),
                        ),
                        const SizedBox(height: 10),
                        Divider(height: 1, color: t.borderSubtle),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 16,
                          runSpacing: 8,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  '隐藏系统应用',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: t.textSecondary,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                OrbitSwitch(
                                  value: _hideSystemApps,
                                  semanticLabel: '隐藏系统应用',
                                  onChanged: (v) =>
                                      setState(() => _hideSystemApps = v),
                                ),
                              ],
                            ),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  '隐藏图标',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: t.textSecondary,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                OrbitSwitch(
                                  value: _hideAppIcons,
                                  semanticLabel: '隐藏应用图标',
                                  onChanged: (v) =>
                                      setState(() => _hideAppIcons = v),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  if (_permissionRestricted) ...[
                    const SizedBox(height: 10),
                    OrbitBanner(
                      tone: OrbitBannerTone.warning,
                      title: '应用列表权限可能受限',
                      message:
                          '当前仅读取到极少应用，部分定制系统（MIUI / ColorOS / HarmonyOS 等）需在应用权限中允许「读取应用列表」。',
                      trailing: Wrap(
                        spacing: 6,
                        children: [
                          OrbitButton(
                            label: '应用设置',
                            compact: true,
                            onPressed: widget.controller.openAppSettings,
                          ),
                          OrbitButton(
                            label: '重试',
                            compact: true,
                            onPressed: _loadApps,
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  OrbitTextField(
                    controller: _searchController,
                    hintText: '搜索应用名称或包名…',
                    prefixIcon: LucideIcons.search,
                    suffix: _query.isNotEmpty
                        ? OrbitIconButton(
                            tooltip: '清空搜索',
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                              minWidth: 32,
                              minHeight: 32,
                            ),
                            icon: Icon(
                              LucideIcons.x,
                              size: 14,
                              color: t.textMuted,
                            ),
                            onPressed: () {
                              _searchController.clear();
                              setState(() => _query = '');
                            },
                          )
                        : null,
                    onChanged: (v) => setState(() => _query = v),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      OrbitTag(
                        icon: LucideIcons.smartphone,
                        label: '已选 ${_selected.length} · 显示 ${visible.length}',
                        muted: _selected.isEmpty,
                      ),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          OrbitButton(
                            label: '全选当前',
                            compact: true,
                            onPressed: visible.isEmpty
                                ? null
                                : () => setState(() {
                                    for (final app in visible) {
                                      if (!app.isRemoved) {
                                        _selected.add(app.packageName);
                                      }
                                    }
                                  }),
                          ),
                          OrbitButton(
                            label: '清空已选',
                            compact: true,
                            onPressed: _selected.isEmpty
                                ? null
                                : () => setState(() => _selected.clear()),
                          ),
                          OrbitButton(
                            label: '导入',
                            icon: LucideIcons.download,
                            compact: true,
                            onPressed: _importSelection,
                          ),
                          OrbitButton(
                            label: '导出',
                            icon: LucideIcons.copy,
                            compact: true,
                            onPressed: _selected.isEmpty
                                ? null
                                : _exportSelection,
                          ),
                        ],
                      ),
                    ],
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: t.borderSubtle),
            Expanded(
              child: _loading
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          CircularProgressIndicator(
                            strokeWidth: 2,
                            color: t.accentPrimary,
                          ),
                          const SizedBox(height: 10),
                          Text(
                            '正在读取已安装应用…',
                            style: TextStyle(fontSize: 12, color: t.textMuted),
                          ),
                        ],
                      ),
                    )
                  : visible.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          _installedApps.isEmpty
                              ? '未检测到可配置的应用列表'
                              : '没有匹配「$_query」的应用',
                          style: TextStyle(
                            fontSize: 13,
                            color: t.textSecondary,
                          ),
                        ),
                      ),
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
                      itemCount: visible.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 6),
                      itemBuilder: (context, index) {
                        final app = visible[index];
                        final checked = _selected.contains(app.packageName);
                        return OrbitBox(
                          borderColor: checked
                              ? t.accentPrimaryRing
                              : t.borderSubtle,
                          backgroundColor: checked ? t.surface2 : t.surface1,
                          child: InkWell(
                            onTap: () => setState(() {
                              if (checked) {
                                _selected.remove(app.packageName);
                              } else {
                                _selected.add(app.packageName);
                              }
                            }),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 9,
                              ),
                              child: Row(
                                children: [
                                  if (!_hideAppIcons) ...[
                                    _LazyAppIcon(
                                      packageName: app.packageName,
                                      isRemoved: app.isRemoved,
                                      loader: _iconFor,
                                    ),
                                    const SizedBox(width: 10),
                                  ],
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            Flexible(
                                              child: Text(
                                                app.appName,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 13,
                                                  fontWeight: FontWeight.w600,
                                                  color: t.textPrimary,
                                                ),
                                              ),
                                            ),
                                            if (app.isRemoved) ...[
                                              const SizedBox(width: 6),
                                              const OrbitTag(
                                                label: '已卸载',
                                                warning: true,
                                              ),
                                            ] else if (app.isSystem) ...[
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
                                          app.packageName,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: OrbitFonts.mono(
                                            context,
                                            size: 11,
                                            color: t.textMuted,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  Checkbox(
                                    value: checked,
                                    onChanged: (v) => setState(() {
                                      if (v == true) {
                                        _selected.add(app.packageName);
                                      } else {
                                        _selected.remove(app.packageName);
                                      }
                                    }),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _LazyAppIcon extends StatelessWidget {
  const _LazyAppIcon({
    required this.packageName,
    required this.isRemoved,
    required this.loader,
  });

  final String packageName;
  final bool isRemoved;
  final Future<AppIconBytes?> Function(String packageName) loader;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    Widget fallback() => Container(
      width: 34,
      height: 34,
      decoration: BoxDecoration(
        color: t.appBg,
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: t.borderSubtle),
      ),
      alignment: Alignment.center,
      child: Icon(
        isRemoved ? LucideIcons.circleAlert : LucideIcons.smartphone,
        size: 16,
        color: isRemoved ? t.warning : t.textMuted,
      ),
    );
    if (isRemoved) return fallback();
    return FutureBuilder<AppIconBytes?>(
      future: loader(packageName),
      builder: (context, snapshot) {
        final bytes = snapshot.data;
        if (bytes == null || bytes.isEmpty) return fallback();
        return ClipRRect(
          borderRadius: BorderRadius.circular(7),
          child: Image.memory(
            bytes,
            width: 34,
            height: 34,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => fallback(),
          ),
        );
      },
    );
  }
}
