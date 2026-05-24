import 'package:flutter/material.dart';

/// Keepcrate theme (MD/decisions.md DEC-001).
///
/// Every brand colour is referenced to a Pantone code. Hex values were read off
/// pantone-colours.com on 2026-12-11 (an unofficial site; screen approximations).
/// The contrast ratios in the comments were measured with WCAG 2 relative luminance.
///
/// Look rules (playbook UI-13..UI-21): flat fills only. No gradients, glows or
/// coloured shadows. Edges come from a tone step, not a border plus a shadow.
/// The stamp red only marks danger or errors. Kraft is a fill only: it is
/// 2.1:1 on white, so it is never used for text or icons.
class AppTheme {
  AppTheme._();

  // --- Pantone references -------------------------------------------------
  static const Color black4C = Color(0xFF31261D); // Pantone Black 4 C
  static const Color paper7527 = Color(0xFFEDE6DD); // Pantone 7527 C
  static const Color kraft7503 = Color(0xFFC8B08A); // Pantone 7503 C
  static const Color kraft7532 = Color(0xFF766340); // Pantone 7532 C
  static const Color red1805 = Color(0xFFAF2626); // Pantone 1805 C
  static const Color red177 = Color(0xFFF9827F); // Pantone 177 C
  static const Color pencil405 = Color(0xFF6B5E4F); // Pantone 405 C
  static const Color pencil7530 = Color(0xFFB9AB96); // Pantone 7530 C
  static const Color white = Color(0xFFFFFFFF);

  // Tone steps (not Pantone references): a card surface on the dark ground, and
  // hairlines. Dark surface #42352A: paper 9.6, pencil 5.3, red 177 4.8.
  static const Color surfaceDark = Color(0xFF42352A);
  static const Color lineLight = Color(0xFFDDD2C3);
  static const Color lineDark = Color(0xFF55463A);

  // --- Type ---------------------------------------------------------------
  static const String displayFamily = 'BigShouldersStencil';
  static const String uiFamily = 'Archivo';

  /// Both fonts are variable, so the weight is set on the `wght` axis as well
  /// as through [FontWeight].
  static TextStyle _style(String family, double size, int weight,
      {Color? color, double? height, double? letterSpacing}) {
    return TextStyle(
      fontFamily: family,
      fontSize: size,
      fontWeight: FontWeight.values[(weight ~/ 100) - 1],
      fontVariations: [FontVariation.weight(weight.toDouble())],
      color: color,
      height: height,
      letterSpacing: letterSpacing,
    );
  }

  /// Stencil display style for the wordmark, screen titles and crate labels.
  static TextStyle display(double size, {Color? color, int weight = 700}) =>
      _style(displayFamily, size, weight, color: color, height: 1.05);

  // --- Context-aware tokens ----------------------------------------------
  // Read from the active palette (a ThemeExtension), so every theme below works
  // without screens knowing which one is in use.
  static CrateColors _c(BuildContext c) =>
      Theme.of(c).extension<CrateColors>() ?? themes.first.colors;

  static bool isDark(BuildContext c) => Theme.of(c).brightness == Brightness.dark;
  static bool isHighContrast(BuildContext c) => _c(c).highContrast;
  static Color page(BuildContext c) => _c(c).page;
  static Color ink(BuildContext c) => _c(c).ink;
  static Color muted(BuildContext c) => _c(c).muted;
  static Color stamp(BuildContext c) => _c(c).stamp;
  static Color kraft(BuildContext c) => _c(c).kraft;
  static Color surface(BuildContext c) => _c(c).surface;
  static Color line(BuildContext c) => _c(c).line;

  // Older names still used by the screens.
  static Color getTextPrimary(BuildContext c) => ink(c);
  static Color getTextSecondary(BuildContext c) => muted(c);
  static Color getSurfaceColor(BuildContext c) => surface(c);
  static Color getBorderColor(BuildContext c) => line(c);

  // --- Theme candidates ----------------------------------------------------
  // Six themes kept by the owner from seven candidates (MD/decisions.md DEC-002). Contrast ratios were measured with WCAG 2:
  // text is at least 4.5:1 on page and surface, and at least 7:1 in the two
  // Ledger themes. "White" and "black" mean unprinted paper and screen, not
  // Pantone inks.
  static const List<KeepcrateTheme> themes = [
    KeepcrateTheme(
      id: 'kraft',
      name: 'Kraft',
      description: 'White page, Black 4 C ink, 7503 C kraft slips',
      brightness: Brightness.light,
      colors: CrateColors(
        page: white, ink: black4C, muted: pencil405, surface: paper7527,
        stamp: red1805, kraft: kraft7503, line: lineLight),
    ),
    KeepcrateTheme(
      id: 'crate_night',
      name: 'Crate night',
      description: 'Black 4 C ground, 7527 C paper ink, 177 C stamp',
      brightness: Brightness.dark,
      colors: CrateColors(
        page: black4C, ink: paper7527, muted: pencil7530, surface: surfaceDark,
        stamp: red177, kraft: kraft7532, line: lineDark),
    ),
    KeepcrateTheme(
      id: 'ledger',
      name: 'Ledger',
      description: 'High contrast: white, Black 6 C ink, 2 px outlines',
      brightness: Brightness.light,
      colors: CrateColors(
        page: white, ink: Color(0xFF101820), muted: Color(0xFF3D3935),
        surface: white, stamp: Color(0xFFAF1E2D), kraft: Color(0xFFE9D2A1),
        line: Color(0xFF101820), highContrast: true),
    ),
    KeepcrateTheme(
      id: 'ledger_night',
      name: 'Ledger night',
      description: 'High contrast: Black 6 C ground, white ink, 2 px outlines',
      brightness: Brightness.dark,
      colors: CrateColors(
        page: Color(0xFF101820), ink: white, muted: Color(0xFFDDDBD1),
        surface: Color(0xFF101820), stamp: red177, kraft: Color(0xFF886531),
        line: white, highContrast: true),
    ),
    KeepcrateTheme(
      id: 'aluminium',
      name: 'Aluminium',
      description: '427 C grey page, white panels, 1675 C tag orange',
      brightness: Brightness.light,
      colors: CrateColors(
        page: Color(0xFFDDDBD1), ink: Color(0xFF101820), muted: Color(0xFF3D3935),
        surface: white, stamp: Color(0xFFA53F0F), kraft: kraft7503,
        line: Color(0xFFADAFAA)),
    ),
    KeepcrateTheme(
      id: 'card',
      name: 'Card',
      description: 'White page, 7541 C card stock, 187 C rule red',
      brightness: Brightness.light,
      colors: CrateColors(
        page: white, ink: Color(0xFF101820), muted: Color(0xFF5B6E7A),
        surface: Color(0xFFEAEFF2), stamp: Color(0xFFAF1E2D),
        kraft: Color(0xFFE9D2A1), line: Color(0xFFC2D1D3)),
    ),
  ];

  static KeepcrateTheme byId(String id) =>
      themes.firstWhere((t) => t.id == id, orElse: () => themes.first);

  /// Older saved values were 'light' and 'dark'.
  static String migrateId(String? saved) {
    if (saved == null || saved == 'light') return 'kraft';
    if (saved == 'dark') return 'crate_night';
    return themes.any((t) => t.id == saved) ? saved : 'kraft';
  }

  static ThemeData build(KeepcrateTheme t) {
    final c = t.colors;
    final hc = c.highContrast;
    final page = c.page, ink = c.ink, muted = c.muted, line = c.line;
    final surface = c.surface, stamp = c.stamp, kraft = c.kraft;
    final scheme = ColorScheme(
      brightness: t.brightness,
      primary: ink,
      onPrimary: page,
      secondary: kraft,
      onSecondary: ink,
      error: stamp,
      onError: page,
      surface: page,
      onSurface: ink,
      onSurfaceVariant: muted,
      surfaceContainerLowest: page,
      surfaceContainerLow: surface,
      surfaceContainer: surface,
      surfaceContainerHigh: surface,
      surfaceContainerHighest: surface,
      outline: line,
      outlineVariant: line,
    );

    final text = TextTheme(
      displayLarge: display(56, color: ink),
      headlineLarge: display(40, color: ink),
      headlineMedium: display(30, color: ink),
      headlineSmall: display(24, color: ink),
      titleLarge: _style(uiFamily, 18, 600, color: ink),
      titleMedium: _style(uiFamily, 16, 600, color: ink),
      titleSmall: _style(uiFamily, 14, 600, color: ink),
      bodyLarge: _style(uiFamily, 16, 400, color: ink, height: 1.5),
      bodyMedium: _style(uiFamily, 14, 400, color: ink, height: 1.45),
      bodySmall: _style(uiFamily, 13, 400, color: muted, height: 1.4),
      labelLarge: _style(uiFamily, 15, 600, color: ink),
      labelMedium: _style(uiFamily, 13, 500, color: ink),
      labelSmall: _style(uiFamily, 12, 500, color: muted),
    );

    final rounded = RoundedRectangleBorder(borderRadius: BorderRadius.circular(10));

    return ThemeData(
      useMaterial3: true,
      brightness: t.brightness,
      colorScheme: scheme,
      fontFamily: uiFamily,
      textTheme: text,
      scaffoldBackgroundColor: page,
      extensions: [c],
      canvasColor: page,
      dividerColor: line,
      dividerTheme: DividerThemeData(color: line, thickness: 1, space: 1),
      iconTheme: IconThemeData(color: ink),
      appBarTheme: AppBarTheme(
        backgroundColor: page,
        foregroundColor: ink,
        elevation: 0,
        scrolledUnderElevation: 0,
        surfaceTintColor: Colors.transparent,
        titleTextStyle: display(26, color: ink),
      ),
      cardTheme: CardThemeData(
        color: surface,
        elevation: 0,
        margin: EdgeInsets.zero,
        surfaceTintColor: Colors.transparent,
        shape: hc
            ? RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
                side: BorderSide(color: line, width: 2),
              )
            : rounded,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: false,
        labelStyle: TextStyle(color: muted),
        hintStyle: TextStyle(color: muted, fontSize: 15),
        prefixIconColor: muted,
        suffixIconColor: muted,
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: muted),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: hc ? ink : muted, width: hc ? 2 : 1),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: ink, width: 2),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: stamp, width: 2),
        ),
        focusedErrorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: stamp, width: 2),
        ),
        errorStyle: TextStyle(color: stamp, fontSize: 13),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: ink,
          foregroundColor: page,
          elevation: 0,
          minimumSize: const Size(64, 48),
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
          shape: rounded,
          textStyle: _style(uiFamily, 16, 600),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: ink,
          minimumSize: const Size(64, 48),
          side: BorderSide(color: ink, width: 1.5),
          shape: rounded,
          textStyle: _style(uiFamily, 16, 600),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: ink,
          minimumSize: const Size(48, 48),
          textStyle: _style(uiFamily, 15, 600),
        ),
      ),
      floatingActionButtonTheme: FloatingActionButtonThemeData(
        backgroundColor: ink,
        foregroundColor: page,
        elevation: 0,
        focusElevation: 0,
        hoverElevation: 0,
        highlightElevation: 0,
        shape: rounded,
      ),
      chipTheme: ChipThemeData(
        backgroundColor: page,
        selectedColor: ink,
        labelStyle: TextStyle(color: ink, fontFamily: uiFamily),
        secondaryLabelStyle: TextStyle(color: page, fontFamily: uiFamily),
        side: BorderSide(color: muted),
        shape: rounded,
        showCheckmark: false,
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: ink,
        linearTrackColor: line,
        circularTrackColor: Colors.transparent,
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: ink,
        contentTextStyle: TextStyle(color: page, fontSize: 15),
        actionTextColor: page,
        behavior: SnackBarBehavior.floating,
        shape: rounded,
        elevation: 0,
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: page,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: line),
        ),
        titleTextStyle: display(24, color: ink),
        contentTextStyle: TextStyle(color: ink, fontSize: 15, height: 1.45),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: page,
        surfaceTintColor: Colors.transparent,
        elevation: 2,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: line),
        ),
        textStyle: TextStyle(color: ink, fontSize: 15),
      ),
      listTileTheme: ListTileThemeData(
        iconColor: ink,
        textColor: ink,
        shape: rounded,
      ),
    );
  }
}

/// The colours of one theme, carried on [ThemeData] as an extension.
@immutable
class CrateColors extends ThemeExtension<CrateColors> {
  const CrateColors({
    required this.page,
    required this.ink,
    required this.muted,
    required this.surface,
    required this.stamp,
    required this.kraft,
    required this.line,
    this.highContrast = false,
  });

  final Color page, ink, muted, surface, stamp, kraft, line;
  final bool highContrast;

  @override
  CrateColors copyWith({
    Color? page,
    Color? ink,
    Color? muted,
    Color? surface,
    Color? stamp,
    Color? kraft,
    Color? line,
    bool? highContrast,
  }) =>
      CrateColors(
        page: page ?? this.page,
        ink: ink ?? this.ink,
        muted: muted ?? this.muted,
        surface: surface ?? this.surface,
        stamp: stamp ?? this.stamp,
        kraft: kraft ?? this.kraft,
        line: line ?? this.line,
        highContrast: highContrast ?? this.highContrast,
      );

  @override
  CrateColors lerp(ThemeExtension<CrateColors>? other, double t) =>
      (other is CrateColors && t >= 0.5) ? other : this;
}

/// One selectable theme.
@immutable
class KeepcrateTheme {
  const KeepcrateTheme({
    required this.id,
    required this.name,
    required this.description,
    required this.brightness,
    required this.colors,
  });

  final String id, name, description;
  final Brightness brightness;
  final CrateColors colors;
}
