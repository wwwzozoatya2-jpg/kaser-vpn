import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:hiddify/core/theme/app_theme_mode.dart';
import 'package:hiddify/core/theme/theme_extensions.dart';

/// Kaser: one identity, everywhere.
///
/// The app's own palette replaces Material You's: the dynamic colour the system hands out was
/// warm brown and maroon, which fought the starfield and the neon power button. These are the
/// only colours the app draws its surfaces with, so every screen, dialog and switch agrees.
///
/// Deep navy behind everything, a lighter navy for cards, cyan for what the user touches and
/// emerald for what is good (connected, download, safety). Text is near-white, muted text is
/// slate.
abstract final class KaserPalette {
  static const background = Color(0xFF0B1120);
  static const surface = Color(0xFF0F172A);
  static const surfaceHigh = Color(0xFF16203A);
  static const text = Color(0xFFF8FAFC);
  static const muted = Color(0xFF94A3B8);
  static const cyan = Color(0xFF38BDF8);
  static const emerald = Color(0xFF10B981);

  /// The hairline every card and pill carries: cyan, barely there.
  static const hairline = Color(0x3338BDF8);

  /// The home screen's cards float over the starfield: 80% navy lets it through.
  static const glass = Color(0xCC0F172A);

  /// A light theme that keeps the same accents, for the user who picks light in settings.
  static const lightBackground = Color(0xFFF1F5F9);
  static const lightSurface = Color(0xFFFFFFFF);
  static const lightText = Color(0xFF0F172A);
  static const lightMuted = Color(0xFF475569);
}

class AppTheme {
  AppTheme(this.mode, this.fontFamily);
  final AppThemeMode mode;
  final String fontFamily;

  /// Cyan on navy: what the user taps, and what shows something is on.
  static const ColorScheme darkScheme = ColorScheme(
    brightness: Brightness.dark,
    primary: KaserPalette.cyan,
    onPrimary: KaserPalette.background,
    primaryContainer: KaserPalette.surfaceHigh,
    onPrimaryContainer: KaserPalette.cyan,
    secondary: KaserPalette.emerald,
    onSecondary: KaserPalette.background,
    secondaryContainer: Color(0x1F10B981),
    onSecondaryContainer: KaserPalette.emerald,
    tertiary: KaserPalette.emerald,
    onTertiary: KaserPalette.background,
    error: Color(0xFFF87171),
    onError: KaserPalette.background,
    surface: KaserPalette.surface,
    onSurface: KaserPalette.text,
    onSurfaceVariant: KaserPalette.muted,
    surfaceContainerLowest: KaserPalette.background,
    surfaceContainerLow: Color(0xFF0D1526),
    surfaceContainer: KaserPalette.surface,
    surfaceContainerHigh: KaserPalette.surface,
    surfaceContainerHighest: KaserPalette.surfaceHigh,
    outline: Color(0x4D38BDF8),
    outlineVariant: KaserPalette.hairline,
    shadow: Colors.black,
    scrim: Colors.black,
    inverseSurface: KaserPalette.text,
    onInverseSurface: KaserPalette.background,
    inversePrimary: Color(0xFF0284C7),
  );

  /// The same accents on a cool, near-white base: light mode stays usable instead of turning
  /// into the navy theme with white text.
  static const ColorScheme lightScheme = ColorScheme(
    brightness: Brightness.light,
    primary: Color(0xFF0284C7),
    onPrimary: Colors.white,
    primaryContainer: Color(0xFFE0F2FE),
    onPrimaryContainer: Color(0xFF075985),
    secondary: Color(0xFF059669),
    onSecondary: Colors.white,
    secondaryContainer: Color(0xFFD1FAE5),
    onSecondaryContainer: Color(0xFF065F46),
    tertiary: Color(0xFF059669),
    onTertiary: Colors.white,
    error: Color(0xFFDC2626),
    onError: Colors.white,
    surface: KaserPalette.lightSurface,
    onSurface: KaserPalette.lightText,
    onSurfaceVariant: KaserPalette.lightMuted,
    surfaceContainerLowest: Colors.white,
    surfaceContainerLow: Color(0xFFF8FAFC),
    surfaceContainer: KaserPalette.lightBackground,
    surfaceContainerHigh: Color(0xFFE2E8F0),
    surfaceContainerHighest: Color(0xFFCBD5E1),
    outline: Color(0x330284C7),
    outlineVariant: Color(0x1A0284C7),
    shadow: Colors.black,
    scrim: Colors.black,
    inverseSurface: KaserPalette.lightText,
    onInverseSurface: Colors.white,
    inversePrimary: KaserPalette.cyan,
  );

  ThemeData lightTheme() => _base(lightScheme, KaserPalette.lightBackground, ConnectionButtonTheme.light);

  ThemeData darkTheme() {
    final scheme = darkScheme;
    final background = mode.trueBlack ? Colors.black : KaserPalette.background;
    return _base(scheme, background, ConnectionButtonTheme.dark);
  }

  ThemeData _base(ColorScheme scheme, Color background, ConnectionButtonTheme buttonTheme) {
    final dark = scheme.brightness == Brightness.dark;
    final radius = BorderRadius.circular(16);
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      fontFamily: fontFamily,
      scaffoldBackgroundColor: background,
      canvasColor: background,
      dividerColor: scheme.outlineVariant,
      splashFactory: InkSparkle.splashFactory,
      appBarTheme: AppBarTheme(
        backgroundColor: background,
        surfaceTintColor: Colors.transparent,
        foregroundColor: scheme.onSurface,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
      ),
      cardTheme: CardThemeData(
        color: dark ? KaserPalette.surface : scheme.surface,
        surfaceTintColor: Colors.transparent,
        shadowColor: Colors.black.withValues(alpha: dark ? .35 : .08),
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: radius,
          side: BorderSide(color: scheme.outlineVariant, width: 1),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: dark ? KaserPalette.surface : scheme.surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: radius,
          side: BorderSide(color: scheme.outlineVariant),
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: dark ? KaserPalette.surface : scheme.surface,
        surfaceTintColor: Colors.transparent,
        modalBackgroundColor: dark ? KaserPalette.surface : scheme.surface,
        shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: background,
        surfaceTintColor: Colors.transparent,
        indicatorColor: scheme.primary.withValues(alpha: .20),
        elevation: 0,
        height: 64,
        labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
        iconTheme: WidgetStateProperty.resolveWith(
          (states) => IconThemeData(
            size: 24,
            color: states.contains(WidgetState.selected) ? scheme.onSurface : scheme.onSurfaceVariant,
          ),
        ),
        labelTextStyle: WidgetStateProperty.resolveWith(
          (states) => TextStyle(
            fontSize: 12,
            fontWeight: states.contains(WidgetState.selected) ? FontWeight.w600 : FontWeight.w400,
            color: states.contains(WidgetState.selected) ? scheme.onSurface : scheme.onSurfaceVariant,
          ),
        ),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected) ? scheme.primary : scheme.onSurfaceVariant,
        ),
        trackColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? scheme.primary.withValues(alpha: .35)
              : scheme.onSurfaceVariant.withValues(alpha: .20),
        ),
        trackOutlineColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected) ? scheme.primary : scheme.outlineVariant,
        ),
      ),
      sliderTheme: SliderThemeData(
        activeTrackColor: scheme.primary,
        thumbColor: scheme.primary,
        inactiveTrackColor: scheme.primary.withValues(alpha: .18),
      ),
      listTileTheme: ListTileThemeData(iconColor: scheme.onSurfaceVariant),
      dividerTheme: DividerThemeData(color: scheme.outlineVariant, thickness: 1, space: 1),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: dark ? KaserPalette.surfaceHigh : scheme.inverseSurface,
        contentTextStyle: TextStyle(color: dark ? scheme.onSurface : scheme.onInverseSurface),
        behavior: SnackBarBehavior.floating,
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: dark ? KaserPalette.surface : scheme.surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: radius,
          side: BorderSide(color: scheme.outlineVariant),
        ),
      ),
      textButtonTheme: TextButtonThemeData(style: TextButton.styleFrom(foregroundColor: scheme.primary)),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(backgroundColor: scheme.primary, foregroundColor: scheme.onPrimary),
      ),
      floatingActionButtonTheme: FloatingActionButtonThemeData(
        backgroundColor: scheme.primary,
        foregroundColor: scheme.onPrimary,
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(color: scheme.primary),
      extensions: <ThemeExtension<dynamic>>{buttonTheme},
    );
  }

  CupertinoThemeData cupertinoThemeData(bool sysDark) {
    final bool isDark = switch (mode) {
      AppThemeMode.system => sysDark,
      AppThemeMode.light => false,
      AppThemeMode.dark => true,
      AppThemeMode.black => true,
    };
    final def = CupertinoThemeData(brightness: isDark ? Brightness.dark : Brightness.light);

    final defaultMaterialTheme = isDark ? darkTheme() : lightTheme();
    return MaterialBasedCupertinoThemeData(
      materialTheme: defaultMaterialTheme.copyWith(
        cupertinoOverrideTheme: def.copyWith(
          textTheme: CupertinoTextThemeData(
            textStyle: def.textTheme.textStyle.copyWith(fontFamily: fontFamily),
            actionTextStyle: def.textTheme.actionTextStyle.copyWith(fontFamily: fontFamily),
            navActionTextStyle: def.textTheme.navActionTextStyle.copyWith(fontFamily: fontFamily),
            navTitleTextStyle: def.textTheme.navTitleTextStyle.copyWith(fontFamily: fontFamily),
            navLargeTitleTextStyle: def.textTheme.navLargeTitleTextStyle.copyWith(fontFamily: fontFamily),
            pickerTextStyle: def.textTheme.pickerTextStyle.copyWith(fontFamily: fontFamily),
            dateTimePickerTextStyle: def.textTheme.dateTimePickerTextStyle.copyWith(fontFamily: fontFamily),
            tabLabelTextStyle: def.textTheme.tabLabelTextStyle.copyWith(fontFamily: fontFamily),
          ).copyWith(),
          barBackgroundColor: def.barBackgroundColor,
          scaffoldBackgroundColor: def.scaffoldBackgroundColor,
        ),
      ),
    );
  }
}
