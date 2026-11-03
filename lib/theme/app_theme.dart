import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/app_fonts.dart';

/// Material 3 color scheme and component themes shared by the light and dark
/// app themes, so both modes get the same tonal surface hierarchy and shapes.

/// Builds the tonal scheme for [seedColor].
///
/// [usePureBackground] only replaces the base surface with white or black;
/// the container tones stay seed-tinted so panes, cards and bubbles still
/// separate from the background.
ColorScheme buildAppColorScheme({
  required Color seedColor,
  required Brightness brightness,
  required bool usePureBackground,
}) {
  final colorScheme = ColorScheme.fromSeed(
    seedColor: seedColor,
    brightness: brightness,
  );
  if (!usePureBackground) {
    return colorScheme;
  }

  return switch (brightness) {
    Brightness.light => colorScheme.copyWith(
      surface: Colors.white,
      surfaceBright: Colors.white,
      surfaceContainerLowest: Colors.white,
    ),
    Brightness.dark => colorScheme.copyWith(
      surface: Colors.black,
      surfaceDim: Colors.black,
      surfaceContainerLowest: Colors.black,
    ),
  };
}

/// Presence indicator colors. Green and amber are the conventional "online"
/// and "idle" signals across chat apps, which no [ColorScheme] role carries.
@immutable
class PresenceColors extends ThemeExtension<PresenceColors> {
  const PresenceColors({required this.online, required this.idle});

  static const light = PresenceColors(
    online: Color(0xFF2E9D4A),
    idle: Color(0xFFE09B00),
  );
  static const dark = PresenceColors(
    online: Color(0xFF5BD27A),
    idle: Color(0xFFFFC23D),
  );

  final Color online;
  final Color idle;

  static PresenceColors of(BuildContext context) {
    final theme = Theme.of(context);
    return theme.extension<PresenceColors>() ??
        switch (theme.brightness) {
          Brightness.light => light,
          Brightness.dark => dark,
        };
  }

  @override
  PresenceColors copyWith({Color? online, Color? idle}) {
    return PresenceColors(
      online: online ?? this.online,
      idle: idle ?? this.idle,
    );
  }

  @override
  PresenceColors lerp(PresenceColors? other, double t) {
    if (other == null) {
      return this;
    }
    return PresenceColors(
      online: Color.lerp(online, other.online, t)!,
      idle: Color.lerp(idle, other.idle, t)!,
    );
  }
}

ThemeData buildAppTheme({required ColorScheme colorScheme, AppFonts? fonts}) {
  final appFonts = fonts ?? AppFonts.platformDefault();
  const fieldRadius = BorderRadius.all(Radius.circular(12));

  return ThemeData(
    colorScheme: colorScheme,
    extensions: [
      switch (colorScheme.brightness) {
        Brightness.light => PresenceColors.light,
        Brightness.dark => PresenceColors.dark,
      },
      appFonts,
    ],
    fontFamily: appFonts.text,
    fontFamilyFallback: appFonts.fontFamilyFallback,
    scaffoldBackgroundColor: colorScheme.surface,
    canvasColor: colorScheme.surface,
    // Desktop defaults to compact density, which shrinks buttons and fields
    // below the Material 3 sizes and makes the UI feel cramped.
    visualDensity: VisualDensity.standard,
    appBarTheme: AppBarTheme(
      backgroundColor: colorScheme.surface,
      foregroundColor: colorScheme.onSurface,
      centerTitle: false,
    ),
    cardTheme: CardThemeData(
      elevation: 0,
      color: colorScheme.surfaceContainerLow,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(20)),
      ),
    ),
    dividerTheme: DividerThemeData(color: colorScheme.outlineVariant),
    inputDecorationTheme: const InputDecorationTheme(
      border: OutlineInputBorder(borderRadius: fieldRadius),
    ),
    searchBarTheme: SearchBarThemeData(
      elevation: const WidgetStatePropertyAll(0),
      backgroundColor: WidgetStatePropertyAll(
        colorScheme.surfaceContainerHighest,
      ),
    ),
    popupMenuTheme: const PopupMenuThemeData(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(12)),
      ),
    ),
    menuTheme: const MenuThemeData(
      style: MenuStyle(
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(12)),
          ),
        ),
      ),
    ),
    snackBarTheme: const SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(12)),
      ),
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: colorScheme.inverseSurface,
        borderRadius: const BorderRadius.all(Radius.circular(8)),
      ),
      // A theme text style replaces the tooltip's default one, which would
      // otherwise carry the theme's fonts, e.g. the emoji fallback on Linux.
      textStyle: TextStyle(
        color: colorScheme.onInverseSurface,
        fontFamily: appFonts.text,
        fontFamilyFallback: appFonts.fontFamilyFallback,
      ),
    ),
  );
}
