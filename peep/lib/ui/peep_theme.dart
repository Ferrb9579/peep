import 'package:flutter/material.dart';

import '../models/appearance.dart';

/// Fixed colors. Everything that follows the brightness is in [PeepPalette].
abstract final class PeepColors {
  static const yellow = Color(0xffffd02f);
  static const ink = Color(0xff15161a);
  static const danger = Color(0xffd63a3a);

  // Calls are always dark, so video stands out.
  static const callBackground = Color(0xff0e0f12);
  static const callTile = Color(0xff1e2025);
  static const callControl = Color(0xff2b2d34);
  static const callMuted = Color(0xffb4b7c0);
  static const answer = Color(0xff1f8a4c);
}

/// The look the user chose for the current brightness, read through
/// `context.peep`.
class PeepPalette extends ThemeExtension<PeepPalette> {
  const PeepPalette._({
    required this.accent,
    required this.messageSize,
    required this.backdrop,
    required this.ink,
    required this.muted,
    required this.border,
    required this.surface,
    required this.well,
    required this.selected,
    required this.bubble,
    required this.onBubble,
    required this.read,
    required this.success,
    required this.warning,
    required this.danger,
  });

  factory PeepPalette.of(
    Brightness brightness, [
    Appearance appearance = const Appearance(),
  ]) {
    final accent = appearance.accent.color;
    if (brightness == Brightness.dark) {
      const surface = Color(0xff16171a);
      return PeepPalette._(
        accent: accent,
        messageSize: appearance.messageSize.points,
        backdrop: appearance.backdrop,
        ink: const Color(0xfff2f2f4),
        muted: const Color(0xffa5a8b2),
        border: const Color(0xff2d2f36),
        surface: surface,
        well: const Color(0xff24262b),
        selected: Color.lerp(surface, accent, .16)!,
        bubble: Color.lerp(surface, accent, .26)!,
        onBubble: Color.lerp(Colors.white, accent, .2)!,
        read: const Color(0xff86c8ff),
        success: const Color(0xff57cc8a),
        warning: const Color(0xfff2b95c),
        danger: const Color(0xffff8a8a),
      );
    }
    return PeepPalette._(
      accent: accent,
      messageSize: appearance.messageSize.points,
      backdrop: appearance.backdrop,
      ink: PeepColors.ink,
      muted: const Color(0xff5d606a),
      border: const Color(0xffe3e4e9),
      surface: Colors.white,
      well: const Color(0xfff1f2f5),
      selected: Color.lerp(Colors.white, accent, .34)!,
      bubble: Color.lerp(Colors.white, accent, .72)!,
      onBubble: PeepColors.ink,
      read: const Color(0xff0a4a9c),
      success: const Color(0xff1f8a4c),
      warning: const Color(0xff8d5500),
      danger: const Color(0xffc42b2b),
    );
  }

  /// Fills buttons and highlights. Text on it is always [PeepColors.ink].
  final Color accent;
  final double messageSize;
  final Backdrop backdrop;
  final Color ink;
  final Color muted;
  final Color border;
  final Color surface;

  /// Fills fields, received messages and the navigation rail.
  final Color well;
  final Color selected;
  final Color bubble;
  final Color onBubble;
  final Color read;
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
    return theme.extension<PeepPalette>() ?? PeepPalette.of(theme.brightness);
  }
}

ThemeData buildPeepTheme([
  Brightness brightness = Brightness.light,
  Appearance appearance = const Appearance(),
]) {
  final dark = brightness == Brightness.dark;
  final colors = PeepPalette.of(brightness, appearance);
  final raised = dark ? const Color(0xff1f2126) : Colors.white;
  final base = ThemeData(
    useMaterial3: true,
    // Desktops would otherwise shrink buttons but not text fields, so that
    // neither their sizes nor their centres match.
    visualDensity: VisualDensity.standard,
    materialTapTargetSize: MaterialTapTargetSize.padded,
    fontFamily: 'Figtree',
    colorScheme:
        ColorScheme.fromSeed(
          seedColor: colors.accent,
          brightness: brightness,
        ).copyWith(
          primary: colors.ink,
          onPrimary: colors.surface,
          surface: colors.surface,
          onSurface: colors.ink,
          onSurfaceVariant: colors.muted,
          surfaceContainerHighest: colors.well,
          outline: colors.border,
          outlineVariant: colors.border,
          error: colors.danger,
        ),
  );
  RoundedRectangleBorder rounded(double radius) =>
      RoundedRectangleBorder(borderRadius: BorderRadius.circular(radius));
  OutlineInputBorder field(Color color, [double width = 1]) =>
      OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: color, width: width),
      );
  TextStyle text(double size, FontWeight weight, double height) => TextStyle(
    fontFamily: 'Figtree',
    fontSize: size,
    fontWeight: weight,
    height: height,
    letterSpacing: 0,
    color: colors.ink,
  );
  return base.copyWith(
    extensions: [colors],
    scaffoldBackgroundColor: colors.surface,
    dividerColor: colors.border,
    dividerTheme: DividerThemeData(color: colors.border, space: 1),
    textTheme: base.textTheme
        .apply(bodyColor: colors.ink, displayColor: colors.ink)
        .copyWith(
          headlineLarge: text(28, FontWeight.w700, 1.2),
          headlineSmall: text(24, FontWeight.w700, 1.25),
          titleLarge: text(19, FontWeight.w700, 1.3),
          titleMedium: text(15, FontWeight.w600, 1.35),
          bodyLarge: text(15, FontWeight.w400, 1.4),
          bodyMedium: text(14, FontWeight.w400, 1.45),
          bodySmall: text(
            12.5,
            FontWeight.w400,
            1.4,
          ).copyWith(color: colors.muted),
        ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: colors.surface,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 16),
      border: field(colors.border),
      enabledBorder: field(colors.border),
      disabledBorder: field(colors.border),
      focusedBorder: field(colors.ink, 1.5),
      errorBorder: field(colors.danger),
      focusedErrorBorder: field(colors.danger, 1.5),
      labelStyle: TextStyle(color: colors.muted),
      hintStyle: TextStyle(color: colors.muted),
      prefixIconColor: colors.muted,
      suffixIconColor: colors.muted,
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: colors.accent,
        foregroundColor: PeepColors.ink,
        disabledBackgroundColor: colors.well,
        disabledForegroundColor: colors.muted,
        minimumSize: const Size(48, 48),
        shape: rounded(12),
        textStyle: text(15, FontWeight.w600, 1.2),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(48, 48),
        shape: rounded(12),
        side: BorderSide(color: colors.border),
        textStyle: text(15, FontWeight.w600, 1.2),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: colors.ink,
        shape: rounded(10),
        textStyle: text(14, FontWeight.w600, 1.2),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        foregroundColor: colors.ink,
        minimumSize: const Size(44, 44),
        iconSize: 22,
      ),
    ),
    chipTheme: base.chipTheme.copyWith(
      backgroundColor: colors.well,
      selectedColor: colors.accent,
      side: BorderSide.none,
      shape: const StadiumBorder(),
      showCheckmark: false,
      labelStyle: text(13, FontWeight.w600, 1.2),
      secondaryLabelStyle: text(
        13,
        FontWeight.w600,
        1.2,
      ).copyWith(color: PeepColors.ink),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: SegmentedButton.styleFrom(
        foregroundColor: colors.muted,
        selectedBackgroundColor: colors.selected,
        selectedForegroundColor: colors.ink,
        side: BorderSide(color: colors.border),
        shape: rounded(12),
        textStyle: text(14, FontWeight.w600, 1.2),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? PeepColors.ink
            : colors.muted,
      ),
      trackColor: WidgetStateProperty.resolveWith(
        (states) =>
            states.contains(WidgetState.selected) ? colors.accent : colors.well,
      ),
    ),
    sliderTheme: base.sliderTheme.copyWith(
      activeTrackColor: colors.accent,
      inactiveTrackColor: colors.well,
      thumbColor: colors.ink,
      trackHeight: 6,
      // One division per unit would otherwise paint thousands of ticks.
      tickMarkShape: SliderTickMarkShape.noTickMark,
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: dark ? colors.accent : colors.ink,
      linearTrackColor: colors.well,
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: raised,
      surfaceTintColor: Colors.transparent,
      shape: rounded(14),
      textStyle: text(14, FontWeight.w500, 1.3),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: raised,
      surfaceTintColor: Colors.transparent,
      shape: rounded(20),
      titleTextStyle: text(19, FontWeight.w700, 1.3),
      // Long texts wrap instead of stretching the dialog across a window.
      constraints: const BoxConstraints(minWidth: 280, maxWidth: 440),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: raised,
      surfaceTintColor: Colors.transparent,
      showDragHandle: true,
      dragHandleColor: colors.border,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
    ),
    listTileTheme: ListTileThemeData(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
      iconColor: colors.muted,
      shape: rounded(12),
      titleTextStyle: text(15, FontWeight.w500, 1.35),
      subtitleTextStyle: text(
        13,
        FontWeight.w400,
        1.4,
      ).copyWith(color: colors.muted),
      leadingAndTrailingTextStyle: text(
        14,
        FontWeight.w400,
        1.4,
      ).copyWith(color: colors.muted),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: colors.surface,
      surfaceTintColor: Colors.transparent,
      indicatorColor: colors.accent,
      height: 68,
      iconTheme: WidgetStateProperty.resolveWith(
        (states) => IconThemeData(
          size: 22,
          color: states.contains(WidgetState.selected)
              ? PeepColors.ink
              : colors.muted,
        ),
      ),
      labelTextStyle: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? text(12, FontWeight.w600, 1.2)
            : text(12, FontWeight.w500, 1.2).copyWith(color: colors.muted),
      ),
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: colors.ink,
        borderRadius: BorderRadius.circular(8),
      ),
      textStyle: text(12, FontWeight.w500, 1.3).copyWith(color: colors.surface),
      waitDuration: const Duration(milliseconds: 400),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: dark ? const Color(0xff33363e) : PeepColors.ink,
      contentTextStyle: text(
        14,
        FontWeight.w500,
        1.4,
      ).copyWith(color: Colors.white),
      shape: rounded(12),
    ),
  );
}

const _personColors = [
  Color(0xffff9d8a),
  Color(0xff8cc8ff),
  Color(0xff8fddb0),
  Color(0xffc3b1ff),
  Color(0xffffa9d0),
  Color(0xff7edbe0),
  Color(0xffffb870),
];

/// The color that stands for one person or group everywhere.
Color personColor(String name) {
  final sum = name.toLowerCase().runes.fold(
    0,
    (sum, rune) => sum * 31 % 9973 + rune,
  );
  return _personColors[sum % _personColors.length];
}

/// [personColor] adjusted to be readable as text.
Color personTextColor(BuildContext context, String name) =>
    Theme.of(context).brightness == Brightness.dark
    ? personColor(name)
    : Color.lerp(personColor(name), Colors.black, .6)!;

class PeepAvatar extends StatelessWidget {
  const PeepAvatar({
    super.key,
    required this.label,
    this.group = false,
    this.radius = 22,
  });

  final String label;
  final bool group;
  final double radius;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: Container(
      width: radius * 2,
      height: radius * 2,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: personColor(label),
        borderRadius: BorderRadius.circular(group ? radius * .6 : radius),
      ),
      child: Text(
        label.isEmpty ? '?' : label.characters.first.toUpperCase(),
        textScaler: TextScaler.noScaling,
        style: TextStyle(
          color: PeepColors.ink,
          fontSize: radius * .86,
          height: 1,
          fontWeight: FontWeight.w700,
        ),
      ),
    ),
  );
}

/// Peep's character: a round head looking over an edge.
class PeepMark extends StatelessWidget {
  const PeepMark({super.key, this.width = 72, this.eyesClosed = false});

  final double width;
  final bool eyesClosed;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
    tween: Tween(end: eyesClosed ? 0 : 1),
    duration: MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 180),
    builder: (_, open, _) => CustomPaint(
      size: Size(width, width * .56),
      painter: _PeepMarkPainter(open),
    ),
  );
}

class _PeepMarkPainter extends CustomPainter {
  const _PeepMarkPainter(this.open);

  /// 1 with eyes open, 0 with eyes shut.
  final double open;

  @override
  void paint(Canvas canvas, Size size) {
    final width = size.width;
    canvas
      ..save()
      ..clipRect(Offset.zero & size)
      ..drawCircle(
        Offset(width / 2, width / 2),
        width / 2,
        Paint()..color = PeepColors.yellow,
      );
    final ink = Paint()..color = PeepColors.ink;
    for (final side in [-1, 1]) {
      final center = Offset(width * (.5 + side * .15), width * .32);
      canvas.drawOval(
        Rect.fromCenter(
          center: center,
          width: width * .13,
          height: width * (.03 + .16 * open),
        ),
        ink,
      );
      if (open > .6) {
        canvas.drawCircle(
          center + Offset(width * .02, -width * .04),
          width * .024,
          Paint()..color = Colors.white,
        );
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_PeepMarkPainter old) => old.open != open;
}

/// The character looking over a line, with a short explanation below.
class PeepEmpty extends StatelessWidget {
  const PeepEmpty({
    super.key,
    required this.title,
    required this.message,
    this.action,
  });

  final String title;
  final String message;
  final Widget? action;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const PeepMark(),
          Container(width: 132, height: 2, color: context.peep.ink),
          const SizedBox(height: 20),
          Text(
            title,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 6),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 300),
            child: Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(color: context.peep.muted),
            ),
          ),
          if (action != null) ...[const SizedBox(height: 18), action!],
        ],
      ),
    ),
  );
}
