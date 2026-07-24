import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';

import 'app_colors.dart';

/// Amaan design system: Cairo for display/headers, Inter for body,
/// IBM Plex Mono for timestamps/ids/metadata (applied ad hoc via
/// [AppText.mono], since Flutter's TextTheme has no dedicated mono slot).
/// Buttons are pill-shaped (999) or 14-radius per the "no hard corners"
/// rule; avatars are square-ish 14-radius, handled at the call site.
class AppTheme {
  AppTheme._();

  static const _pill = 999.0;
  static const _radius14 = 14.0;

  static ThemeData light = _build(AppColors.light, Brightness.light);
  static ThemeData dark = _build(AppColors.dark, Brightness.dark);

  static ThemeData _build(AppColors c, Brightness brightness) {
    final colorScheme = ColorScheme(
      brightness: brightness,
      primary: c.primary,
      onPrimary: c.background,
      secondary: c.gold,
      onSecondary: c.text,
      error: c.maroon,
      onError: c.background,
      surface: c.surface,
      onSurface: c.text,
      surfaceContainerHighest: c.surfaceAlt,
      onSurfaceVariant: c.textMuted,
      outline: c.divider,
      primaryContainer: c.surfaceAlt,
      onPrimaryContainer: c.text,
    );

    final base = ThemeData(useMaterial3: true, brightness: brightness);
    final textTheme = _textTheme(base.textTheme, c);

    return base.copyWith(
      colorScheme: colorScheme,
      scaffoldBackgroundColor: c.background,
      textTheme: textTheme,
      extensions: [c],
      appBarTheme: AppBarTheme(
        backgroundColor: c.background,
        foregroundColor: c.text,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        titleTextStyle: GoogleFonts.cairo(
          fontSize: 22,
          fontWeight: FontWeight.w800,
          color: c.text,
        ),
      ),
      dividerTheme: DividerThemeData(color: c.divider, space: 1, thickness: 1),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: c.primary,
          foregroundColor: c.background,
          minimumSize: const Size(double.infinity, 48),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(_pill),
          ),
          textStyle: GoogleFonts.inter(fontWeight: FontWeight.w600, fontSize: 15),
        ),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: c.primary,
          foregroundColor: c.background,
          minimumSize: const Size(48, 48),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(_pill),
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: c.primary,
          side: BorderSide(color: c.divider),
          minimumSize: const Size(48, 48),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(_pill),
          ),
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(
          minimumSize: const Size(48, 48),
          foregroundColor: c.primary,
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: c.surfaceAlt,
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(_radius14),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(_radius14),
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(_radius14),
          borderSide: BorderSide(color: c.primary, width: 1.5),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(_radius14),
          borderSide: BorderSide(color: c.maroon, width: 1.2),
        ),
        labelStyle: GoogleFonts.inter(color: c.textMuted),
        hintStyle: GoogleFonts.inter(color: c.textMuted),
      ),
      floatingActionButtonTheme: const FloatingActionButtonThemeData(
        shape: CircleBorder(),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: c.surfaceAlt,
        contentTextStyle: GoogleFonts.inter(color: c.text),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(_radius14),
        ),
      ),
    );
  }

  static TextTheme _textTheme(TextTheme base, AppColors c) {
    final cairo = GoogleFonts.cairoTextTheme(base);
    final inter = GoogleFonts.interTextTheme(base);
    return inter
        .copyWith(
          displayLarge: cairo.displayLarge?.copyWith(fontWeight: FontWeight.w800, color: c.text),
          displayMedium: cairo.displayMedium?.copyWith(fontWeight: FontWeight.w800, color: c.text),
          displaySmall: cairo.displaySmall?.copyWith(fontWeight: FontWeight.w700, color: c.text),
          headlineLarge: cairo.headlineLarge?.copyWith(fontWeight: FontWeight.w800, color: c.text),
          headlineMedium: cairo.headlineMedium?.copyWith(fontWeight: FontWeight.w800, color: c.text),
          headlineSmall: cairo.headlineSmall?.copyWith(fontWeight: FontWeight.w700, color: c.text),
          titleLarge: cairo.titleLarge?.copyWith(fontWeight: FontWeight.w700, color: c.text),
          titleMedium: cairo.titleMedium?.copyWith(fontWeight: FontWeight.w600, color: c.text),
          titleSmall: cairo.titleSmall?.copyWith(fontWeight: FontWeight.w600, color: c.text),
        )
        .apply(bodyColor: c.text, displayColor: c.text)
        .copyWith(
          bodySmall: inter.bodySmall?.copyWith(color: c.textMuted),
          labelSmall: inter.labelSmall?.copyWith(color: c.textMuted),
        );
  }
}

/// Fonts that don't fit TextTheme's roles.
class AppText {
  AppText._();

  static TextStyle mono(
    BuildContext context, {
    double? fontSize,
    Color? color,
    FontWeight fontWeight = FontWeight.w500,
  }) {
    return GoogleFonts.ibmPlexMono(
      textStyle: Theme.of(context).textTheme.bodyMedium,
      fontSize: fontSize,
      color: color,
      fontWeight: fontWeight,
    );
  }
}
