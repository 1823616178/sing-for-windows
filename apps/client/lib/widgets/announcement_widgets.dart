import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/portal.dart';
import '../state/client_controller.dart';
import '../state/portal_controller.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

Color _levelColor(OrbitColorTokens t, AnnouncementLevel level) =>
    switch (level) {
      AnnouncementLevel.urgent => t.error,
      AnnouncementLevel.maintenance => t.warning,
      AnnouncementLevel.info => t.accentPrimary,
    };

Color _levelBorder(OrbitColorTokens t, AnnouncementLevel level) =>
    switch (level) {
      AnnouncementLevel.urgent => t.error.withValues(alpha: 0.5),
      AnnouncementLevel.maintenance => t.warning.withValues(alpha: 0.5),
      AnnouncementLevel.info => t.accentPrimaryRing.withValues(alpha: 0.45),
    };

Widget _levelTag(AnnouncementLevel level) => OrbitTag(
  label: level.label,
  error: level == AnnouncementLevel.urgent,
  warning: level == AnnouncementLevel.maintenance,
  muted: level == AnnouncementLevel.info,
);

/// Opens the full Announcement Center modal (live-synced via [portalProvider] when authenticated).
Future<void> showPortalAnnouncementsModal(BuildContext context) {
  return showOrbitModal<void>(
    context: context,
    title: '系统公告',
    icon: LucideIcons.megaphone,
    body: const _PortalAnnouncementsCenterBody(),
    actions: const [],
  );
}

/// Opens a static Announcement Center modal for unauthenticated public announcements.
Future<void> showPublicAnnouncementsModal(
  BuildContext context,
  List<PortalAnnouncement> items,
) {
  return showOrbitModal<void>(
    context: context,
    title: '系统公告',
    icon: LucideIcons.megaphone,
    body: _AnnouncementsListBody(items: items, unreadCount: 0, isPublic: true),
    actions: const [],
  );
}

/// Shows a focused popup reminder for an important announcement with one-click copy and acknowledge.
Future<void> showAnnouncementPopupModal(
  BuildContext context, {
  required PortalAnnouncement item,
  required bool isPublic,
  required Future<void> Function() onAcknowledge,
}) {
  return showOrbitModal<void>(
    context: context,
    title: item.title.isEmpty ? '系统公告' : item.title,
    icon: item.level == AnnouncementLevel.urgent
        ? LucideIcons.triangleAlert
        : LucideIcons.megaphone,
    body: _AnnouncementPopupBody(
      item: item,
      isPublic: isPublic,
      onAcknowledge: onAcknowledge,
    ),
    actions: const [],
  );
}

class _AnnouncementPopupBody extends StatefulWidget {
  const _AnnouncementPopupBody({
    required this.item,
    required this.isPublic,
    required this.onAcknowledge,
  });

  final PortalAnnouncement item;
  final bool isPublic;
  final Future<void> Function() onAcknowledge;

  @override
  State<_AnnouncementPopupBody> createState() => _AnnouncementPopupBodyState();
}

class _AnnouncementPopupBodyState extends State<_AnnouncementPopupBody> {
  bool _copied = false;
  bool _busy = false;
  String? _error;

  Future<void> _copy() async {
    final text = widget.item.title.isEmpty || widget.item.title == '系统公告'
        ? widget.item.content
        : '${widget.item.title}\n\n${widget.item.content}';
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    setState(() => _copied = true);
    Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  Future<void> _ack() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.onAcknowledge();
      if (mounted) Navigator.of(context).pop();
    } catch (_) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '标记已读失败，请稍后重试';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final item = widget.item;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _levelTag(item.level),
            if (item.pinned) const OrbitTag(label: '置顶', warning: true),
            if (!widget.isPublic) OrbitTag(label: item.audienceLabel, muted: true),
            if (item.updatedAt != null)
              Text(
                '更新于 ${PortalOverview.dateText(item.updatedAt!)}',
                style: TextStyle(fontSize: 11.5, color: t.textMuted),
              ),
          ],
        ),
        const SizedBox(height: 12),
        OrbitBox(
          backgroundColor: t.appBg,
          borderColor: _levelBorder(t, item.level),
          padding: const EdgeInsets.all(12),
          child: SelectableText(
            item.content,
            style: TextStyle(fontSize: 13, height: 1.6, color: t.textPrimary),
          ),
        ),
        if (_error != null) ...[
          const SizedBox(height: 10),
          OrbitBanner(tone: OrbitBannerTone.warning, message: _error!),
        ],
        const SizedBox(height: 14),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          alignment: WrapAlignment.end,
          children: [
            OrbitButton(
              label: _copied ? '已复制' : '复制内容',
              icon: _copied ? LucideIcons.check : LucideIcons.copy,
              compact: true,
              onPressed: _copy,
            ),
            OrbitButton(
              label: '稍后再看',
              compact: true,
              onPressed: _busy ? null : () => Navigator.of(context).pop(),
            ),
            OrbitButton(
              label: widget.isPublic ? '不再提醒' : '我已知晓（标为已读）',
              icon: LucideIcons.check,
              style: OrbitButtonStyle.primary,
              compact: true,
              loading: _busy,
              onPressed: _busy ? null : _ack,
            ),
          ],
        ),
      ],
    );
  }
}

class _PortalAnnouncementsCenterBody extends ConsumerStatefulWidget {
  const _PortalAnnouncementsCenterBody();

  @override
  ConsumerState<_PortalAnnouncementsCenterBody> createState() =>
      _PortalAnnouncementsCenterBodyState();
}

class _PortalAnnouncementsCenterBodyState
    extends ConsumerState<_PortalAnnouncementsCenterBody> {
  String? _busyId;
  bool _markingAll = false;
  String? _error;

  Future<void> _markOne(String id) async {
    if (_busyId != null || _markingAll) return;
    setState(() {
      _busyId = id;
      _error = null;
    });
    try {
      await ref.read(portalProvider.notifier).markAnnouncementsRead(ids: [id]);
    } catch (_) {
      if (mounted) setState(() => _error = '标记已读失败，请稍后重试');
    } finally {
      if (mounted) setState(() => _busyId = null);
    }
  }

  Future<void> _markAll() async {
    if (_busyId != null || _markingAll) return;
    setState(() {
      _markingAll = true;
      _error = null;
    });
    try {
      await ref.read(portalProvider.notifier).markAnnouncementsRead(all: true);
    } catch (_) {
      if (mounted) setState(() => _error = '全部标为已读失败，请稍后重试');
    } finally {
      if (mounted) setState(() => _markingAll = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(portalProvider);
    return _AnnouncementsListBody(
      items: state.effectiveAnnouncements,
      unreadCount: state.unreadAnnouncements,
      isPublic: false,
      busyId: _busyId,
      markingAll: _markingAll,
      error: _error,
      onMarkOne: _markOne,
      onMarkAll: _markAll,
    );
  }
}

class _AnnouncementsListBody extends StatefulWidget {
  const _AnnouncementsListBody({
    required this.items,
    required this.unreadCount,
    required this.isPublic,
    this.busyId,
    this.markingAll = false,
    this.error,
    this.onMarkOne,
    this.onMarkAll,
  });

  final List<PortalAnnouncement> items;
  final int unreadCount;
  final bool isPublic;
  final String? busyId;
  final bool markingAll;
  final String? error;
  final Future<void> Function(String id)? onMarkOne;
  final Future<void> Function()? onMarkAll;

  @override
  State<_AnnouncementsListBody> createState() => _AnnouncementsListBodyState();
}

class _AnnouncementsListBodyState extends State<_AnnouncementsListBody> {
  String? _copiedId;

  Future<void> _copy(PortalAnnouncement item) async {
    final text = item.title.isEmpty || item.title == '系统公告'
        ? item.content
        : '${item.title}\n\n${item.content}';
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    setState(() => _copiedId = item.id);
    Timer(const Duration(seconds: 2), () {
      if (mounted && _copiedId == item.id) {
        setState(() => _copiedId = null);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final items = widget.items;

    if (items.isEmpty) {
      return const OrbitBanner(
        tone: OrbitBannerTone.notice,
        message: '当前暂无有效公告',
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 6,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              !widget.isPublic && widget.unreadCount > 0
                  ? '共 ${items.length} 条有效公告，${widget.unreadCount} 条未读'
                  : '共 ${items.length} 条有效公告',
              style: TextStyle(fontSize: 12, color: t.textSecondary),
            ),
            if (!widget.isPublic &&
                widget.unreadCount > 0 &&
                widget.onMarkAll != null)
              OrbitButton(
                label: '全部标为已读',
                icon: LucideIcons.checkCheck,
                style: OrbitButtonStyle.primary,
                compact: true,
                loading: widget.markingAll,
                onPressed: widget.markingAll ? null : widget.onMarkAll,
              ),
          ],
        ),
        if (widget.error != null) ...[
          const SizedBox(height: 10),
          OrbitBanner(tone: OrbitBannerTone.warning, message: widget.error!),
        ],
        const SizedBox(height: 10),
        for (int i = 0; i < items.length; i++) ...[
          if (i > 0) const SizedBox(height: 10),
          _AnnouncementCard(
            item: items[i],
            isPublic: widget.isPublic,
            copied: _copiedId == items[i].id,
            marking: widget.busyId == items[i].id,
            onCopy: () => _copy(items[i]),
            onMarkRead:
                !widget.isPublic &&
                    !items[i].read &&
                    !items[i].isLegacy &&
                    widget.onMarkOne != null
                ? () => widget.onMarkOne!(items[i].id)
                : null,
          ),
        ],
      ],
    );
  }
}

class _AnnouncementCard extends StatelessWidget {
  const _AnnouncementCard({
    required this.item,
    required this.isPublic,
    required this.copied,
    required this.marking,
    required this.onCopy,
    this.onMarkRead,
  });

  final PortalAnnouncement item;
  final bool isPublic;
  final bool copied;
  final bool marking;
  final VoidCallback onCopy;
  final VoidCallback? onMarkRead;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final unread = !isPublic && !item.read && !item.isLegacy;
    return OrbitBox(
      backgroundColor: t.appBg,
      borderColor: unread
          ? t.accentPrimaryRing
          : _levelBorder(t, item.level).withValues(alpha: 0.45),
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _levelTag(item.level),
              if (item.pinned) const OrbitTag(label: '置顶', warning: true),
              if (!isPublic) OrbitTag(label: item.audienceLabel, muted: true),
              if (unread) const OrbitTag(label: '未读', error: true),
              if (item.updatedAt != null)
                Text(
                  PortalOverview.dateText(item.updatedAt!),
                  style: TextStyle(fontSize: 11, color: t.textMuted),
                ),
            ],
          ),
          if (item.title.isNotEmpty &&
              !(item.isLegacy && item.title == '系统公告')) ...[
            const SizedBox(height: 8),
            Text(item.title, style: OrbitFonts.heading(context, size: 13.5)),
          ],
          const SizedBox(height: 6),
          SelectableText(
            item.content,
            style: TextStyle(fontSize: 12.5, height: 1.6, color: t.textPrimary),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.end,
            children: [
              OrbitButton(
                label: copied ? '已复制' : '复制正文',
                icon: copied ? LucideIcons.check : LucideIcons.copy,
                compact: true,
                onPressed: onCopy,
              ),
              if (onMarkRead != null)
                OrbitButton(
                  label: '标为已读',
                  icon: LucideIcons.check,
                  style: OrbitButtonStyle.tinted,
                  compact: true,
                  loading: marking,
                  onPressed: marking ? null : onMarkRead,
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Compact announcement bar rendered inside the Overview account card.
class AnnouncementSummaryBar extends StatelessWidget {
  const AnnouncementSummaryBar({
    super.key,
    required this.items,
    required this.unreadCount,
    required this.onOpenCenter,
  });

  final List<PortalAnnouncement> items;
  final int unreadCount;
  final VoidCallback onOpenCenter;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    final t = context.orbit;
    final top = items.first;
    final accent = _levelColor(t, top.level);
    final showTitle = top.title.isNotEmpty && top.title != '系统公告';
    final preview = showTitle ? '${top.title}：${top.content}' : top.content;

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: OrbitBox(
        backgroundColor: t.surface2,
        borderColor: _levelBorder(t, top.level),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        child: Row(
          children: [
            Icon(
              top.level == AnnouncementLevel.urgent
                  ? LucideIcons.triangleAlert
                  : LucideIcons.megaphone,
              size: 14,
              color: accent,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (unreadCount > 0 || items.length > 1 || top.level != AnnouncementLevel.info) ...[
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (top.level != AnnouncementLevel.info)
                          _levelTag(top.level),
                        if (top.pinned && items.length > 1)
                          const OrbitTag(label: '置顶', warning: true),
                        if (unreadCount > 0)
                          OrbitTag(label: '$unreadCount 条未读', error: true)
                        else if (items.length > 1)
                          Text(
                            '共 ${items.length} 条公告',
                            style: TextStyle(fontSize: 11, color: t.textMuted),
                          ),
                      ],
                    ),
                    const SizedBox(height: 4),
                  ],
                  Text(
                    preview,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: t.textPrimary),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            OrbitButton(
              label: '查看公告',
              style: OrbitButtonStyle.link,
              compact: true,
              onPressed: onOpenCenter,
            ),
          ],
        ),
      ),
    );
  }
}

/// Unauthenticated public announcement banner shown on the welcome / sign-in stage.
class PublicAnnouncementsBanner extends StatefulWidget {
  const PublicAnnouncementsBanner({
    super.key,
    required this.controller,
    required this.portalBaseUrl,
    required this.dismissedTokens,
  });

  final ClientController controller;
  final String portalBaseUrl;
  final List<String> dismissedTokens;

  @override
  State<PublicAnnouncementsBanner> createState() =>
      _PublicAnnouncementsBannerState();
}

class _PublicAnnouncementsBannerState extends State<PublicAnnouncementsBanner> {
  List<PortalAnnouncement> _items = const [];
  final Set<String> _promptedSession = {};
  bool _popupOpen = false;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant PublicAnnouncementsBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.portalBaseUrl != widget.portalBaseUrl) {
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    final gen = ++_generation;
    final baseUrl = widget.portalBaseUrl;
    try {
      final res = await widget.controller.portalPublicAnnouncements(baseUrl);
      if (!mounted || gen != _generation) return;
      setState(() => _items = res.items);
      _maybeShowPopup(res.items);
    } catch (_) {
      if (!mounted || gen != _generation) return;
      if (_items.isNotEmpty) setState(() => _items = const []);
    }
  }

  void _maybeShowPopup(List<PortalAnnouncement> items) {
    if (_popupOpen) return;
    final dismissed = widget.dismissedTokens.toSet();
    for (final item in items) {
      if (!item.popup) continue;
      final token = item.ackToken;
      if (dismissed.contains(token) || _promptedSession.contains(token)) {
        continue;
      }
      _promptedSession.add(token);
      _popupOpen = true;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        try {
          await showAnnouncementPopupModal(
            context,
            item: item,
            isPublic: true,
            onAcknowledge: () =>
                widget.controller.dismissPublicAnnouncement(token),
          );
        } finally {
          _popupOpen = false;
        }
      });
      return;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_items.isEmpty) return const SizedBox.shrink();
    final t = context.orbit;
    final top = _items.first;
    final accent = _levelColor(t, top.level);

    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: OrbitBox(
        backgroundColor: t.surface1,
        borderColor: _levelBorder(t, top.level),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            Icon(
              top.level == AnnouncementLevel.urgent
                  ? LucideIcons.triangleAlert
                  : LucideIcons.megaphone,
              size: 16,
              color: accent,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      _levelTag(top.level),
                      if (top.pinned) const OrbitTag(label: '置顶', warning: true),
                      if (top.title.isNotEmpty)
                        Text(
                          top.title,
                          style: OrbitFonts.heading(context, size: 13),
                        ),
                      if (_items.length > 1)
                        Text(
                          '共 ${_items.length} 条',
                          style: TextStyle(fontSize: 11, color: t.textMuted),
                        ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    top.content,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: t.textSecondary),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            OrbitButton(
              label: _items.length > 1 ? '查看全部' : '查看公告',
              style: OrbitButtonStyle.link,
              compact: true,
              onPressed: () => showPublicAnnouncementsModal(context, _items),
            ),
          ],
        ),
      ),
    );
  }
}
