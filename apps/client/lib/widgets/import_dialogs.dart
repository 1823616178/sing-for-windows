import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';
import 'portal_login.dart';

/// Multi-step import workflow enforcing HTTP consent, preview, rule-set confirmation,
/// controlled kernel check, and atomic commit (docs/01-product.md & 03-core-config.md).
Future<void> showImportConfigFlow(
  BuildContext context,
  ClientController controller,
) async {
  final choice = await showOrbitModal<String>(
    context: context,
    title: '添加配置',
    icon: LucideIcons.filePlus,
    body: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '登录 SBM 获取节点，或导入 sing-box JSON。确认预览前不会启用配置。',
          style: TextStyle(fontSize: 12.5, color: context.orbit.textSecondary),
        ),
        const SizedBox(height: 14),
        OrbitBox(
          child: Column(
            children: [
              _SourceChoiceRow(
                icon: LucideIcons.userRound,
                title: '登录 SBM 获取配置',
                subtitle: '使用用户门户账号获取 Windows TUN 配置',
                onTap: () => Navigator.of(context).pop('portal'),
              ),
              Divider(height: 1, color: context.orbit.border),
              _SourceChoiceRow(
                icon: LucideIcons.fileCode,
                title: '从本地 JSON 文件导入',
                subtitle: '选择本机 sing-box 配置文件（上限 2 MiB）',
                onTap: () => Navigator.of(context).pop('file'),
              ),
              Divider(height: 1, color: context.orbit.border),
              _SourceChoiceRow(
                icon: LucideIcons.globe,
                title: '从 URL 导入',
                subtitle: '支持 HTTPS；明文 HTTP 需先确认风险',
                onTap: () => Navigator.of(context).pop('url'),
              ),
            ],
          ),
        ),
      ],
    ),
    actions: [
      OrbitButton(label: '取消', onPressed: () => Navigator.of(context).pop()),
    ],
  );

  if (!context.mounted || choice == null) return;

  if (choice == 'portal') {
    await showPortalImportFlow(context, controller);
  } else if (choice == 'file') {
    await importFromLocalFileFlow(context, controller);
  } else if (choice == 'url') {
    await importFromUrlFlow(context, controller);
  }
}

Future<void> importFromLocalFileFlow(
  BuildContext context,
  ClientController controller,
) async {
  const typeGroup = XTypeGroup(label: 'JSON', extensions: ['json']);
  final file = await openFile(acceptedTypeGroups: [typeGroup]);
  if (!context.mounted || file == null) return;
  try {
    final preview = await controller.previewImportFile(file.path);
    if (!context.mounted) return;
    await _showPreviewAndStageModal(context, controller, preview);
  } catch (e) {
    controller.showToast(e.toString());
  }
}

Future<void> importFromUrlFlow(
  BuildContext context,
  ClientController controller,
) => _showUrlInputModal(context, controller);

Future<void> completeImportPreviewFlow(
  BuildContext context,
  ClientController controller,
  ImportPreview preview, {
  int? expectedRevision,
}) => _showPreviewAndStageModal(
  context,
  controller,
  preview,
  expectedRevision: expectedRevision,
);

Future<void> showPortalImportFlow(
  BuildContext context,
  ClientController controller, {
  ProfileSummary? profile,
  String? server,
  String? host,
  bool hostIsHttp = false,
}) async {
  final preview = await showPortalLogin(
    context,
    controller,
    profile: profile,
    server: server,
    host: host,
    hostIsHttp: hostIsHttp,
  );
  if (!context.mounted || preview == null) return;
  await _showPreviewAndStageModal(
    context,
    controller,
    preview,
    expectedRevision: profile?.revision,
  );
}

Future<void> _showUrlInputModal(
  BuildContext context,
  ClientController controller,
) async {
  var url = '';
  final rawUrl = await showOrbitModal<String>(
    context: context,
    title: '从 URL 导入配置',
    icon: LucideIcons.globe,
    body: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '请输入 sing-box JSON 地址。推荐使用可信 HTTPS 链接；禁止在链接中携带用户名或密码。',
          style: TextStyle(fontSize: 12.5, color: context.orbit.textSecondary),
        ),
        const SizedBox(height: 12),
        _OrbitTextField(
          onChanged: (value) => url = value,
          hintText: 'https://example.com/config.json',
          autofocus: true,
        ),
      ],
    ),
    actions: [
      OrbitButton(label: '取消', onPressed: () => Navigator.of(context).pop()),
      OrbitButton(
        label: '下一步',
        style: OrbitButtonStyle.primary,
        onPressed: () => Navigator.of(context).pop(url.trim()),
      ),
    ],
  );
  if (!context.mounted || rawUrl == null || rawUrl.isEmpty) return;

  bool allowHttp = false;
  if (rawUrl.toLowerCase().startsWith('http://')) {
    final consented = await showOrbitModal<bool>(
      context: context,
      title: '确认明文来源',
      icon: LucideIcons.shieldAlert,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const OrbitBanner(
            tone: OrbitBannerTone.warning,
            message: 'HTTP 内容可能被读取或替换。建议改用可信 HTTPS 地址或本地文件。',
          ),
          const SizedBox(height: 10),
          Text(
            '若继续，客户端仅会请求该地址并先进入预览，不会自动启用或连接。',
            style: TextStyle(
              fontSize: 12.5,
              color: context.orbit.textSecondary,
            ),
          ),
        ],
      ),
      actions: [
        OrbitButton(
          label: '返回修改',
          onPressed: () => Navigator.of(context).pop(false),
        ),
        OrbitButton(
          label: '了解风险并继续',
          style: OrbitButtonStyle.primary,
          onPressed: () => Navigator.of(context).pop(true),
        ),
      ],
    );
    if (!context.mounted || consented != true) return;
    allowHttp = true;
  }

  try {
    final preview = await controller.previewImportUrl(
      rawUrl,
      allowHttp: allowHttp,
    );
    if (!context.mounted) return;
    await _showPreviewAndStageModal(context, controller, preview);
  } catch (e) {
    controller.showToast(e.toString());
  }
}

/// Preview refresh for an existing profile (keeps active connection running!).
Future<void> showRefreshProfileFlow(
  BuildContext context,
  ClientController controller,
  ProfileSummary profile,
) async {
  bool allowHttp = false;
  if (profile.sourceIsHttp) {
    final consented = await showOrbitModal<bool>(
      context: context,
      title: '确认刷新明文来源',
      icon: LucideIcons.refreshCw,
      body: const OrbitBanner(
        tone: OrbitBannerTone.warning,
        message: 'HTTP 内容可能被读取或替换。本次刷新仅生成候选预览，不会中断当前连接或覆盖已确认版本。',
      ),
      actions: [
        OrbitButton(
          label: '取消',
          onPressed: () => Navigator.of(context).pop(false),
        ),
        OrbitButton(
          label: '了解风险并预览',
          style: OrbitButtonStyle.primary,
          onPressed: () => Navigator.of(context).pop(true),
        ),
      ],
    );
    if (!context.mounted || consented != true) return;
    allowHttp = true;
  }

  try {
    final preview = await controller.refreshProfilePreview(
      profile.id,
      allowHttp: allowHttp,
    );
    if (!context.mounted) return;
    await _showPreviewAndStageModal(
      context,
      controller,
      preview,
      expectedRevision: profile.revision,
    );
  } catch (e) {
    if (!context.mounted) return;
    if (e is ClientError &&
        const {
          'portal_session_expired',
          'portal_signed_out',
        }.contains(e.code)) {
      await showPortalImportFlow(context, controller, profile: profile);
      return;
    }
    controller.showToast(e.toString());
  }
}

Future<void> _showPreviewAndStageModal(
  BuildContext context,
  ClientController controller,
  ImportPreview preview, {
  int? expectedRevision,
}) async {
  var name = preview.suggestedName;
  bool consentHttpRules = !preview.summary.hasHttpRules;
  bool staging = false;
  String? stageError;

  final stageResult = await showDialog<StageResult>(
    context: context,
    barrierDismissible: false,
    barrierColor: Colors.black.withValues(alpha: 0.62),
    builder: (ctx) {
      return StatefulBuilder(
        builder: (ctx, setLocal) {
          final t = ctx.orbit;
          final s = preview.summary;
          return Dialog(
            backgroundColor: Colors.transparent,
            insetPadding: const EdgeInsets.symmetric(
              horizontal: 16,
              vertical: 24,
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Container(
                decoration: BoxDecoration(
                  color: t.surface1,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: t.accentPrimaryRing),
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
                            LucideIcons.fileCheck,
                            size: 17,
                            color: t.accentPrimary,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              expectedRevision != null ? '更新预览' : '导入预览',
                              style: OrbitFonts.heading(ctx, size: 15),
                            ),
                          ),
                          IconButton(
                            onPressed: staging
                                ? null
                                : () => Navigator.of(ctx).pop(),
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
                    Divider(height: 1, color: t.borderSubtle),
                    Flexible(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(
                              '配置名称',
                              style: TextStyle(
                                fontSize: 12,
                                color: t.textSecondary,
                              ),
                            ),
                            const SizedBox(height: 6),
                            _OrbitTextField(
                              initialValue: preview.suggestedName,
                              onChanged: (value) => name = value,
                              hintText: '例如：日常分流',
                            ),
                            const SizedBox(height: 12),
                            OrbitRowLine(
                              title: '节点与入站',
                              subtitle:
                                  '${s.nodeCount} 个可选节点 · ${s.tunInterfaceName != null ? "TUN 虚拟网卡" : "无 TUN"} · ${s.dnsServerCount} 个 DNS',
                              trailing: OrbitTag(
                                label: '${s.routeRuleCount} 条路由',
                                muted: true,
                              ),
                            ),
                            OrbitRowLine(
                              title: '规则集来源',
                              subtitle: s.ruleSetCount == 0
                                  ? '无远程规则集'
                                  : '${s.ruleSetCount} 个规则集${s.hasHttpRules ? "（含明文 HTTP，将生成手动快照）" : ""}',
                              showTopBorder: true,
                            ),
                            if (s.blockingIssues.isNotEmpty) ...[
                              const SizedBox(height: 10),
                              OrbitBanner(
                                tone: OrbitBannerTone.error,
                                title: '安全白名单阻止启用（仅可保存查看）',
                                message: s.blockingIssues
                                    .map((i) => '[${i.fieldPath}] ${i.message}')
                                    .join('\n'),
                              ),
                            ] else if (preview.risks.isNotEmpty) ...[
                              const SizedBox(height: 10),
                              OrbitBanner(
                                tone: OrbitBannerTone.warning,
                                message: preview.risks.join('\n'),
                              ),
                            ],
                            if (s.hasHttpRules && preview.canStageRules) ...[
                              const SizedBox(height: 10),
                              _HttpRulesBox(
                                rules: s.ruleSources
                                    .where((r) => r.isRemote && r.isHttp)
                                    .toList(growable: false),
                              ),
                              const SizedBox(height: 6),
                              Material(
                                type: MaterialType.transparency,
                                child: CheckboxListTile(
                                  value: consentHttpRules,
                                  mouseCursor: staging
                                      ? SystemMouseCursors.basic
                                      : SystemMouseCursors.click,
                                  onChanged: staging
                                      ? null
                                      : (v) => setLocal(
                                          () => consentHttpRules = v ?? false,
                                        ),
                                  dense: true,
                                  contentPadding: EdgeInsets.zero,
                                  activeColor: t.accentPrimary,
                                  checkColor: t.textOnAccent,
                                  title: Text(
                                    '我已核对以上明文 HTTP 规则来源，允许下载并冻结快照',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: t.textPrimary,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                            if (stageError != null) ...[
                              const SizedBox(height: 10),
                              OrbitBanner(
                                tone: OrbitBannerTone.error,
                                message: stageError!,
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    if (staging)
                      Consumer(
                        builder: (context, ref, _) {
                          final progress = ref.watch(
                            clientControllerProvider.select(
                              (s) => s.ruleStageProgress,
                            ),
                          );
                          return Padding(
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Text(
                                  progress?.label ?? '正在检查配置…',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: t.textSecondary,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                LinearProgressIndicator(
                                  value: progress?.progress,
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    Divider(height: 1, color: t.borderSubtle),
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
                            onPressed: staging
                                ? null
                                : () => Navigator.of(ctx).pop(),
                          ),
                          if (!preview.canStageRules)
                            OrbitButton(
                              label: '仅保存配置',
                              style: OrbitButtonStyle.primary,
                              onPressed: staging
                                  ? null
                                  : () async {
                                      try {
                                        await controller.savePreviewOnly(
                                          preview.previewId,
                                          profileName: name.trim(),
                                        );
                                        if (ctx.mounted) {
                                          Navigator.of(ctx).pop();
                                        }
                                      } catch (e) {
                                        if (!ctx.mounted) return;
                                        setLocal(
                                          () => stageError = e.toString(),
                                        );
                                      }
                                    },
                            )
                          else
                            OrbitButton(
                              label: staging ? '准备规则并检查中…' : '确认并检查',
                              style: OrbitButtonStyle.primary,
                              onPressed:
                                  (staging ||
                                      (s.hasHttpRules && !consentHttpRules))
                                  ? null
                                  : () async {
                                      setLocal(() {
                                        staging = true;
                                        stageError = null;
                                      });
                                      try {
                                        final res = await controller.stageRules(
                                          preview.previewId,
                                          consentRawSha256: preview.rawSha256,
                                          consentHttpRules: consentHttpRules,
                                        );
                                        if (ctx.mounted) {
                                          Navigator.of(ctx).pop(res);
                                        }
                                      } catch (e) {
                                        if (!ctx.mounted) return;
                                        setLocal(() {
                                          staging = false;
                                          stageError = e.toString();
                                        });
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
    },
  );

  final finalName = name.trim().isEmpty ? preview.suggestedName : name.trim();

  if (!context.mounted || stageResult == null) return;

  final commitAction = await showOrbitModal<bool>(
    context: context,
    title: '检查完成',
    icon: LucideIcons.shieldCheck,
    body: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        OrbitBanner(
          tone: stageResult.kernelCheckPassed
              ? OrbitBannerTone.notice
              : OrbitBannerTone.warning,
          message:
              '${stageResult.stagedCount} / ${stageResult.totalCount} 项规则已准备。${stageResult.kernelCheckMessage}',
        ),
        if (stageResult.diffSummary.isNotEmpty) ...[
          const SizedBox(height: 10),
          ...stageResult.diffSummary.map(
            (d) => Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                '· $d',
                style: TextStyle(
                  fontSize: 12.5,
                  color: context.orbit.textSecondary,
                ),
              ),
            ),
          ),
        ],
        const SizedBox(height: 8),
        Text(
          '保存到配置列表。首次保存不会自动连接，当前连接不会被静默重启。',
          style: TextStyle(fontSize: 12, color: context.orbit.textMuted),
        ),
      ],
    ),
    actions: [
      OrbitButton(
        label: '放弃',
        onPressed: () => Navigator.of(context).pop(false),
      ),
      OrbitButton(
        label: '保存配置',
        style: OrbitButtonStyle.primary,
        onPressed: () => Navigator.of(context).pop(true),
      ),
    ],
  );

  if (commitAction == true) {
    try {
      await controller.commitProfile(
        stageResult.stagedId,
        profileName: finalName,
        expectedRevision: expectedRevision,
        activate:
            expectedRevision == null &&
            controller.currentSnapshot.activeProfileId == null,
      );
    } catch (e) {
      controller.showToast(e.toString());
    }
  }
}

Future<void> confirmConnection(
  BuildContext context,
  ClientController ctrl,
  ProfileSummary profile,
) async {
  final snap = ctrl.currentSnapshot;
  final proxyMode = snap.capabilities.supportsLocalProxy
      ? snap.preferences.proxyMode
      : ProxyMode.tun;
  if (!await showConnectConfirmDialog(
    context,
    profile,
    proxyMode: proxyMode,
    routingMode: snap.preferences.localProxyRoutingMode,
    localProxyPort: snap.preferences.localProxyPort,
    autoSetSystemProxy: snap.preferences.autoSetSystemProxy,
    bypassLocalAddresses: snap.preferences.bypassLocalAddresses,
  )) {
    return;
  }
  final current = ctrl.currentSnapshot;
  if (!_sameProxyPreferences(snap.preferences, current.preferences) ||
      current.activeProfile?.id != profile.id ||
      current.activeProfile?.revision != profile.revision ||
      current.sessionId != null ||
      current.operationId != null) {
    ctrl.showToast('配置或会话已变化，请重新确认');
    return;
  }
  await ctrl.connectActive();
}

bool _sameProxyPreferences(UserPreferences a, UserPreferences b) =>
    a.proxyMode == b.proxyMode &&
    a.localProxyRoutingMode == b.localProxyRoutingMode &&
    a.localProxyPort == b.localProxyPort &&
    a.autoSetSystemProxy == b.autoSetSystemProxy &&
    a.bypassLocalAddresses == b.bypassLocalAddresses;

String _proxyNotice(int port, bool auto, bool bypass) {
  if (!auto) return '未开启自动设置系统代理，请在浏览器或应用中手动指向 127.0.0.1:$port。';
  final exceptions = bypass ? '并绕过本地和局域网地址' : '，不添加本地和局域网绕过规则';
  return '启动后将自动设置 Windows 系统代理$exceptions。断开时恢复原设置。';
}

Future<void> confirmSwitchProxyMode(
  BuildContext context,
  ClientController ctrl,
  ProxyMode targetMode, {
  LocalProxyRoutingMode? routing,
}) async {
  final before = ctrl.currentSnapshot;
  if (before.phase.isBusyStarting ||
      before.phase == ConnectionPhase.disconnecting) {
    ctrl.showToast('当前连接状态正在变更，请稍后再切换模式');
    return;
  }
  if (!before.phase.isConnectedOrDegraded) {
    await ctrl.setProxyMode(targetMode, routing: routing);
    return;
  }
  if (before.effectiveProxyMode == targetMode) return;

  final targetPort = before.preferences.localProxyPort;
  final ok = await showOrbitModal<bool>(
    context: context,
    title: '切换到${targetMode.label}？',
    icon: LucideIcons.arrowLeftRight,
    body: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          targetMode == ProxyMode.tun
              ? '将先安全断开当前本地代理并恢复 Windows 系统代理，随后以 TUN 虚拟网卡重新连接。系统会弹出 UAC 管理员权限确认。'
              : '将先安全断开当前 TUN 虚拟网卡，随后在本机 127.0.0.1:$targetPort 启动本地代理，使用${(routing ?? before.preferences.localProxyRoutingMode).label}（无需管理员权限）。',
          style: TextStyle(fontSize: 12.5, color: context.orbit.textSecondary),
        ),
        if (targetMode == ProxyMode.localProxy) ...[
          const SizedBox(height: 10),
          OrbitBanner(
            tone: OrbitBannerTone.notice,
            message: _proxyNotice(
              targetPort,
              before.preferences.autoSetSystemProxy,
              before.preferences.bypassLocalAddresses,
            ),
          ),
        ],
        const SizedBox(height: 10),
        const OrbitBanner(
          tone: OrbitBannerTone.warning,
          message: '切换接入模式会短暂中断当前网络连接。',
        ),
      ],
    ),
    actions: [
      OrbitButton(
        label: '取消',
        onPressed: () => Navigator.of(context).pop(false),
      ),
      OrbitButton(
        label: '断开并切换',
        style: OrbitButtonStyle.primary,
        onPressed: () => Navigator.of(context).pop(true),
      ),
    ],
  );
  if (ok != true) return;
  final current = ctrl.currentSnapshot;
  if (current.sessionId != before.sessionId ||
      current.savedProfile?.id != before.savedProfile?.id ||
      current.savedProfile?.revision != before.savedProfile?.revision ||
      !_sameProxyPreferences(before.preferences, current.preferences)) {
    ctrl.showToast('配置或会话已变化，请重新确认');
    return;
  }
  await ctrl.switchProxyModeAndReconnect(targetMode, routing: routing);
}

Future<void> selectWithConsent(
  BuildContext context,
  ClientController ctrl,
  NodeSummary node,
) async {
  final before = ctrl.currentSnapshot;
  if (before.phase.isBusyStarting ||
      before.phase == ConnectionPhase.disconnecting ||
      before.phase == ConnectionPhase.controlApiLost) {
    return;
  }
  if (before.phase == ConnectionPhase.connected &&
      (before.activeProfile?.interruptExistConnections ?? true)) {
    if (!await showSwitchNodeConfirmDialog(context, node: node)) return;
  }
  final now = ctrl.currentSnapshot;
  if (now.sessionId != before.sessionId ||
      now.phase != before.phase ||
      now.activeProfile?.id != before.activeProfile?.id ||
      now.activeProfile?.revision != before.activeProfile?.revision) {
    ctrl.showToast('配置或会话已变化，请重新选择');
    return;
  }
  await ctrl.selectNode(node.tag);
}

Future<bool> showSwitchNodeConfirmDialog(
  BuildContext context, {
  required NodeSummary node,
}) async {
  final ok = await showOrbitModal<bool>(
    context: context,
    title: '切换到「${node.tag}」？',
    icon: LucideIcons.gitBranch,
    body: Text(
      '将使用 ${node.transportSummary}。切换可能中断正在进行的下载和通话。',
      style: TextStyle(fontSize: 13, color: context.orbit.textSecondary),
    ),
    actions: [
      OrbitButton(
        label: '取消',
        onPressed: () => Navigator.of(context).pop(false),
      ),
      OrbitButton(
        label: '确认切换',
        style: OrbitButtonStyle.primary,
        onPressed: () => Navigator.of(context).pop(true),
      ),
    ],
  );
  return ok == true;
}

Future<bool> showConnectConfirmDialog(
  BuildContext context,
  ProfileSummary profile, {
  ProxyMode proxyMode = ProxyMode.tun,
  LocalProxyRoutingMode routingMode = LocalProxyRoutingMode.rule,
  int localProxyPort = defaultLocalProxyPort,
  bool autoSetSystemProxy = true,
  bool bypassLocalAddresses = true,
}) async {
  if (proxyMode == ProxyMode.localProxy) {
    final ok = await showOrbitModal<bool>(
      context: context,
      title: '准备启动本地代理',
      icon: LucideIcons.globe,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '本次连接将在本机回环地址 127.0.0.1:$localProxyPort 启动混合代理（HTTP / SOCKS5），按「${profile.name}」执行${routingMode.label}，无需管理员权限。',
            style: TextStyle(
              fontSize: 12.5,
              color: context.orbit.textSecondary,
            ),
          ),
          const SizedBox(height: 10),
          OrbitBanner(
            tone: OrbitBannerTone.notice,
            message: _proxyNotice(
              localProxyPort,
              autoSetSystemProxy,
              bypassLocalAddresses,
            ),
          ),
        ],
      ),
      actions: [
        OrbitButton(
          label: '取消',
          onPressed: () => Navigator.of(context).pop(false),
        ),
        OrbitButton(
          label: '启动本地代理',
          style: OrbitButtonStyle.primary,
          onPressed: () => Navigator.of(context).pop(true),
        ),
      ],
    );
    return ok == true;
  }

  final ok = await showOrbitModal<bool>(
    context: context,
    title: '准备建立 TUN 隧道',
    icon: LucideIcons.shield,
    body: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '本次连接将创建虚拟网卡（${profile.tunInterfaceName ?? "TUN"}）、接管系统路由并按「${profile.name}」执行 DNS 分流。需要时系统会弹出 UAC 权限确认。',
          style: TextStyle(fontSize: 12.5, color: context.orbit.textSecondary),
        ),
        if (!profile.strictRoute) ...[
          const SizedBox(height: 10),
          const OrbitBanner(
            tone: OrbitBannerTone.warning,
            message: '当前配置未开启 strict_route，无法承诺所有系统 DNS 请求均进入隧道。',
          ),
        ],
      ],
    ),
    actions: [
      OrbitButton(
        label: '取消',
        onPressed: () => Navigator.of(context).pop(false),
      ),
      OrbitButton(
        label: '继续并连接',
        style: OrbitButtonStyle.primary,
        onPressed: () => Navigator.of(context).pop(true),
      ),
    ],
  );
  return ok == true;
}

Future<void> showProfileDetailDialog(
  BuildContext context,
  ProfileSummary profile,
) {
  return showOrbitModal<void>(
    context: context,
    title: profile.name,
    icon: LucideIcons.fileText,
    body: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        OrbitRowLine(
          title: '接入方式',
          subtitle:
              '虚拟网卡 · ${profile.autoRoute ? "自动路由" : "手动路由"} · ${profile.strictRoute ? "严格路由开" : "严格路由关"}',
          trailing: const OrbitTag(label: 'TUN'),
        ),
        OrbitRowLine(
          title: '节点选择组',
          subtitle:
              '${profile.selectorTag ?? "—"} · 默认 ${profile.defaultNode ?? "—"}',
          trailing: OrbitTag(label: '${profile.nodeCount} 个节点'),
          showTopBorder: true,
        ),
        OrbitRowLine(
          title: 'DNS 与路由',
          subtitle:
              '${profile.dnsServerCount} 个 DNS 服务器 · ${profile.routeRuleCount} 条路由规则',
          showTopBorder: true,
        ),
        OrbitRowLine(
          title: '规则集',
          subtitle:
              '${profile.stagedRuleCount} / ${profile.ruleSetCount} 项快照 · 手动快照',
          showTopBorder: true,
        ),
        if (profile.strippedFields.isNotEmpty) ...[
          const SizedBox(height: 10),
          OrbitBanner(
            tone: OrbitBannerTone.notice,
            title: 'Windows 运行副本差异',
            message: '已移除 Linux 专用字段：${profile.strippedFields.join("、")}',
          ),
        ],
        if (profile.blockingIssues.isNotEmpty) ...[
          const SizedBox(height: 10),
          OrbitBanner(
            tone: OrbitBannerTone.error,
            title: '阻止启用的字段',
            message: profile.blockingIssues
                .map((b) => '[${b.fieldPath}] ${b.message}')
                .join('\n'),
          ),
        ],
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

Future<void> showRecoveryDialog(
  BuildContext context,
  ClientController controller,
  List<RecoveryItem> items,
) {
  return showOrbitModal<void>(
    context: context,
    title: '网络恢复诊断',
    icon: LucideIcons.shieldAlert,
    body: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const OrbitBanner(
          tone: OrbitBannerTone.warning,
          message: '仅自动清理可证明归属本会话且未被外部改写的项目，其他网络变更将保留。',
        ),
        const SizedBox(height: 12),
        if (items.isEmpty)
          Text(
            '当前未检测到残留项。',
            style: TextStyle(
              fontSize: 12.5,
              color: context.orbit.textSecondary,
            ),
          )
        else
          ...items.map(
            (item) => OrbitRowLine(
              title: '${item.category} · ${item.identifier}',
              subtitle: item.description,
              trailing: OrbitTag(
                label: item.ownedBySession ? '本会话' : '外部项',
                warning: true,
              ),
            ),
          ),
      ],
    ),
    actions: [
      OrbitButton(label: '关闭', onPressed: () => Navigator.of(context).pop()),
      OrbitButton(
        label: '重新检查',
        style: OrbitButtonStyle.primary,
        onPressed: () async {
          Navigator.of(context).pop();
          await controller.recheckRecovery();
        },
      ),
    ],
  );
}

class _HttpRulesBox extends StatelessWidget {
  const _HttpRulesBox({required this.rules});

  final List<RuleSourceSummary> rules;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final grouped = <String, List<String>>{};
    for (final r in rules) {
      final host = r.host ?? '来源未知';
      grouped.putIfAbsent(host, () => []).add(r.tag);
    }
    return Container(
      constraints: const BoxConstraints(maxHeight: 132),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: t.appBg,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: t.accentPrimaryRing),
      ),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final entry in grouped.entries) ...[
              Row(
                children: [
                  Icon(LucideIcons.globe, size: 12.5, color: t.warning),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'HTTP · ${entry.key}（${entry.value.length} 项）',
                      style: OrbitFonts.mono(
                        context,
                        size: 11.5,
                        weight: FontWeight.w600,
                        color: t.warning,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 5),
              Wrap(
                spacing: 5,
                runSpacing: 4,
                children: entry.value
                    .map(
                      (tag) => Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: t.surface2,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: t.borderSubtle),
                        ),
                        child: Text(
                          tag,
                          style: OrbitFonts.mono(
                            context,
                            size: 11,
                            color: t.textSecondary,
                          ),
                        ),
                      ),
                    )
                    .toList(),
              ),
              if (entry.key != grouped.entries.last.key)
                const SizedBox(height: 8),
            ],
          ],
        ),
      ),
    );
  }
}

class _SourceChoiceRow extends StatelessWidget {
  const _SourceChoiceRow({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return InkWell(
      onTap: onTap,
      mouseCursor: SystemMouseCursors.click,
      hoverColor: t.surface2,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Row(
          children: [
            OrbitIconTile(icon: icon),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(fontSize: 13, color: t.textPrimary),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: TextStyle(fontSize: 12, color: t.textSecondary),
                  ),
                ],
              ),
            ),
            Icon(LucideIcons.chevronRight, size: 16, color: t.textMuted),
          ],
        ),
      ),
    );
  }
}

class _OrbitTextField extends StatelessWidget {
  const _OrbitTextField({
    required this.onChanged,
    this.initialValue,
    required this.hintText,
    this.autofocus = false,
  });

  final ValueChanged<String> onChanged;
  final String? initialValue;
  final String hintText;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return TextFormField(
      initialValue: initialValue,
      onChanged: onChanged,
      autofocus: autofocus,
      style: TextStyle(fontSize: 12.5, color: t.textPrimary),
      cursorColor: t.accentPrimary,
      decoration: InputDecoration(
        hintText: hintText,
        hintStyle: TextStyle(fontSize: 12.5, color: t.textMuted),
        filled: true,
        fillColor: t.appBg,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 10,
          vertical: 10,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(5),
          borderSide: BorderSide(color: t.borderControl),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(5),
          borderSide: BorderSide(color: t.accentPrimary, width: 1.4),
        ),
      ),
    );
  }
}
