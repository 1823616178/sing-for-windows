import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/orbit_theme.dart';
import 'orbit_action.dart';

export 'orbit_action.dart';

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
      child: Material(
        type: MaterialType.transparency,
        child: padding != null
            ? Padding(padding: padding!, child: child)
            : child,
      ),
    );
  }
}

enum OrbitButtonStyle { primary, tinted, secondary, link, danger }

class OrbitButton extends StatefulWidget {
  const OrbitButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.style = OrbitButtonStyle.secondary,
    this.expand = false,
    this.loading = false,
    this.showProgress = false,
    this.compact = false,
  });

  final String label;
  final OrbitCallback? onPressed;
  final bool loading;

  /// A cancellable action can show progress while remaining clickable.
  final bool showProgress;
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
  bool _focused = false;

  @override
  Widget build(BuildContext context) => OrbitAction(
    loading: widget.loading,
    inline: widget.icon != null,
    color: widget.style == OrbitButtonStyle.primary
        ? context.orbit.textOnAccent
        : widget.style == OrbitButtonStyle.danger
        ? context.orbit.error
        : null,
    builder: (run, busy) => _content(context, run, busy),
  );

  Widget _content(BuildContext context, OrbitRun run, bool busy) {
    final t = context.orbit;
    final enabled = widget.onPressed != null && !busy;
    void activate() {
      final callback = widget.onPressed;
      if (callback != null) run(callback);
    }

    final reduced = OrbitMotion.reduced(context);

    Color bg;
    Color fg;
    Color border;
    final interactive = enabled || busy;
    switch (widget.style) {
      case OrbitButtonStyle.primary:
        bg = !interactive
            ? t.borderControl
            : (_hovered ? t.accentPrimaryHover : t.accentPrimary);
        fg = !interactive ? t.textMuted : t.textOnAccent;
        border = _focused ? t.textPrimary : Colors.transparent;
      case OrbitButtonStyle.tinted:
        bg = !interactive
            ? Colors.transparent
            : (_hovered
                  ? t.accentPrimary.withValues(alpha: 0.22)
                  : t.accentPrimarySoft);
        fg = !interactive
            ? t.textDisabled
            : (_hovered ? t.accentPrimaryHover : t.accentPrimary);
        border = !interactive
            ? t.borderSubtle
            : (_focused
                  ? t.accentPrimary
                  : (_hovered ? t.accentPrimary : t.accentPrimaryRing));
      case OrbitButtonStyle.secondary:
        bg = _hovered && interactive ? t.surface2 : Colors.transparent;
        fg = !interactive
            ? t.textDisabled
            : (_hovered ? t.textPrimary : t.textSecondary);
        border = _focused
            ? t.accentPrimary
            : (_hovered && interactive ? t.accentPrimaryRing : t.borderControl);
      case OrbitButtonStyle.link:
        bg = _hovered && interactive ? t.accentPrimarySoft : Colors.transparent;
        fg = !interactive
            ? t.textDisabled
            : (_hovered ? t.accentPrimaryHover : t.accentPrimary);
        border = _focused ? t.accentPrimaryRing : Colors.transparent;
      case OrbitButtonStyle.danger:
        bg = _hovered && interactive ? t.closeHover : Colors.transparent;
        fg = !interactive
            ? t.textDisabled
            : (_hovered ? t.textPrimary : t.error);
        border = _focused
            ? t.error
            : (_hovered && interactive
                  ? t.closeHover
                  : t.error.withValues(alpha: 0.55));
    }

    final minHeight = widget.compact ? 30.0 : 34.0;
    final hPad = widget.style == OrbitButtonStyle.link ? 8.0 : 14.0;

    return Semantics(
      button: true,
      enabled: enabled,
      label: widget.label,
      child: FocusableActionDetector(
        enabled: enabled || busy,
        onShowHoverHighlight: (v) => setState(() => _hovered = v),
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        actions: enabled
            ? <Type, Action<Intent>>{
                ActivateIntent: CallbackAction<ActivateIntent>(
                  onInvoke: (_) {
                    activate();
                    return null;
                  },
                ),
                ButtonActivateIntent: CallbackAction<ButtonActivateIntent>(
                  onInvoke: (_) {
                    activate();
                    return null;
                  },
                ),
              }
            : const <Type, Action<Intent>>{},
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled ? (_) => setState(() => _pressed = true) : null,
          onTapUp: enabled ? (_) => setState(() => _pressed = false) : null,
          onTapCancel: () => setState(() => _pressed = false),
          onTap: enabled ? activate : null,
          child: MouseRegion(
            cursor: busy
                ? SystemMouseCursors.progress
                : enabled
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            child: AnimatedScale(
              scale: reduced
                  ? 1
                  : _pressed
                  ? .96
                  : busy
                  ? .985
                  : 1,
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
                  border: Border.all(color: border, width: _focused ? 1.4 : 1),
                  boxShadow: _focused
                      ? [BoxShadow(color: t.accentPrimaryRing, blurRadius: 6)]
                      : null,
                ),
                child: Row(
                  mainAxisSize: widget.expand
                      ? MainAxisSize.max
                      : MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (widget.icon != null) ...[
                      SizedBox.square(
                        dimension: 15,
                        child: AnimatedSwitcher(
                          duration: OrbitMotion.durationOf(
                            context,
                            OrbitMotion.fast,
                          ),
                          switchInCurve: OrbitMotion.out,
                          child:
                              (busy || widget.showProgress) &&
                                  ModalRoute.isCurrentOf(context) != false
                              ? OrbitLoadingIndicator(color: fg, round: true)
                              : Icon(widget.icon, size: 15, color: fg),
                        ),
                      ),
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
    return AnimatedContainer(
      duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
      curve: OrbitMotion.out,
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
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                color: fg,
                fontWeight: FontWeight.w500,
              ),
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
    return AnimatedContainer(
      duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
      curve: OrbitMotion.out,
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
    return AnimatedContainer(
      duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
      curve: OrbitMotion.out,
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
    final textScale = MediaQuery.textScalerOf(context).scale(14) / 14.0;
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 12),
      decoration: showTopBorder
          ? BoxDecoration(
              border: Border(top: BorderSide(color: t.border)),
            )
          : null,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final stackVertical =
              trailing != null &&
              (constraints.maxWidth < 400 ||
                  (constraints.maxWidth < 540 && textScale > 1.35));
          final labels = Column(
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
          );
          if (stackVertical) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                labels,
                const SizedBox(height: 10),
                Align(alignment: Alignment.centerLeft, child: trailing!),
              ],
            );
          }
          return Row(
            children: [
              Expanded(child: labels),
              if (trailing != null) ...[const SizedBox(width: 12), trailing!],
            ],
          );
        },
      ),
    );
  }
}

class OrbitSegmentOption<T> {
  const OrbitSegmentOption({
    required this.value,
    required this.label,
    this.icon,
    this.swatch,
  });

  final T value;
  final String label;
  final IconData? icon;
  final Color? swatch;
}

/// Recessed Obsidian Gold segmented control for mode switches and compact choices.
class OrbitSegmentedControl<T> extends StatelessWidget {
  const OrbitSegmentedControl({
    super.key,
    required this.options,
    required this.value,
    required this.onChanged,
    this.expand = false,
    this.enabled = true,
  });

  final List<OrbitSegmentOption<T>> options;
  final T value;
  final OrbitValueCallback<T> onChanged;
  final bool expand;
  final bool enabled;

  @override
  Widget build(BuildContext context) =>
      OrbitAction(builder: (run, busy) => _content(context, run, busy));

  Widget _content(BuildContext context, OrbitRun run, bool busy) {
    final t = context.orbit;
    final items = options.map((opt) {
      final selected = opt.value == value;
      return _SegmentItem(
        option: opt,
        selected: selected,
        enabled: enabled,
        busy: busy,
        onTap: () => run(() => onChanged(opt.value)),
      );
    }).toList();
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: t.appBg,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: t.border),
      ),
      child: expand
          ? Row(
              mainAxisSize: MainAxisSize.max,
              children: items.map((tile) => Expanded(child: tile)).toList(),
            )
          : Wrap(spacing: 2, runSpacing: 2, children: items),
    );
  }
}

class _SegmentItem<T> extends StatefulWidget {
  const _SegmentItem({
    required this.option,
    required this.selected,
    required this.enabled,
    required this.busy,
    required this.onTap,
  });

  final OrbitSegmentOption<T> option;
  final bool selected;
  final bool enabled;
  final bool busy;
  final VoidCallback onTap;

  @override
  State<_SegmentItem<T>> createState() => _SegmentItemState<T>();
}

class _SegmentItemState<T> extends State<_SegmentItem<T>> {
  bool _hovered = false;
  bool _focused = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final reduced = OrbitMotion.reduced(context);
    final active = widget.selected;
    final canTap = widget.enabled && !widget.busy;
    final fg = !widget.enabled
        ? t.textDisabled
        : active
        ? t.accentPrimaryHover
        : (_hovered ? t.textPrimary : t.textSecondary);
    return Semantics(
      button: true,
      selected: active,
      enabled: canTap,
      label: widget.option.label,
      child: FocusableActionDetector(
        enabled: widget.enabled,
        onShowHoverHighlight: (v) => setState(() => _hovered = v),
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        actions: canTap
            ? <Type, Action<Intent>>{
                ActivateIntent: CallbackAction<ActivateIntent>(
                  onInvoke: (_) {
                    widget.onTap();
                    return null;
                  },
                ),
                ButtonActivateIntent: CallbackAction<ButtonActivateIntent>(
                  onInvoke: (_) {
                    widget.onTap();
                    return null;
                  },
                ),
              }
            : const <Type, Action<Intent>>{},
        child: MouseRegion(
          cursor: widget.busy
              ? SystemMouseCursors.progress
              : widget.enabled
              ? SystemMouseCursors.click
              : SystemMouseCursors.basic,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: canTap ? (_) => setState(() => _pressed = true) : null,
            onTapUp: canTap ? (_) => setState(() => _pressed = false) : null,
            onTapCancel: () => setState(() => _pressed = false),
            onTap: canTap ? widget.onTap : null,
            child: AnimatedScale(
              scale: reduced ? 1.0 : (_pressed ? 0.96 : 1.0),
              duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
              curve: OrbitMotion.out,
              child: AnimatedContainer(
                duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                curve: OrbitMotion.out,
                padding: const EdgeInsets.symmetric(
                  horizontal: 11,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: active
                      ? t.accentPrimarySoft
                      : (_hovered && widget.enabled
                            ? t.surface2
                            : Colors.transparent),
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(
                    color: _focused
                        ? t.accentPrimary
                        : (active ? t.accentPrimaryRing : Colors.transparent),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (widget.option.swatch != null) ...[
                      Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: widget.option.swatch,
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: t.borderControl,
                            width: 0.8,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                    ] else if (widget.option.icon != null) ...[
                      Icon(widget.option.icon, size: 13.5, color: fg),
                      const SizedBox(width: 6),
                    ],
                    Flexible(
                      child: Text(
                        widget.option.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: active
                              ? FontWeight.w600
                              : FontWeight.w500,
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

/// Crisp Obsidian Gold toggle switch with focus ring and tactile animation.
class OrbitSwitch extends StatefulWidget {
  const OrbitSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    this.semanticLabel,
  });

  final bool value;
  final OrbitValueCallback<bool>? onChanged;
  final String? semanticLabel;

  @override
  State<OrbitSwitch> createState() => _OrbitSwitchState();
}

class _OrbitSwitchState extends State<OrbitSwitch> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) =>
      OrbitAction(builder: (run, busy) => _content(context, run, busy));

  Widget _content(BuildContext context, OrbitRun run, bool busy) {
    final t = context.orbit;
    final enabled = widget.onChanged != null && !busy;
    final interactive = enabled || busy;
    void activate() {
      final callback = widget.onChanged;
      if (callback != null) run(() => callback(!widget.value));
    }

    final on = widget.value;
    return Semantics(
      toggled: on,
      enabled: enabled,
      label: widget.semanticLabel,
      child: FocusableActionDetector(
        enabled: interactive,
        onShowHoverHighlight: (v) => setState(() => _hovered = v),
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        actions: enabled
            ? <Type, Action<Intent>>{
                ActivateIntent: CallbackAction<ActivateIntent>(
                  onInvoke: (_) {
                    activate();
                    return null;
                  },
                ),
              }
            : const <Type, Action<Intent>>{},
        child: MouseRegion(
          cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: enabled ? activate : null,
            child: AnimatedContainer(
              duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
              curve: OrbitMotion.out,
              width: 42,
              height: 24,
              padding: const EdgeInsets.all(2.5),
              decoration: BoxDecoration(
                color: !interactive
                    ? t.surface1
                    : on
                    ? t.accentPrimary
                    : (_hovered ? t.surface2 : t.appBg),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: _focused
                      ? t.accentPrimaryHover
                      : on
                      ? t.accentPrimary
                      : (_hovered ? t.accentPrimaryRing : t.borderControl),
                  width: _focused ? 1.5 : 1,
                ),
                boxShadow: on && interactive
                    ? [BoxShadow(color: t.accentPrimarySoft, blurRadius: 8)]
                    : null,
              ),
              child: AnimatedAlign(
                duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                curve: OrbitMotion.out,
                alignment: on ? Alignment.centerRight : Alignment.centerLeft,
                child: Container(
                  width: 17,
                  height: 17,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: !interactive
                        ? t.textDisabled
                        : on
                        ? t.textOnAccent
                        : (_hovered ? t.textPrimary : t.textSecondary),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Unified Obsidian Gold input field with optional label, prefix icon, read-only badge,
/// and password visibility toggle.
class OrbitTextField extends StatefulWidget {
  const OrbitTextField({
    super.key,
    this.controller,
    this.label,
    this.labelTrailing,
    this.hintText,
    this.prefixIcon,
    this.suffix,
    this.obscureText = false,
    this.showPasswordToggle = false,
    this.readOnly = false,
    this.enabled = true,
    this.autofocus = false,
    this.keyboardType,
    this.textInputAction,
    this.onChanged,
    this.onSubmitted,
  });

  final TextEditingController? controller;
  final String? label;
  final Widget? labelTrailing;
  final String? hintText;
  final IconData? prefixIcon;
  final Widget? suffix;
  final bool obscureText;
  final bool showPasswordToggle;
  final bool readOnly;
  final bool enabled;
  final bool autofocus;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;

  @override
  State<OrbitTextField> createState() => _OrbitTextFieldState();
}

class _OrbitTextFieldState extends State<OrbitTextField> {
  late bool _obscured = widget.obscureText;

  @override
  void didUpdateWidget(covariant OrbitTextField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.obscureText != widget.obscureText) {
      _obscured = widget.obscureText;
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    Widget? suffixIcon = widget.suffix;
    if (widget.obscureText && widget.showPasswordToggle) {
      suffixIcon = OrbitIconButton(
        tooltip: _obscured ? '显示密码' : '隐藏密码',
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
        icon: Icon(
          _obscured ? LucideIcons.eye : LucideIcons.eyeOff,
          size: 15,
          color: t.textMuted,
        ),
        onPressed: widget.enabled
            ? () => setState(() => _obscured = !_obscured)
            : null,
      );
    } else if (widget.readOnly && suffixIcon == null) {
      suffixIcon = Padding(
        padding: const EdgeInsets.only(right: 10),
        child: Icon(LucideIcons.lock, size: 13.5, color: t.textMuted),
      );
    }

    final field = TextField(
      controller: widget.controller,
      readOnly: widget.readOnly,
      enabled: widget.enabled,
      autofocus: widget.autofocus,
      autocorrect: false,
      enableSuggestions: false,
      obscureText: widget.obscureText ? _obscured : false,
      keyboardType: widget.keyboardType,
      textInputAction: widget.textInputAction,
      onChanged: widget.onChanged,
      onSubmitted: widget.onSubmitted,
      style: TextStyle(
        fontSize: 13,
        color: widget.readOnly ? t.textSecondary : t.textPrimary,
      ),
      cursorColor: t.accentPrimary,
      decoration: InputDecoration(
        hintText: widget.hintText,
        hintStyle: TextStyle(fontSize: 12.5, color: t.textMuted),
        isDense: true,
        filled: true,
        fillColor: widget.readOnly ? t.surface2 : t.appBg,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 11,
          vertical: 11,
        ),
        prefixIcon: widget.prefixIcon == null
            ? null
            : Icon(widget.prefixIcon, size: 15, color: t.textMuted),
        prefixIconConstraints: const BoxConstraints(
          minWidth: 36,
          minHeight: 36,
        ),
        suffixIcon: suffixIcon,
        suffixIconConstraints: const BoxConstraints(
          minWidth: 32,
          minHeight: 32,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(5),
          borderSide: BorderSide(
            color: widget.readOnly ? t.border : t.borderControl,
          ),
        ),
        disabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(5),
          borderSide: BorderSide(color: t.borderSubtle),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(5),
          borderSide: BorderSide(
            color: widget.readOnly ? t.borderControl : t.accentPrimary,
            width: widget.readOnly ? 1 : 1.4,
          ),
        ),
      ),
    );

    if (widget.label == null) return field;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                widget.label!,
                style: TextStyle(
                  color: t.textSecondary,
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            if (widget.labelTrailing != null) widget.labelTrailing!,
          ],
        ),
        const SizedBox(height: 6),
        field,
      ],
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
                // Body
                Flexible(child: _OrbitModalScrollBody(child: body)),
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

class _OrbitModalScrollBody extends StatefulWidget {
  const _OrbitModalScrollBody({required this.child});

  final Widget child;

  @override
  State<_OrbitModalScrollBody> createState() => _OrbitModalScrollBodyState();
}

class _OrbitModalScrollBodyState extends State<_OrbitModalScrollBody> {
  final ScrollController _controller = ScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scrollbar(
      controller: _controller,
      thumbVisibility: true,
      interactive: true,
      child: SingleChildScrollView(
        controller: _controller,
        primary: false,
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
        child: widget.child,
      ),
    );
  }
}
