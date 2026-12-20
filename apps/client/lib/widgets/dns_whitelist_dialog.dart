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

Future<void> showDnsWhitelistDialog(
  BuildContext context,
  String owner,
  ClientController controller,
) async {
  final saved = await showOrbitModal<bool>(
    context: context,
    title: '个人直连白名单',
    icon: LucideIcons.listChecks,
    barrierDismissible: false,
    body: _WhitelistEditor(owner: owner),
    actions: const [],
  );
  if (saved != true || !context.mounted) return;
  final profile = controller.currentSnapshot.portalProfile;
  if (profile == null ||
      profile.id != owner ||
      controller.currentSnapshot.portalProfileId != owner) {
    return;
  }
  // Reuse the normal authenticated download, rule checks and revision guard.
  try {
    final preview = await controller.refreshProfilePreview(
      owner,
      allowHttp: true,
    );
    if (!context.mounted ||
        controller.currentSnapshot.portalProfileId != owner) {
      await controller.discardPortalLogin(preview.previewId);
      return;
    }
    final error = await completeImportPreviewFlow(
      context,
      controller,
      preview,
      expectedRevision: profile.revision,
      showErrorToast: false,
    );
    if (error != null) {
      controller.showToast('白名单已保存到云端，本机配置未更新。$error');
    } else {
      final notice = controller.configApplyNotice;
      controller.showToast(
        controller.currentSnapshot.hasPendingConfig
            ? '白名单已同步，$notice'
            : '个人直连白名单已同步',
      );
    }
  } catch (e) {
    if (controller.mounted &&
        controller.currentSnapshot.portalProfileId == owner) {
      controller.showToast('白名单已保存到云端，请稍后更新本机配置。$e');
    }
  }
}

class _WhitelistEditor extends ConsumerStatefulWidget {
  const _WhitelistEditor({required this.owner});
  final String owner;

  @override
  ConsumerState<_WhitelistEditor> createState() => _WhitelistEditorState();
}

class _WhitelistEditorState extends ConsumerState<_WhitelistEditor> {
  final domains = TextEditingController();
  final ips = TextEditingController();
  String? revision;
  String? error;
  bool busy = false;
  bool conflict = false;

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void dispose() {
    domains.dispose();
    ips.dispose();
    super.dispose();
  }

  Future<void> load() async {
    if (busy) return;
    setState(() => busy = true);
    try {
      final list = await ref
          .read(portalProvider.notifier)
          .dnsWhitelist(widget.owner);
      if (!mounted) return;
      domains.text = list.domains.join('\n');
      ips.text = list.ipCidrs.join('\n');
      revision = list.revision;
      error = null;
      conflict = false;
    } catch (e) {
      if (mounted) error = e.toString();
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  List<String> lines(String input) => input
      .split(RegExp(r'[\r\n]+'))
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toList();

  Future<void> save() async {
    if (busy || revision == null || conflict) return;
    final names = <String>{};
    final ranges = <String>{};
    for (final (i, raw) in lines(domains.text).indexed) {
      final host = raw.toLowerCase();
      if (host.length > 253 ||
          !host.contains('.') ||
          normalizeIpCidr(host) != null ||
          !RegExp(r'^[\p{L}\p{N}.-]+$', unicode: true).hasMatch(host) ||
          host
              .split('.')
              .any(
                (s) =>
                    s.isEmpty ||
                    s.length > 63 ||
                    s.startsWith('-') ||
                    s.endsWith('-'),
              )) {
        final line = i + 1;
        setState(() => error = '第 $line 个域名无效，请填写纯域名，例如 example.com');
        return;
      }
      names.add(host);
    }
    for (final (i, raw) in lines(ips.text).indexed) {
      final net = normalizeIpCidr(raw);
      if (net == null) {
        final line = i + 1;
        setState(() => error = '第 $line 个 IP 或网段无效，请使用网段起始地址');
        return;
      }
      ranges.add(net);
    }
    if (names.length > 512 || ranges.length > 512) {
      setState(() => error = '域名和 IP 各最多 512 条');
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await ref
          .read(portalProvider.notifier)
          .dnsWhitelist(
            widget.owner,
            update: DnsWhitelist(
              revision: revision!,
              domains: names.toList(),
              ipCidrs: ranges.toList(),
            ),
          );
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        busy = false;
        conflict = e is ClientError && e.code == 'revision_conflict';
        error = e.toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final current = ref.watch(
      clientControllerProvider.select((s) => s.snapshot.portalProfileId),
    );
    final expired = ref.watch(portalProvider.select((s) => s.expired));
    if (current != widget.owner || expired) {
      return const Text('登录状态已变化，请重新登录后打开白名单。');
    }
    final t = context.orbit;
    final user =
        ref.watch(portalProvider.select((s) => s.data?.user)) ?? '当前账号';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (revision != null) ...[
          Text(
            '同步到 $user。每行一条，删除后保存即可移除。',
            style: TextStyle(color: t.textSecondary, fontSize: 13),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: domains,
            enabled: !busy,
            minLines: 3,
            maxLines: 5,
            autocorrect: false,
            decoration: const InputDecoration(
              labelText: '直连域名（含子域名）',
              hintText: 'example.com\nexample.org',
              floatingLabelBehavior: FloatingLabelBehavior.always,
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: ips,
            enabled: !busy,
            minLines: 3,
            maxLines: 5,
            autocorrect: false,
            decoration: const InputDecoration(
              labelText: '直连 IP 或 CIDR 网段',
              hintText: '192.0.2.8\n198.51.100.0/24\n2001:db8::/32',
              floatingLabelBehavior: FloatingLabelBehavior.always,
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 10),
          Text(
            '域名使用直连 DNS。适用于 TUN 和本地代理规则模式，账号配置更新后生效。',
            style: TextStyle(color: t.textMuted, fontSize: 12),
          ),
        ],
        if (busy && revision == null) const LinearProgressIndicator(),
        if (error != null) ...[
          const SizedBox(height: 10),
          Text(error!, style: TextStyle(color: t.error, fontSize: 13)),
        ],
        const SizedBox(height: 14),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: 8,
          runSpacing: 8,
          children: [
            OrbitButton(
              label: '取消',
              onPressed: busy ? null : () => Navigator.of(context).pop(),
            ),
            if (revision != null && !conflict)
              OrbitButton(
                label: '保存并同步',
                icon: LucideIcons.cloudUpload,
                loading: busy,
                style: OrbitButtonStyle.primary,
                onPressed: busy ? null : save,
              )
            else if (!busy)
              OrbitButton(
                label: conflict ? '放弃草稿并重新读取' : '重试',
                onPressed: load,
              ),
          ],
        ),
      ],
    );
  }
}
