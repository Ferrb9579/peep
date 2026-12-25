import 'package:flutter/material.dart';

/// Brand colors that look the same in light and dark mode.
abstract final class PeepColors {
  static const primary = Color(0xff087f73);
  static const navy = Color(0xff142d34);
  static const mint = Color(0xffb8ecce);
  static const danger = Color(0xffba3e43);
}

/// Colors that follow the current brightness, read through `context.peep`.
class PeepPalette extends ThemeExtension<PeepPalette> {
  const PeepPalette({
    required this.accent,
    required this.primarySoft,
    required this.ink,
    required this.muted,
    required this.subtle,
    required this.border,
    required this.canvas,
    required this.surface,
    required this.sidebar,
    required this.success,
    required this.warning,
    required this.danger,
  });

  static const light = PeepPalette(
    accent: PeepColors.primary,
    primarySoft: Color(0xffe5f4ef),
    ink: Color(0xff182c34),
    muted: Color(0xff5f7076),
    subtle: Color(0xff6f7e83),
    border: Color(0xffe2e8e5),
    canvas: Color(0xfff6f8f5),
    surface: Colors.white,
    sidebar: PeepColors.navy,
    success: Color(0xff087f73),
    warning: Color(0xff8a5715),
    danger: PeepColors.danger,
  );

  static const dark = PeepPalette(
    accent: Color(0xff6fd6c5),
    primarySoft: Color(0xff1d4a48),
    ink: Color(0xffe6efed),
    muted: Color(0xff9db1b4),
    subtle: Color(0xff8a9fa3),
    border: Color(0xff28424a),
    canvas: Color(0xff0e1f25),
    surface: Color(0xff172c33),
    sidebar: Color(0xff0a181d),
    success: Color(0xff6fd6c5),
    warning: Color(0xfff0bd74),
    danger: Color(0xffff9a9d),
  );

  /// Accent for text, icons and outlines. Filled shapes with white content
  /// use [PeepColors.primary] in both modes.
  final Color accent;
  final Color primarySoft;
  final Color ink;
  final Color muted;
  final Color subtle;
  final Color border;
  final Color canvas;
  final Color surface;
  final Color sidebar;
  final Color success;
  final Color warning;
  final Color danger;

  @override
  PeepPalette copyWith() => this;

  @override
  PeepPalette lerp(PeepPalette? other, double t) =>
      other == null || t < .5 ? this : other;
}

extension PeepPaletteContext on BuildContext {
  PeepPalette get peep {
    final theme = Theme.of(this);
    return theme.extension<PeepPalette>() ??
        (theme.brightness == Brightness.dark
            ? PeepPalette.dark
            : PeepPalette.light);
  }
}

ThemeData buildPeepTheme([Brightness brightness = Brightness.light]) {
  final colors = brightness == Brightness.dark
      ? PeepPalette.dark
      : PeepPalette.light;
  final base = ThemeData(
    useMaterial3: true,
    colorScheme: ColorScheme.fromSeed(
      seedColor: PeepColors.primary,
      brightness: brightness,
      primary: colors.accent,
      onPrimary: brightness == Brightness.dark ? PeepColors.navy : Colors.white,
      surface: colors.surface,
      onSurface: colors.ink,
      error: colors.danger,
    ),
  );
  final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(16));
  return base.copyWith(
    extensions: [colors],
    scaffoldBackgroundColor: colors.canvas,
    dividerColor: colors.border,
    textTheme: base.textTheme
        .apply(bodyColor: colors.ink, displayColor: colors.ink)
        .copyWith(
          headlineLarge: TextStyle(
            fontSize: 38,
            height: 1.15,
            fontWeight: FontWeight.w800,
            letterSpacing: -1.4,
            color: colors.ink,
          ),
          headlineSmall: TextStyle(
            fontSize: 28,
            height: 1.2,
            fontWeight: FontWeight.w700,
            letterSpacing: -.8,
            color: colors.ink,
          ),
          titleLarge: TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.w700,
            letterSpacing: -.3,
            color: colors.ink,
          ),
          bodyMedium: TextStyle(fontSize: 14, height: 1.5, color: colors.ink),
          bodySmall: TextStyle(fontSize: 12, height: 1.4, color: colors.muted),
        ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: colors.canvas,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(color: colors.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(color: colors.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(color: colors.accent, width: 1.5),
      ),
      labelStyle: TextStyle(color: colors.muted),
      hintStyle: TextStyle(color: colors.subtle),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(48, 52),
        shape: shape,
        textStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(48, 48),
        shape: shape,
        side: BorderSide(color: colors.border),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        minimumSize: const Size(48, 48),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: colors.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: colors.surface,
      showDragHandle: true,
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: colors.surface,
      indicatorColor: colors.primarySoft,
      height: 76,
      labelTextStyle: WidgetStateProperty.resolveWith(
        (states) => TextStyle(
          fontSize: 12,
          fontWeight: states.contains(WidgetState.selected)
              ? FontWeight.w700
              : FontWeight.w500,
          color: states.contains(WidgetState.selected)
              ? colors.accent
              : colors.muted,
        ),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: PeepColors.navy,
      shape: shape,
    ),
  );
}

class PeepBrand extends StatelessWidget {
  const PeepBrand({super.key, this.light = false});
  final bool light;
  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(
        width: 38,
        height: 38,
        decoration: BoxDecoration(
          color: light ? PeepColors.mint : PeepColors.primary,
          borderRadius: BorderRadius.circular(13),
        ),
        child: Icon(
          Icons.forum_rounded,
          size: 21,
          color: light ? PeepColors.navy : Colors.white,
        ),
      ),
      const SizedBox(width: 10),
      Text(
        'peep',
        style: TextStyle(
          fontSize: 27,
          fontWeight: FontWeight.w800,
          letterSpacing: -1.2,
          color: light ? Colors.white : context.peep.ink,
        ),
      ),
    ],
  );
}

class PeepAvatar extends StatelessWidget {
  const PeepAvatar({
    super.key,
    required this.label,
    this.group = false,
    this.radius = 25,
  });
  final String label;
  final bool group;
  final double radius;
  @override
  Widget build(BuildContext context) {
    const palettes = [
      (Color(0xffe2eee6), Color(0xff357157)),
      (Color(0xffeee7dc), Color(0xff8f6741)),
      (Color(0xffe6e9f4), Color(0xff596696)),
      (Color(0xfff3e3e5), Color(0xffa16370)),
    ];
    final hash = label.runes.fold<int>(0, (sum, rune) => sum + rune);
    final (background, foreground) = group
        ? (context.peep.primarySoft, context.peep.accent)
        : palettes[hash % palettes.length];
    return CircleAvatar(
      radius: radius,
      backgroundColor: background,
      foregroundColor: foreground,
      child: group
          ? const Icon(Icons.groups_outlined)
          : Text(
              label.isEmpty ? '?' : label.characters.first.toUpperCase(),
              style: TextStyle(
                fontSize: radius * .72,
                fontWeight: FontWeight.w700,
              ),
            ),
    );
  }
}
