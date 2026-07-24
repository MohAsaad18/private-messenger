import 'package:flutter/material.dart';

/// Brand palette from design/amaan-design-system.html — the tokens that
/// don't map onto Material's ColorScheme roles (maroon badges, the gold
/// status ring, the online dot, the lattice tint) live here as a
/// [ThemeExtension] so screens can read them via
/// `Theme.of(context).extension<AppColors>()!`.
@immutable
class AppColors extends ThemeExtension<AppColors> {
  const AppColors({
    required this.background,
    required this.surface,
    required this.surfaceAlt,
    required this.primary,
    required this.gold,
    required this.maroon,
    required this.text,
    required this.textMuted,
    required this.divider,
    required this.online,
  });

  final Color background;
  final Color surface;
  final Color surfaceAlt;
  final Color primary;
  final Color gold;
  final Color maroon;
  final Color text;
  final Color textMuted;
  final Color divider;
  final Color online;

  static const light = AppColors(
    background: Color(0xFFF6EFE0),
    surface: Color(0xFFFFFFFF),
    surfaceAlt: Color(0xFFEEE3CB),
    primary: Color(0xFF0E4B45),
    gold: Color(0xFFB8892F),
    maroon: Color(0xFF7A2E2E),
    text: Color(0xFF1B2422),
    textMuted: Color(0xFF6E6A5C),
    divider: Color(0xFFE4DCC4),
    online: Color(0xFF3FA796),
  );

  static const dark = AppColors(
    background: Color(0xFF0A1512),
    surface: Color(0xFF10201C),
    surfaceAlt: Color(0xFF152722),
    primary: Color(0xFF2A8677),
    gold: Color(0xFFD4AF37),
    maroon: Color(0xFFB25A4E),
    text: Color(0xFFEDE6D3),
    textMuted: Color(0xFF93998E),
    divider: Color(0xFF1D2F29),
    online: Color(0xFF4FD3B8),
  );

  @override
  AppColors copyWith({
    Color? background,
    Color? surface,
    Color? surfaceAlt,
    Color? primary,
    Color? gold,
    Color? maroon,
    Color? text,
    Color? textMuted,
    Color? divider,
    Color? online,
  }) {
    return AppColors(
      background: background ?? this.background,
      surface: surface ?? this.surface,
      surfaceAlt: surfaceAlt ?? this.surfaceAlt,
      primary: primary ?? this.primary,
      gold: gold ?? this.gold,
      maroon: maroon ?? this.maroon,
      text: text ?? this.text,
      textMuted: textMuted ?? this.textMuted,
      divider: divider ?? this.divider,
      online: online ?? this.online,
    );
  }

  @override
  AppColors lerp(ThemeExtension<AppColors>? other, double t) {
    if (other is! AppColors) return this;
    return AppColors(
      background: Color.lerp(background, other.background, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      surfaceAlt: Color.lerp(surfaceAlt, other.surfaceAlt, t)!,
      primary: Color.lerp(primary, other.primary, t)!,
      gold: Color.lerp(gold, other.gold, t)!,
      maroon: Color.lerp(maroon, other.maroon, t)!,
      text: Color.lerp(text, other.text, t)!,
      textMuted: Color.lerp(textMuted, other.textMuted, t)!,
      divider: Color.lerp(divider, other.divider, t)!,
      online: Color.lerp(online, other.online, t)!,
    );
  }
}

/// Convenience accessor: `context.colors.gold` instead of the extension
/// boilerplate at every call site.
extension AppColorsX on BuildContext {
  AppColors get colors => Theme.of(this).extension<AppColors>()!;
}
