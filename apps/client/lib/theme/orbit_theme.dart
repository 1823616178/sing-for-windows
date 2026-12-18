import 'package:flutter/material.dart';

/// Shared physical motion durations and curves matching Graphite Orbit / 澄流 UI spec (04-ui.md).
abstract final class OrbitMotion {
  static const Duration fast = Duration(milliseconds: 125);
  static const Duration normal = Duration(milliseconds: 200);
  static const Duration page = Duration(milliseconds: 230);
  static const Duration modal = Duration(milliseconds: 200);
  static const Curve out = Cubic(0.22, 0.68, 0.28, 1.0);

  static bool reduced(BuildContext context) =>
      MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  static Duration durationOf(BuildContext context, Duration duration) =>
      reduced(context) ? Duration.zero : duration;
}

abstract final class OrbitFonts {
  static const headingFamily = 'Georgia';
  static const headingFallback = <String>[
    'STZhongsong',
    'Noto Serif SC',
    'Source Han Serif SC',
    'FangSong',
    'KaiTi',
    'serif',
  ];

  static const bodyFamily = 'Segoe UI Variable';
  static const bodyFallback = <String>[
    'Segoe UI',
    'Microsoft YaHei UI',
    'PingFang SC',
    'Noto Sans CJK SC',
    'sans-serif',
  ];

  static const monoFamily = 'JetBrains Mono';
  static const monoFallback = <String>[
    'Cascadia Mono',
    'Consolas',
    'Microsoft YaHei UI',
    'PingFang SC',
    'Noto Sans CJK SC',
    'monospace',
  ];

  static TextStyle heading(
    BuildContext context, {
    double size = 20,
    FontWeight weight = FontWeight.w600,
    Color? color,
  }) {
    final tokens = context.orbit;
    return TextStyle(
      fontFamily: headingFamily,
      fontFamilyFallback: headingFallback,
      fontSize: size,
      height: 1.45,
      fontWeight: weight,
      color: color ?? tokens.textPrimary,
    );
  }

  static TextStyle mono(
    BuildContext context, {
    double size = 12,
    FontWeight weight = FontWeight.w400,
    Color? color,
    double? letterSpacing,
  }) {
    final tokens = context.orbit;
    return TextStyle(
      fontFamily: monoFamily,
      fontFamilyFallback: monoFallback,
      fontSize: size,
      height: 1.45,
      fontWeight: weight,
      letterSpacing: letterSpacing,
      fontFeatures: const [FontFeature.tabularFigures()],
      color: color ?? tokens.textPrimary,
    );
  }
}

@immutable
class OrbitColorTokens extends ThemeExtension<OrbitColorTokens> {
  const OrbitColorTokens({
    required this.appBg,
    required this.surface1,
    required this.surface2,
    required this.surfaceChrome,
    required this.surfaceTab,
    required this.surfaceRail,
    required this.border,
    required this.borderSubtle,
    required this.borderControl,
    required this.scrollbar,
    required this.textPrimary,
    required this.textSecondary,
    required this.textMuted,
    required this.textDisabled,
    required this.textOnAccent,
    required this.accentPrimary,
    required this.accentPrimaryHover,
    required this.accentPrimarySoft,
    required this.accentPrimaryRing,
    required this.accentSecondary,
    required this.accentSecondarySoft,
    required this.success,
    required this.warning,
    required this.error,
    required this.closeHover,
  });

  final Color appBg;
  final Color surface1;
  final Color surface2;
  final Color surfaceChrome;
  final Color surfaceTab;
  final Color surfaceRail;
  final Color border;
  final Color borderSubtle;
  final Color borderControl;
  final Color scrollbar;
  final Color textPrimary;
  final Color textSecondary;
  final Color textMuted;
  final Color textDisabled;
  final Color textOnAccent;
  final Color accentPrimary;
  final Color accentPrimaryHover;
  final Color accentPrimarySoft;
  final Color accentPrimaryRing;
  final Color accentSecondary;
  final Color accentSecondarySoft;
  final Color success;
  final Color warning;
  final Color error;
  final Color closeHover;

  static const obsidianGold = OrbitColorTokens(
    appBg: Color(0xFF080B0A),
    surface1: Color(0xFF101514),
    surface2: Color(0xFF171E1C),
    surfaceChrome: Color(0xFF0D1211),
    surfaceTab: Color(0xFF0E1413),
    surfaceRail: Color(0xFF0D1210),
    border: Color(0xFF272D27),
    borderSubtle: Color(0xFF1D231E),
    borderControl: Color(0xFF353B31),
    scrollbar: Color(0xFF3B4138),
    textPrimary: Color(0xFFEFE9DA),
    textSecondary: Color(0xFFBFB7A4),
    textMuted: Color(0xFF827B6D),
    textDisabled: Color(0xFF555046),
    textOnAccent: Color(0xFF171209),
    accentPrimary: Color(0xFFD4AF63),
    accentPrimaryHover: Color(0xFFE5C683),
    accentPrimarySoft: Color(0x1FD4AF63),
    accentPrimaryRing: Color(0x5CD4AF63),
    accentSecondary: Color(0xFF5EC4A6),
    accentSecondarySoft: Color(0x1F5EC4A6),
    success: Color(0xFF5EC4A6),
    warning: Color(0xFFE0AD58),
    error: Color(0xFFE06A64),
    closeHover: Color(0xFFB83B32),
  );

  static const highContrast = OrbitColorTokens(
    appBg: Color(0xFF050706),
    surface1: Color(0xFF0C100F),
    surface2: Color(0xFF151C1A),
    surfaceChrome: Color(0xFF0A0D0C),
    surfaceTab: Color(0xFF0C1110),
    surfaceRail: Color(0xFF0A0D0C),
    border: Color(0xFF605845),
    borderSubtle: Color(0xFF433E32),
    borderControl: Color(0xFF8B7B59),
    scrollbar: Color(0xFF605845),
    textPrimary: Color(0xFFFBF7ED),
    textSecondary: Color(0xFFE7DEC8),
    textMuted: Color(0xFFC2B69C),
    textDisabled: Color(0xFF7B7465),
    textOnAccent: Color(0xFF171209),
    accentPrimary: Color(0xFFEAC87A),
    accentPrimaryHover: Color(0xFFF5DBB0),
    accentPrimarySoft: Color(0x2EEAC87A),
    accentPrimaryRing: Color(0x7AEAC87A),
    accentSecondary: Color(0xFF7FE0C3),
    accentSecondarySoft: Color(0x297FE0C3),
    success: Color(0xFF7FE0C3),
    warning: Color(0xFFF2C265),
    error: Color(0xFFFF7A73),
    closeHover: Color(0xFFD6453A),
  );

  @override
  OrbitColorTokens copyWith({
    Color? appBg,
    Color? surface1,
    Color? surface2,
    Color? surfaceChrome,
    Color? surfaceTab,
    Color? surfaceRail,
    Color? border,
    Color? borderSubtle,
    Color? borderControl,
    Color? scrollbar,
    Color? textPrimary,
    Color? textSecondary,
    Color? textMuted,
    Color? textDisabled,
    Color? textOnAccent,
    Color? accentPrimary,
    Color? accentPrimaryHover,
    Color? accentPrimarySoft,
    Color? accentPrimaryRing,
    Color? accentSecondary,
    Color? accentSecondarySoft,
    Color? success,
    Color? warning,
    Color? error,
    Color? closeHover,
  }) {
    return OrbitColorTokens(
      appBg: appBg ?? this.appBg,
      surface1: surface1 ?? this.surface1,
      surface2: surface2 ?? this.surface2,
      surfaceChrome: surfaceChrome ?? this.surfaceChrome,
      surfaceTab: surfaceTab ?? this.surfaceTab,
      surfaceRail: surfaceRail ?? this.surfaceRail,
      border: border ?? this.border,
      borderSubtle: borderSubtle ?? this.borderSubtle,
      borderControl: borderControl ?? this.borderControl,
      scrollbar: scrollbar ?? this.scrollbar,
      textPrimary: textPrimary ?? this.textPrimary,
      textSecondary: textSecondary ?? this.textSecondary,
      textMuted: textMuted ?? this.textMuted,
      textDisabled: textDisabled ?? this.textDisabled,
      textOnAccent: textOnAccent ?? this.textOnAccent,
      accentPrimary: accentPrimary ?? this.accentPrimary,
      accentPrimaryHover: accentPrimaryHover ?? this.accentPrimaryHover,
      accentPrimarySoft: accentPrimarySoft ?? this.accentPrimarySoft,
      accentPrimaryRing: accentPrimaryRing ?? this.accentPrimaryRing,
      accentSecondary: accentSecondary ?? this.accentSecondary,
      accentSecondarySoft: accentSecondarySoft ?? this.accentSecondarySoft,
      success: success ?? this.success,
      warning: warning ?? this.warning,
      error: error ?? this.error,
      closeHover: closeHover ?? this.closeHover,
    );
  }

  @override
  OrbitColorTokens lerp(ThemeExtension<OrbitColorTokens>? other, double t) {
    if (other is! OrbitColorTokens) return this;
    return OrbitColorTokens(
      appBg: Color.lerp(appBg, other.appBg, t)!,
      surface1: Color.lerp(surface1, other.surface1, t)!,
      surface2: Color.lerp(surface2, other.surface2, t)!,
      surfaceChrome: Color.lerp(surfaceChrome, other.surfaceChrome, t)!,
      surfaceTab: Color.lerp(surfaceTab, other.surfaceTab, t)!,
      surfaceRail: Color.lerp(surfaceRail, other.surfaceRail, t)!,
      border: Color.lerp(border, other.border, t)!,
      borderSubtle: Color.lerp(borderSubtle, other.borderSubtle, t)!,
      borderControl: Color.lerp(borderControl, other.borderControl, t)!,
      scrollbar: Color.lerp(scrollbar, other.scrollbar, t)!,
      textPrimary: Color.lerp(textPrimary, other.textPrimary, t)!,
      textSecondary: Color.lerp(textSecondary, other.textSecondary, t)!,
      textMuted: Color.lerp(textMuted, other.textMuted, t)!,
      textDisabled: Color.lerp(textDisabled, other.textDisabled, t)!,
      textOnAccent: Color.lerp(textOnAccent, other.textOnAccent, t)!,
      accentPrimary: Color.lerp(accentPrimary, other.accentPrimary, t)!,
      accentPrimaryHover: Color.lerp(accentPrimaryHover, other.accentPrimaryHover, t)!,
      accentPrimarySoft: Color.lerp(accentPrimarySoft, other.accentPrimarySoft, t)!,
      accentPrimaryRing: Color.lerp(accentPrimaryRing, other.accentPrimaryRing, t)!,
      accentSecondary: Color.lerp(accentSecondary, other.accentSecondary, t)!,
      accentSecondarySoft: Color.lerp(accentSecondarySoft, other.accentSecondarySoft, t)!,
      success: Color.lerp(success, other.success, t)!,
      warning: Color.lerp(warning, other.warning, t)!,
      error: Color.lerp(error, other.error, t)!,
      closeHover: Color.lerp(closeHover, other.closeHover, t)!,
    );
  }
}

extension OrbitThemeContext on BuildContext {
  OrbitColorTokens get orbit =>
      Theme.of(this).extension<OrbitColorTokens>() ?? OrbitColorTokens.obsidianGold;
}

ThemeData buildOrbitTheme({required bool highContrast}) {
  final tokens =
      highContrast ? OrbitColorTokens.highContrast : OrbitColorTokens.obsidianGold;

  final baseText = TextStyle(
    fontFamily: OrbitFonts.bodyFamily,
    fontFamilyFallback: OrbitFonts.bodyFallback,
    color: tokens.textPrimary,
    fontSize: 13,
    height: 1.5,
    fontFeatures: const [FontFeature.tabularFigures()],
  );

  final scheme = ColorScheme.dark(
    primary: tokens.accentPrimary,
    onPrimary: tokens.textOnAccent,
    secondary: tokens.accentSecondary,
    onSecondary: tokens.textOnAccent,
    surface: tokens.surface1,
    onSurface: tokens.textPrimary,
    error: tokens.error,
    onError: tokens.textPrimary,
    outline: tokens.borderControl,
  );

  final desktopClickableCursor = WidgetStateProperty.resolveWith<MouseCursor>(
    (states) => states.contains(WidgetState.disabled)
        ? SystemMouseCursors.basic
        : SystemMouseCursors.click,
  );

  return ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    colorScheme: scheme,
    scaffoldBackgroundColor: tokens.appBg,
    canvasColor: tokens.surface1,
    dividerColor: tokens.border,
    fontFamily: OrbitFonts.bodyFamily,
    fontFamilyFallback: OrbitFonts.bodyFallback,
    textTheme: TextTheme(
      headlineSmall: baseText.copyWith(
        fontFamily: OrbitFonts.headingFamily,
        fontFamilyFallback: OrbitFonts.headingFallback,
        fontSize: 20,
        fontWeight: FontWeight.w600,
      ),
      titleMedium: baseText.copyWith(
        fontFamily: OrbitFonts.headingFamily,
        fontFamilyFallback: OrbitFonts.headingFallback,
        fontSize: 15,
        fontWeight: FontWeight.w600,
      ),
      titleSmall: baseText.copyWith(
        fontFamily: OrbitFonts.headingFamily,
        fontFamilyFallback: OrbitFonts.headingFallback,
        fontSize: 13,
        fontWeight: FontWeight.w600,
      ),
      bodyMedium: baseText,
      bodySmall: baseText.copyWith(fontSize: 12, color: tokens.textSecondary),
      labelMedium: baseText.copyWith(
        fontSize: 12.5,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.2,
      ),
    ),
    scrollbarTheme: ScrollbarThemeData(
      thumbColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.dragged)) {
          return tokens.accentPrimary;
        }
        if (states.contains(WidgetState.hovered)) {
          return tokens.accentPrimary.withValues(alpha: 0.72);
        }
        return tokens.scrollbar;
      }),
      thickness: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.hovered) ||
            states.contains(WidgetState.dragged)) {
          return 8;
        }
        return 6;
      }),
      radius: const Radius.circular(4),
      interactive: true,
    ),
    tooltipTheme: TooltipThemeData(
      waitDuration: const Duration(milliseconds: 280),
      decoration: BoxDecoration(
        color: tokens.surface2,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: tokens.borderControl),
      ),
      textStyle: baseText.copyWith(fontSize: 11.5, color: tokens.textPrimary),
    ),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: tokens.accentPrimary,
      selectionColor: tokens.accentPrimarySoft,
      selectionHandleColor: tokens.accentPrimary,
    ),
    inputDecorationTheme: InputDecorationTheme(
      isDense: true,
      filled: true,
      fillColor: tokens.appBg,
      hintStyle: baseText.copyWith(fontSize: 12.5, color: tokens.textMuted),
      labelStyle: baseText.copyWith(fontSize: 12.5, color: tokens.textSecondary),
      contentPadding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(5),
        borderSide: BorderSide(color: tokens.borderControl),
      ),
      disabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(5),
        borderSide: BorderSide(color: tokens.borderSubtle),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(5),
        borderSide: BorderSide(color: tokens.accentPrimary, width: 1.4),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(5),
        borderSide: BorderSide(color: tokens.error),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(5),
        borderSide: BorderSide(color: tokens.error, width: 1.4),
      ),
    ),
    switchTheme: SwitchThemeData(
      mouseCursor: desktopClickableCursor,
      thumbColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return tokens.textDisabled;
        if (states.contains(WidgetState.selected)) return tokens.textOnAccent;
        return tokens.textSecondary;
      }),
      trackColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return tokens.surface1;
        if (states.contains(WidgetState.selected)) return tokens.accentPrimary;
        return tokens.surface2;
      }),
      trackOutlineColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return Colors.transparent;
        return tokens.borderControl;
      }),
      trackOutlineWidth: const WidgetStatePropertyAll(1),
    ),
    checkboxTheme: CheckboxThemeData(
      mouseCursor: desktopClickableCursor,
      fillColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return tokens.accentPrimary;
        return Colors.transparent;
      }),
      checkColor: WidgetStatePropertyAll(tokens.textOnAccent),
      side: BorderSide(color: tokens.borderControl, width: 1.4),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(3)),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: ButtonStyle(mouseCursor: desktopClickableCursor),
    ),
    textButtonTheme: TextButtonThemeData(
      style: ButtonStyle(mouseCursor: desktopClickableCursor),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ButtonStyle(mouseCursor: desktopClickableCursor),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: ButtonStyle(mouseCursor: desktopClickableCursor),
    ),
    listTileTheme: ListTileThemeData(mouseCursor: desktopClickableCursor),
    popupMenuTheme: PopupMenuThemeData(
      mouseCursor: desktopClickableCursor,
      color: tokens.surface2,
      elevation: 12,
      shadowColor: const Color(0xAA000000),
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(7),
        side: BorderSide(color: tokens.borderControl),
      ),
      textStyle: baseText.copyWith(fontSize: 12.5, color: tokens.textPrimary),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: tokens.accentPrimary,
      linearTrackColor: tokens.surface2,
      linearMinHeight: 4,
      borderRadius: BorderRadius.circular(4),
    ),
    extensions: [tokens],
  );
}
