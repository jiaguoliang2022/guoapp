import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_skin.dart';
import 'motion.dart';

abstract final class AppTheme {
  static List<String> get cjkFontFallback {
    if (Platform.isWindows) {
      return const ['Microsoft YaHei'];
    }
    if (Platform.isIOS || Platform.isMacOS) {
      return const ['PingFang SC', 'Hiragino Sans GB'];
    }
    if (Platform.isLinux) {
      return const [
        'Noto Sans CJK SC',
        'Source Han Sans SC',
        'WenQuanYi Micro Hei',
      ];
    }
    return const ['Noto Sans CJK SC', 'Noto Sans SC'];
  }

  static ThemeMode mode(String preference) => switch (preference) {
    'light' => ThemeMode.light,
    'dark' => ThemeMode.dark,
    _ => ThemeMode.system,
  };

  static SystemUiOverlayStyle systemBars(Brightness brightness) {
    final icons = brightness == Brightness.dark
        ? Brightness.light
        : Brightness.dark;
    return SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: icons,
      statusBarBrightness: brightness,
      systemStatusBarContrastEnforced: false,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarDividerColor: Colors.transparent,
      systemNavigationBarIconBrightness: icons,
      systemNavigationBarContrastEnforced: false,
    );
  }

  static ThemeData build(
    Color seed,
    Brightness brightness, {
    required bool television,
    bool pureBlack = false,
  }) {
    final white = seed == Colors.white;
    final seeded = ColorScheme.fromSeed(
      seedColor: seed,
      brightness: brightness,
      dynamicSchemeVariant: white || seed == Colors.black
          ? DynamicSchemeVariant.monochrome
          : DynamicSchemeVariant.tonalSpot,
    );
    // 预设色板是唯一的中性色来源：背景、卡片、文字全部由种子色派生，
    // 「纯黑深色模式」例外，只在用户主动打开时压成纯黑。
    final skin = AppSkin.fromScheme(
      seeded,
      pureBlack: pureBlack && brightness == Brightness.dark,
    );
    final scheme = seeded.copyWith(
      surface: skin.background,
      surfaceDim: skin.backgroundDeep,
      surfaceBright: skin.cardStrong,
      surfaceContainerLowest: skin.backgroundDeep,
      surfaceContainerLow: skin.card,
      surfaceContainer: skin.card,
      surfaceContainerHigh: skin.cardStrong,
      surfaceContainerHighest: skin.cardStrong,
      onSurface: skin.primaryText,
      onSurfaceVariant: skin.secondaryText,
      outline: skin.tertiaryText,
      outlineVariant: skin.divider,
      secondaryContainer: skin.chipFill,
      onSecondaryContainer: skin.chipText,
      surfaceTint: Colors.transparent,
    );

    final radius = BorderRadius.circular(AppSkin.radiusCard);
    final theme = ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      fontFamilyFallback: cjkFontFallback,
      scaffoldBackgroundColor: skin.background,
      canvasColor: skin.background,
      pageTransitionsTheme: pageTransitions(television: television),
      splashFactory: InkSparkle.splashFactory,
      extensions: <ThemeExtension<dynamic>>[AppSkinTokens(skin)],
      appBarTheme: AppBarTheme(
        backgroundColor: skin.background,
        foregroundColor: skin.primaryText,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        centerTitle: false,
        systemOverlayStyle: systemBars(brightness),
      ),
      dividerTheme: DividerThemeData(
        color: skin.divider,
        space: 1,
        thickness: 1,
      ),
      cardTheme: CardThemeData(
        color: skin.card,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: radius,
          side: BorderSide(color: skin.border),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: skin.cardStrong,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppSkin.radiusSheet),
        ),
        titleTextStyle: TextStyle(
          fontSize: 22,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.4,
          color: skin.primaryText,
        ),
        contentTextStyle: TextStyle(
          fontSize: 15,
          height: 1.55,
          color: skin.secondaryText,
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: skin.cardStrong,
        modalBackgroundColor: skin.cardStrong,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        showDragHandle: false,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: Radius.circular(AppSkin.radiusSheet),
          ),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: skin.cardStrong,
        contentTextStyle: TextStyle(fontSize: 14, color: skin.primaryText),
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppSkin.radiusControl),
        ),
        behavior: SnackBarBehavior.floating,
      ),
      sliderTheme: SliderThemeData(
        trackHeight: 4,
        activeTrackColor: scheme.primary,
        inactiveTrackColor: skin.primaryText.withValues(alpha: 0.16),
        thumbColor: Colors.white,
        overlayColor: Colors.transparent,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 10),
        overlayShape: SliderComponentShape.noOverlay,
        trackShape: const RoundedRectSliderTrackShape(),
        showValueIndicator: ShowValueIndicator.never,
      ),
      switchTheme: SwitchThemeData(
        thumbColor: const WidgetStatePropertyAll(Colors.white),
        trackColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? skin.switchOn
              : skin.chipFill,
        ),
        trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
      ),
      iconTheme: IconThemeData(color: skin.primaryText, size: 22),
      listTileTheme: ListTileThemeData(
        iconColor: skin.secondaryText,
        textColor: skin.primaryText,
      ),
    );

    final titled = theme.copyWith(
      textTheme: _typography(theme.textTheme, skin),
      appBarTheme: theme.appBarTheme.copyWith(
        titleTextStyle: TextStyle(
          fontSize: 20,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.5,
          color: skin.primaryText,
        ),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: Colors.transparent,
        elevation: 0,
        indicatorColor: Colors.transparent,
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return TextStyle(
            fontSize: 13,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            color: selected ? skin.primaryText : skin.tertiaryText,
          );
        }),
      ),
    );
    return television ? _television(titled) : titled;
  }

  /// 排版纪律：靠字重和字距分层次，不靠字号突变。
  static TextTheme _typography(TextTheme base, AppSkin skin) {
    return base.copyWith(
      displayLarge: base.displayLarge?.copyWith(
        fontWeight: FontWeight.w700,
        letterSpacing: -1.2,
      ),
      displayMedium: base.displayMedium?.copyWith(
        fontWeight: FontWeight.w700,
        letterSpacing: -1.0,
      ),
      headlineLarge: base.headlineLarge?.copyWith(
        fontWeight: FontWeight.w700,
        letterSpacing: -0.8,
      ),
      headlineMedium: base.headlineMedium?.copyWith(
        fontWeight: FontWeight.w700,
        letterSpacing: -0.6,
      ),
      titleLarge: base.titleLarge?.copyWith(
        fontWeight: FontWeight.w700,
        letterSpacing: -0.6,
      ),
      titleMedium: base.titleMedium?.copyWith(
        fontWeight: FontWeight.w600,
        letterSpacing: -0.4,
      ),
      titleSmall: base.titleSmall?.copyWith(fontWeight: FontWeight.w600),
      bodyLarge: base.bodyLarge?.copyWith(height: 1.55),
      bodyMedium: base.bodyMedium?.copyWith(height: 1.5),
      bodySmall: base.bodySmall?.copyWith(
        height: 1.45,
        color: skin.secondaryText,
      ),
      labelLarge: base.labelLarge?.copyWith(fontWeight: FontWeight.w600),
      labelMedium: base.labelMedium?.copyWith(color: skin.tertiaryText),
    );
  }

  static ThemeData _television(ThemeData theme) {
    final colors = theme.colorScheme;
    final button = ButtonStyle(
      overlayColor: WidgetStateProperty.resolveWith<Color?>(
        (states) => states.contains(WidgetState.focused)
            ? colors.onSurface.withValues(alpha: 0.12)
            : null,
      ),
      minimumSize: const WidgetStatePropertyAll(Size(52, 48)),
    );
    return theme.copyWith(
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      focusColor: colors.primary.withValues(alpha: 0.16),
      iconButtonTheme: IconButtonThemeData(style: button),
      filledButtonTheme: FilledButtonThemeData(style: button),
      outlinedButtonTheme: OutlinedButtonThemeData(style: button),
      textButtonTheme: TextButtonThemeData(style: button),
    );
  }
}
