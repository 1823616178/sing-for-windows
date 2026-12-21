import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:file_selector/file_selector.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../state/node_probe_controller.dart';
import '../state/portal_controller.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';
import 'portal_login.dart';

// Saved SBM profiles can remain on disk after session expiry. Only the session
// owner can block a new login, including re-login from the refresh dialog.
bool _canLogin(BuildContext context, ClientController controller) =>
    controller.currentSnapshot.portalProfileId == null ||
    ProviderScope.containerOf(
      context,
      listen: false,
    ).read(portalProvider).expired;

/// Import a sing-box JSON file directly into the mobile profile store.
/// Android does not require a portal account for a local configuration.
Future<void> showLocalConfigImportFlow(
  BuildContext context,
  ClientController controller,
) async {
  if (!controller.currentSnapshot.capabilities.supportsTun) {
    controller.showToast('当前平台未接入 TUN 配置导入');
    return;
  }
  final file = await openFile(
    acceptedTypeGroups: [
      XTypeGroup(
        label: 'sing-box JSON 配置',
        extensions: const ['json', 'jsonc', 'txt'],
        mimeTypes: Platform.isAndroid
            ? const [
                'application/json',
                'text/plain',
                'application/octet-stream',
              ]
            : null,
      ),
    ],
  );
  if (file == null || !context.mounted) return;
  try {
    final preview = await controller.previewImportFile(
      file.path,
      suggestedName: file.name.replaceFirst(RegExp(r'\.[^.]+$'), ''),
    );
    if (!context.mounted) return;
    await completeImportPreviewFlow(context, controller, preview);
  } catch (error) {
    controller.showToast(error is ClientError ? error.userMessage : '$error');
  }
}

/// Import a remote JSON configuration. HTTP requires a separate confirmation
/// before the bytes are downloaded and stored locally.
Future<void> showRemoteConfigImportFlow(
  BuildContext context,
  ClientController controller,
) async {
  if (!controller.currentSnapshot.capabilities.supportsTun) {
    controller.showToast('当前平台未接入 TUN 配置导入');
    return;
  }
  final urlController = TextEditingController();
  final rawUrl = await showOrbitModal<String>(
    context: context,
    title: '导入订阅地址',
    icon: LucideIcons.link,
    body: TextField(
      controller: urlController,
      autofocus: true,
      keyboardType: TextInputType.url,
      style: TextStyle(fontSize: 13, color: context.orbit.textPrimary),
      decoration: const InputDecoration(
        hintText: 'https://example.com/sing-box.json',
        labelText: '配置 URL',
      ),
      onSubmitted: (value) => Navigator.of(context).pop(value.trim()),
    ),
    actions: [
      OrbitButton(label: '取消', onPressed: () => Navigator.of(context).pop()),
      OrbitButton(
        label: '继续',
        style: OrbitButtonStyle.primary,
        onPressed: () => Navigator.of(context).pop(urlController.text.trim()),
      ),
    ],
  );
  urlController.dispose();
  if (rawUrl == null || rawUrl.trim().isEmpty || !context.mounted) return;
  final uri = Uri.tryParse(rawUrl.trim());
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    controller.showToast('配置地址必须使用 http 或 https');
    return;
  }
  var allowHttp = uri.scheme == 'https';
  if (!allowHttp) {
    final accepted = await showOrbitModal<bool>(
      context: context,
      title: '确认使用 HTTP 订阅？',
      icon: LucideIcons.triangleAlert,
      body: const Text('HTTP 不提供传输加密，配置内容可能被网络中的第三方读取或篡改。确认后才会下载。'),
      actions: [
        OrbitButton(
          label: '取消',
          onPressed: () => Navigator.of(context).pop(false),
        ),
        OrbitButton(
          label: '确认下载',
          style: OrbitButtonStyle.primary,
          onPressed: () => Navigator.of(context).pop(true),
        ),
      ],
    );
    if (accepted != true || !context.mounted) return;
    allowHttp = true;
  }
  try {
    final preview = await controller.previewImportUrl(
      rawUrl.trim(),
      allowHttp: allowHttp,
    );
    if (!context.mounted) return;
    await completeImportPreviewFlow(context, controller, preview);
  } catch (error) {
    controller.showToast(error is ClientError ? error.userMessage : '$error');
  }
}

/// Automatically stage rules, validate, save, and activate a fetched
/// subscription config without showing any preview or confirmation modals.
/// Returns `null` on success, or an error message if import failed.
Future<String?> completeImportPreviewFlow(
  BuildContext context,
  ClientController controller,
  ImportPreview preview, {
  int? expectedRevision,
  bool showErrorToast = true,
}) async {
  final portal = preview.sourceKind == 'sbm_portal';
  final finalName = preview.suggestedName.trim().isEmpty
      ? '账号配置'
      : preview.suggestedName.trim();
  String? pendingId = preview.previewId;

  try {
    if (!preview.canStageRules) {
      final detail = preview.summary.blockingIssues
          .map((i) => '[${i.fieldPath}] ${i.message}')
          .join('；');
      final message = detail.isNotEmpty
          ? '订阅配置安全检查未通过：$detail'
          : '订阅配置安全检查未通过，已取消导入';
      if (showErrorToast) controller.showToast(message);
      if (portal) {
        await controller.discardPortalLogin(preview.previewId);
      }
      return message;
    }

    final stageResult = await controller.stageRules(
      preview.previewId,
      consentRawSha256: preview.rawSha256,
      consentHttpRules: true,
    );
    pendingId = stageResult.stagedId;

    await controller.commitProfile(
      stageResult.stagedId,
      profileName: finalName,
      expectedRevision: expectedRevision,
      activate: expectedRevision == null,
    );
    return null;
  } catch (e) {
    final message = e is ClientError ? e.userMessage : e.toString();
    if (showErrorToast) controller.showToast(message);
    if (portal && pendingId != null) {
      await controller.discardPortalLogin(pendingId);
    }
    return message;
  }
}

Future<void> showPortalImportFlow(
  BuildContext context,
  ClientController controller, {
  ProfileSummary? profile,
}) async {
  final capabilities = controller.currentSnapshot.capabilities;
  if (!capabilities.supportsTun && !capabilities.supportsLocalProxy) {
    controller.showToast('当前平台仅提供界面预览，代理内核和 VPN 服务尚未接入');
    return;
  }
  if (!_canLogin(context, controller)) {
    controller.showToast('请先退出当前账号再重新登录');
    return;
  }
  final preview = await showPortalLogin(context, controller, profile: profile);
  if (preview == null) return;
  if (!context.mounted) {
    await controller.discardPortalLogin(preview.previewId);
    return;
  }
  await completeImportPreviewFlow(
    context,
    controller,
    preview,
    expectedRevision: profile?.revision,
  );
}

Future<void> showPortalScopeFlow(
  BuildContext context,
  ClientController controller,
  ProfileSummary profile,
  String? server,
) async {
  try {
    final preview = await controller.previewPortalScope(profile.id, server);
    if (!context.mounted) return;
    await completeImportPreviewFlow(
      context,
      controller,
      preview,
      expectedRevision: profile.revision,
    );
  } catch (e) {
    controller.showToast(e.toString());
  }
}

/// Switch SBM portal routing mode (follow group / cn / global / direct) and
/// immediately stage rules and save without preview modals.
Future<void> showPortalRoutingSwitchFlow(
  BuildContext context,
  ClientController controller,
  ProfileSummary profile, {
  String? routing,
}) async {
  try {
    final preview = await controller.previewPortalRouting(
      profile.id,
      routing: routing,
    );
    if (!context.mounted) return;
    await completeImportPreviewFlow(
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

/// Refresh an existing subscription profile and directly save the latest revision.
Future<void> showRefreshProfileFlow(
  BuildContext context,
  ClientController controller,
  ProfileSummary profile,
) async {
  try {
    final preview = await controller.refreshProfilePreview(
      profile.id,
      allowHttp: true,
    );
    if (!context.mounted) return;
    await completeImportPreviewFlow(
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

Future<void> confirmConnection(
  BuildContext context,
  ClientController ctrl,
  ProfileSummary profile,
) async {
  final snap = ctrl.currentSnapshot;
  final proxyMode = snap.capabilities.supportsLocalProxy
      ? snap.preferences.proxyMode
      : ProxyMode.tun;
  ctrl.cancelReconnect();
  bool stillCurrent(ProxyMode mode) {
    final current = ctrl.currentSnapshot;
    return _sameProxyPreferences(
          snap.preferences.copyWith(proxyMode: mode),
          current.preferences,
        ) &&
        current.activeProfile?.id == profile.id &&
        current.activeProfile?.revision == profile.revision &&
        current.sessionId == null &&
        current.operationId == null &&
        current.recoveryItems.isEmpty &&
        current.capabilities.supportsLocalProxy ==
            snap.capabilities.supportsLocalProxy;
  }

  Future<ProxyMode?> confirm(ProxyMode mode) => showConnectConfirmDialog(
    context,
    profile,
    proxyMode: mode,
    allowLocalProxy: snap.capabilities.supportsLocalProxy,
    tunServiceInstalled: snap.capabilities.tunServiceInstalled,
    routingMode: snap.preferences.localProxyRoutingMode,
    localProxyPort: snap.preferences.localProxyPort,
    autoSetSystemProxy: snap.preferences.autoSetSystemProxy,
    bypassLocalAddresses: snap.preferences.bypassLocalAddresses,
  );

  final selected = await confirm(proxyMode);
  if (selected == null || !context.mounted) return;
  if (!stillCurrent(snap.preferences.proxyMode)) {
    ctrl.showToast('配置或会话已变化，请重新确认');
    return;
  }
  if (selected != proxyMode) {
    // Show the proposed system proxy changes before saving the new mode.
    if (await confirm(selected) != selected || !context.mounted) return;
    if (!stillCurrent(snap.preferences.proxyMode)) {
      ctrl.showToast('配置或会话已变化，请重新确认');
      return;
    }
    if (!await ctrl.setProxyMode(selected)) return;
    if (!context.mounted || !stillCurrent(selected)) return;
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
  if (!auto) return '未开启自动设置系统代理，请在浏览器或软件里手动设置代理 127.0.0.1:$port。';
  final exceptions = bypass ? '，国内局域网地址会自动直连' : '，不添加本地和局域网绕过规则';
  return '连接后会自动开启 Windows 系统代理$exceptions；断开时自动恢复原状。';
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
              ? (before.capabilities.tunServiceInstalled
                    ? '将先安全断开本地代理并恢复系统代理，再通过后台服务开启全局网卡（TUN），无需弹窗授权。'
                    : '将先安全断开本地代理并恢复系统代理，再切换为全局网卡（TUN）模式。Windows 会弹出管理员授权确认（chengliu-helper.exe），如果取消可一键恢复本地代理。')
              : '将先安全断开全局网卡（TUN），再在本机 127.0.0.1:$targetPort 启动本地代理（${(routing ?? before.preferences.localProxyRoutingMode).label}，无需管理员权限）。',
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
          message: '切换代理模式会短暂断网几秒钟。',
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
        icon: targetMode == ProxyMode.tun ? LucideIcons.shield : null,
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
  ProviderContainer? container;
  try {
    container = ProviderScope.containerOf(context, listen: false);
  } catch (_) {}
  if (before.phase == ConnectionPhase.connected &&
      (before.activeProfile?.interruptExistConnections ?? true)) {
    if (!await showSwitchNodeConfirmDialog(context, node: node)) return;
  }
  final now = ctrl.currentSnapshot;
  if (now.activeProfile?.nodes.any(
            (n) => n.key == node.key && n.tag == node.tag,
          ) !=
          true ||
      now.sessionId != before.sessionId ||
      now.phase != before.phase ||
      now.activeProfile?.id != before.activeProfile?.id ||
      now.activeProfile?.revision != before.activeProfile?.revision) {
    ctrl.showToast('配置或会话已变化，请重新选择');
    return;
  }
  // Cancel any in-flight latency probing so subsequent probe batches do not
  // compete with the node switch for the single helper IPC pipe.
  if (container != null && container.read(nodeProbeProvider).busy) {
    container.read(nodeProbeProvider.notifier).cancel();
  }
  await ctrl.selectNode(node.tag);
}

Future<bool> showSwitchNodeConfirmDialog(
  BuildContext context, {
  required NodeSummary node,
}) async {
  final ok = await showOrbitModal<bool>(
    context: context,
    title: '切换到「${node.displayName}」？',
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

Future<ProxyMode?> showConnectConfirmDialog(
  BuildContext context,
  ProfileSummary profile, {
  ProxyMode proxyMode = ProxyMode.tun,
  bool allowLocalProxy = false,
  bool tunServiceInstalled = false,
  LocalProxyRoutingMode routingMode = LocalProxyRoutingMode.rule,
  int localProxyPort = defaultLocalProxyPort,
  bool autoSetSystemProxy = true,
  bool bypassLocalAddresses = true,
}) async {
  if (proxyMode == ProxyMode.localProxy) {
    final ok = await showOrbitModal<ProxyMode>(
      context: context,
      title: '准备启动本地代理',
      icon: LucideIcons.globe,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '将在本机 127.0.0.1:$localProxyPort 启动本地代理，按「${profile.name}」使用${routingMode.label}，无需管理员权限。',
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
        OrbitButton(label: '取消', onPressed: () => Navigator.of(context).pop()),
        OrbitButton(
          label: '启动本地代理',
          style: OrbitButtonStyle.primary,
          onPressed: () => Navigator.of(context).pop(ProxyMode.localProxy),
        ),
      ],
    );
    return ok;
  }

  final ok = await showOrbitModal<ProxyMode>(
    context: context,
    title: tunServiceInstalled ? '开启全局网卡（TUN）' : '开启全局网卡（TUN）需要管理员授权',
    icon: LucideIcons.shield,
    body: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          tunServiceInstalled
              ? '将通过后台服务开启全局网卡（${profile.tunInterfaceName ?? "TUN"}），接管整台电脑的网络流量并按「${profile.name}」分流，无需弹窗授权；断开后自动退出。'
              : '将通过后台助手（chengliu-helper.exe）开启全局网卡（${profile.tunInterfaceName ?? "TUN"}），接管整台电脑的网络流量。接下来 Windows 会弹出管理员授权提示，点击「是」即可连接；断开后会自动退出。',
          style: TextStyle(fontSize: 12.5, color: context.orbit.textSecondary),
        ),
        if (!profile.strictRoute) ...[
          const SizedBox(height: 10),
          const OrbitBanner(
            tone: OrbitBannerTone.warning,
            message: '当前配置未开启严格防泄漏模式（strict_route），部分系统域名解析可能不走代理。',
          ),
        ],
      ],
    ),
    actions: [
      OrbitButton(label: '取消', onPressed: () => Navigator.of(context).pop()),
      if (allowLocalProxy)
        OrbitButton(
          label: '改用本地代理',
          onPressed: () => Navigator.of(context).pop(ProxyMode.localProxy),
        ),
      OrbitButton(
        label: tunServiceInstalled ? '开启全局网卡' : '授权并连接',
        icon: LucideIcons.shield,
        style: OrbitButtonStyle.primary,
        onPressed: () => Navigator.of(context).pop(ProxyMode.tun),
      ),
    ],
  );
  return ok;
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
          title: '连接方式',
          subtitle:
              '${Platform.isAndroid ? 'Android 全局网卡（TUN）' : '支持全局网卡（TUN）与本地代理'} · ${profile.strictRoute ? "已开启严格防泄漏" : "未开启严格防泄漏"}',
          trailing: const OrbitTag(label: 'TUN'),
        ),
        OrbitRowLine(
          title: '节点列表',
          subtitle: '默认节点：${profile.nodeLabel(profile.defaultNode)}',
          trailing: OrbitTag(label: '${profile.nodeCount} 个节点'),
          showTopBorder: true,
        ),
        OrbitRowLine(
          title: 'DNS 与分流',
          subtitle:
              '${profile.dnsServerCount} 个 DNS 服务器 · ${profile.routeRuleCount} 条分流规则',
          showTopBorder: true,
        ),
        OrbitRowLine(
          title: '分流规则文件',
          subtitle: profile.ruleSetCount == 0
              ? '无额外分流规则'
              : '已缓存 ${profile.stagedRuleCount} / ${profile.ruleSetCount} 份规则',
          showTopBorder: true,
        ),
        if (profile.ruleSources.isNotEmpty) ...[
          Container(
            constraints: const BoxConstraints(maxHeight: 148),
            margin: const EdgeInsets.only(bottom: 6),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: context.orbit.appBg,
              borderRadius: BorderRadius.circular(5),
              border: Border.all(color: context.orbit.borderSubtle),
            ),
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (int i = 0; i < profile.ruleSources.length; i++) ...[
                    if (i > 0)
                      Divider(height: 10, color: context.orbit.borderSubtle),
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                profile.ruleSources[i].tag,
                                style: OrbitFonts.mono(
                                  context,
                                  size: 12,
                                  weight: FontWeight.w500,
                                ),
                              ),
                              Text(
                                '${profile.ruleSources[i].format}'
                                '${profile.ruleSources[i].sizeBytes != null ? " · ${_formatRuleBytes(profile.ruleSources[i].sizeBytes!)}" : ""}'
                                '${profile.ruleSources[i].host != null ? " · ${profile.ruleSources[i].host}" : ""}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: context.orbit.textMuted,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        OrbitTag(
                          label: switch (profile.ruleSources[i].status) {
                            'staged' || 'ready' => '已缓存',
                            'pending' || 'remote_pending' => '待准备',
                            'failed' => '失败',
                            _ => '不支持',
                          },
                          muted:
                              profile.ruleSources[i].status == 'staged' ||
                              profile.ruleSources[i].status == 'ready',
                          warning:
                              profile.ruleSources[i].status == 'pending' ||
                              profile.ruleSources[i].status == 'remote_pending',
                          error:
                              profile.ruleSources[i].status == 'failed' ||
                              profile.ruleSources[i].status == 'unsupported',
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
        if (profile.strippedFields.isNotEmpty) ...[
          const SizedBox(height: 10),
          OrbitBanner(
            tone: OrbitBannerTone.notice,
            title: Platform.isAndroid ? 'Android 兼容性调整' : 'Windows 兼容性调整',
            message:
                '已自动忽略以下不适用于当前平台的配置项：${profile.strippedFields.join("、")}',
          ),
        ],
        if (profile.blockingIssues.isNotEmpty) ...[
          const SizedBox(height: 10),
          OrbitBanner(
            tone: OrbitBannerTone.error,
            title: '安全检查未通过的项目',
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

bool needsTunRecovery(List<RecoveryItem> items) => items.any(
  (item) => const {
    'tun_ledger',
    'adapter',
    'route',
    'dns',
    'network',
    'process',
  }.contains(item.category),
);

Future<void> requestRecoveryCheck(BuildContext context, ClientController ctrl) {
  final snap = ctrl.currentSnapshot;
  final items = snap.recoveryItems;
  return needsTunRecovery(items) && !snap.capabilities.tunServiceInstalled
      ? showRecoveryDialog(context, ctrl, items)
      : ctrl.recheckRecovery();
}

Future<void> showRecoveryDialog(
  BuildContext context,
  ClientController controller,
  List<RecoveryItem> items,
) {
  final elevated = needsTunRecovery(items);
  final serviceReady =
      controller.currentSnapshot.capabilities.tunServiceInstalled;
  final needsUac = elevated && !serviceReady;
  return showOrbitModal<void>(
    context: context,
    title: '网络恢复检查',
    icon: LucideIcons.shieldAlert,
    body: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const OrbitBanner(
          tone: OrbitBannerTone.warning,
          message: '只会还原上次澄流连接留下的网络设置，不会改动你电脑原有的其他网络配置。',
        ),
        const SizedBox(height: 12),
        if (elevated) ...[
          Text(
            needsUac
                ? '检查并清理虚拟网卡、路由和 DNS 残留时，Windows 会弹出管理员授权确认（chengliu-helper.exe）。'
                : '将通过已安装的后台服务检查并清理虚拟网卡、路由和 DNS 残留（无需弹窗授权）。',
          ),
          const SizedBox(height: 12),
        ],
        if (items.isEmpty)
          Text(
            '没有发现异常残留，网络设置正常。',
            style: TextStyle(
              fontSize: 12.5,
              color: context.orbit.textSecondary,
            ),
          )
        else
          ...items.map(
            (item) => OrbitRowLine(
              title: _recoveryCategoryLabel(item.category),
              subtitle: item.description,
              trailing: OrbitTag(
                label: item.ownedBySession ? '澄流残留' : '外部设置',
                warning: true,
              ),
            ),
          ),
      ],
    ),
    actions: [
      OrbitButton(label: '关闭', onPressed: () => Navigator.of(context).pop()),
      OrbitButton(
        label: needsUac ? '授权并检查' : '重新检查',
        icon: needsUac ? LucideIcons.shield : null,
        style: OrbitButtonStyle.primary,
        onPressed: () async {
          Navigator.of(context).pop();
          if (needsTunRecovery(controller.currentSnapshot.recoveryItems) !=
              elevated) {
            controller.showToast('恢复记录已变化，请重新检查');
            return;
          }
          await controller.recheckRecovery();
        },
      ),
    ],
  );
}

String _recoveryCategoryLabel(String category) => switch (category) {
  'system_proxy' => 'Windows 系统代理',
  'adapter' => '虚拟网卡',
  'route' => '系统路由',
  'dns' => 'DNS 设置',
  'process' => '代理进程',
  'tun_ledger' => '上次全局网卡连接记录',
  'local_ledger' || 'ledger' => '上次本地代理连接记录',
  'network' => '网络状态',
  'ipc' => '后台助手通信',
  _ => '网络项',
};

String _formatRuleBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} KiB';
  }
  return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MiB';
}
