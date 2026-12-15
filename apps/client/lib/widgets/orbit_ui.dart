import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/orbit_theme.dart';

class OrbitBox extends StatelessWidget {
  const OrbitBox({
    super.key,
    required this.child,
    this.padding,
    this.borderColor,
    this.backgroundColor,
    this.radius = 6,
  });

  final Widget child;
  final EdgeInsetsGeometry? padding;
  final Color? borderColor;
  final Color? backgroundColor;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return Container(
      decoration: BoxDecoration(
        color: backgroundColor ?? t.surface1,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: borderColor ?? t.border, width: 1),
      ),
      clipBehavior: Clip.antiAlias,
      child: padding != null ? Padding(padding: padding!, child: child) : child,
    );
  }
}

enum OrbitButtonStyle { primary, secondary, link, danger }

class OrbitButton extends StatefulWidget {
  const OrbitButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.style = OrbitButtonStyle.secondary,
    this.expand = false,
    this.compact = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final OrbitButtonStyle style;
  final bool expand;
  final bool compact;

  @override
  State<OrbitButton> createState() => _OrbitButtonState();
}

class _OrbitButtonState extends State<OrbitButton> {
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final enabled = widget.onPressed != null;
    final reduced = OrbitMotion.reduced(context);

    Color bg;
    Color fg;
    Color border;
    switch (widget.style) {
      case OrbitButtonStyle.primary:
        bg = !enabled
            ? t.borderControl
            : (_hovered ? t.accentPrimaryHover : t.accentPrimary);
        fg = !enabled ? t.textMuted : t.textOnAccent;
        border = Colors.transparent;
      case OrbitButtonStyle.secondary:
        bg = _hovered && enabled ? t.surface2 : Colors.transparent;
        fg = !enabled
            ? t.textDisabled
            : (_hovered ? t.textPrimary : t.textSecondary);
        border = _hovered && enabled ? t.accentPrimaryRing : t.borderControl;
      case OrbitButtonStyle.link:
        bg = _hovered && enabled ? t.accentPrimarySoft : Colors.transparent;
        fg = !enabled
            ? t.textDisabled
            : (_hovered ? t.accentPrimaryHover : t.accentPrimary);
        border = Colors.transparent;
      case OrbitButtonStyle.danger:
        bg = _hovered && enabled ? t.closeHover : Colors.transparent;
        fg = !enabled ? t.textDisabled : (_hovered ? t.textPrimary : t.error);
        border = _hovered && enabled
            ? t.closeHover
            : t.error.withValues(alpha: 0.55);
    }

    final minHeight = widget.compact ? 30.0 : 34.0;
    final hPad = widget.style == OrbitButtonStyle.link ? 8.0 : 14.0;

    return Semantics(
      button: true,
      enabled: enabled,
      label: widget.label,
      child: FocusableActionDetector(
        enabled: enabled,
        onShowHoverHighlight: (v) => setState(() => _hovered = v),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled ? (_) => setState(() => _pressed = true) : null,
          onTapUp: enabled ? (_) => setState(() => _pressed = false) : null,
          onTapCancel: () => setState(() => _pressed = false),
          onTap: widget.onPressed,
          child: MouseRegion(
            cursor: enabled
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            child: AnimatedScale(
              scale: (_pressed && !reduced) ? 0.965 : 1.0,
              duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
              curve: OrbitMotion.out,
              child: AnimatedContainer(
                duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                curve: OrbitMotion.out,
                constraints: BoxConstraints(
                  minHeight: minHeight,
                  minWidth: widget.expand ? double.infinity : 0,
                ),
                padding: EdgeInsets.symmetric(horizontal: hPad, vertical: 6),
                decoration: BoxDecoration(
                  color: bg,
                  borderRadius: BorderRadius.circular(5),
                  border: Border.all(color: border, width: 1),
                ),
                child: Row(
                  mainAxisSize: widget.expand
                      ? MainAxisSize.max
                      : MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (widget.icon != null) ...[
                      Icon(widget.icon, size: 15, color: fg),
                      const SizedBox(width: 7),
                    ],
                    Flexible(
                      child: Text(
                        widget.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: widget.style == OrbitButtonStyle.link
                              ? FontWeight.w500
                              : FontWeight.w600,
                          letterSpacing: 0.2,
                          color: fg,
                        ),
                      ),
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

class OrbitTag extends StatelessWidget {
  const OrbitTag({
    super.key,
    required this.label,
    this.icon,
    this.muted = false,
    this.warning = false,
    this.error = false,
  });

  final String label;
  final IconData? icon;
  final bool muted;
  final bool warning;
  final bool error;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    Color bg;
    Color fg;
    if (error) {
      bg = t.error.withValues(alpha: 0.16);
      fg = t.error;
    } else if (warning) {
      bg = t.accentPrimarySoft;
      fg = t.warning;
    } else if (muted) {
      bg = t.surface2;
      fg = t.textSecondary;
    } else {
      bg = t.accentSecondarySoft;
      fg = t.accentSecondary;
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 12, color: fg),
            const SizedBox(width: 4),
          ],
          Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              color: fg,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

enum OrbitBannerTone { warning, notice, error }

class OrbitBanner extends StatelessWidget {
  const OrbitBanner({
    super.key,
    required this.message,
    this.title,
    this.tone = OrbitBannerTone.warning,
    this.trailing,
  });

  final String? title;
  final String message;
  final OrbitBannerTone tone;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final (bg, border, fg) = switch (tone) {
      OrbitBannerTone.warning => (
        t.accentPrimarySoft,
        t.accentPrimaryRing,
        t.warning,
      ),
      OrbitBannerTone.notice => (
        t.accentSecondarySoft,
        t.accentSecondary.withValues(alpha: 0.30),
        t.accentSecondary,
      ),
      OrbitBannerTone.error => (
        t.error.withValues(alpha: 0.12),
        t.error.withValues(alpha: 0.45),
        t.error,
      ),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: border),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (title != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 3),
                    child: Text(
                      title!,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: fg,
                      ),
                    ),
                  ),
                Text(
                  message,
                  style: TextStyle(fontSize: 12.5, height: 1.55, color: fg),
                ),
              ],
            ),
          ),
          if (trailing != null) ...[const SizedBox(width: 12), trailing!],
        ],
      ),
    );
  }
}

class OrbitIconTile extends StatelessWidget {
  const OrbitIconTile({super.key, required this.icon, this.lit = false});

  final IconData icon;
  final bool lit;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return Container(
      width: 26,
      height: 26,
      decoration: BoxDecoration(
        color: lit ? t.accentPrimarySoft : t.accentSecondarySoft,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(
          color: lit
              ? t.accentPrimaryRing
              : t.accentSecondary.withValues(alpha: 0.32),
        ),
      ),
      alignment: Alignment.center,
      child: Icon(
        icon,
        size: 14,
        color: lit ? t.accentPrimary : t.accentSecondary,
      ),
    );
  }
}

class OrbitStatusDot extends StatelessWidget {
  const OrbitStatusDot({
    super.key,
    required this.color,
    this.size = 7,
    this.glow = false,
  });

  final Color color;
  final double size;
  final bool glow;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        boxShadow: glow
            ? [BoxShadow(color: color.withValues(alpha: 0.7), blurRadius: 7)]
            : null,
      ),
    );
  }
}

class OrbitRowLine extends StatelessWidget {
  const OrbitRowLine({
    super.key,
    required this.title,
    required this.subtitle,
    this.trailing,
    this.showTopBorder = false,
  });

  final String title;
  final String subtitle;
  final Widget? trailing;
  final bool showTopBorder;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 12),
      decoration: showTopBorder
          ? BoxDecoration(
              border: Border(top: BorderSide(color: t.border)),
            )
          : null,
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: t.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: TextStyle(fontSize: 12, color: t.textSecondary),
                ),
              ],
            ),
          ),
          if (trailing != null) ...[const SizedBox(width: 12), trailing!],
        ],
      ),
    );
  }
}

/// Three-section Obsidian Gold modal dialog matching docs/04-ui.md (max width 440, radius 10).
Future<T?> showOrbitModal<T>({
  required BuildContext context,
  required String title,
  required Widget body,
  required List<Widget> actions,
  IconData icon = LucideIcons.fileText,
  bool barrierDismissible = true,
}) {
  return showDialog<T>(
    context: context,
    barrierDismissible: barrierDismissible,
    barrierColor: Colors.black.withValues(alpha: 0.62),
    builder: (ctx) {
      final t = ctx.orbit;
      return Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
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
                // Header
                Container(
                  color: t.surfaceChrome,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 11,
                  ),
                  child: Row(
                    children: [
                      Icon(icon, size: 17, color: t.accentPrimary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          title,
                          style: OrbitFonts.heading(ctx, size: 15),
                        ),
                      ),
                      IconButton(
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
                // Body
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
                    child: body,
                  ),
                ),
                if (actions.isNotEmpty)
                  Divider(height: 1, thickness: 1, color: t.borderSubtle),
                // Footer
                if (actions.isNotEmpty)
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
                      children: actions,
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
