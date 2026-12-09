import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../v3/v3_tokens.dart';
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
    var seeded = ColorScheme.fromSeed(
      seedColor: seed,
      brightness: brightness,
      dynamicSchemeVariant: white || seed == Colors.black
          ? DynamicSchemeVariant.monochrome
          : DynamicSchemeVariant.tonalSpot,
    );
    // 「白色」档代表无色，应当最干净：单色变体的灰底压得太低，这里单独拉成纯白体系，
    // 白底、浅灰卡、细描边、近黑文字；深色档给近黑底而不是一串灰。
    if (white) {
      final dark = brightness == Brightness.dark;
      seeded = seeded.copyWith(
        primary: dark ? const Color(0xFFEDEDEF) : const Color(0xFF111214),
        onPrimary: dark ? const Color(0xFF111214) : Colors.white,
        primaryContainer: dark
            ? const Color(0xFF26262A)
            : const Color(0xFFECECEF),
        onPrimaryContainer: dark
            ? const Color(0xFFF5F5F7)
            : const Color(0xFF111214),
        secondaryContainer: dark
            ? const Color(0xFF1F1F22)
            : const Color(0xFFF1F1F4),
        onSecondaryContainer: dark
            ? const Color(0xFFEDEDEF)
            : const Color(0xFF3A3A3E),
        surface: dark ? const Color(0xFF0B0B0C) : const Color(0xFFFFFFFF),
        surfaceDim: dark ? const Color(0xFF080809) : const Color(0xFFF7F7F8),
        surfaceBright: dark ? const Color(0xFF1C1C1E) : const Color(0xFFFFFFFF),
        surfaceContainerLowest: dark
            ? const Color(0xFF070708)
            : const Color(0xFFFFFFFF),
        surfaceContainerLow: dark
            ? const Color(0xFF111213)
            : const Color(0xFFFAFAFB),
        surfaceContainer: dark
            ? const Color(0xFF161718)
            : const Color(0xFFF4F4F6),
        surfaceContainerHigh: dark
            ? const Color(0xFF1F1F22)
            : const Color(0xFFFFFFFF),
        surfaceContainerHighest: dark
            ? const Color(0xFF26262A)
            : const Color(0xFFEDEDF0),
        onSurface: dark ? const Color(0xFFF5F5F7) : const Color(0xFF111214),
        onSurfaceVariant: dark
            ? const Color(0xFFA1A1A6)
            : const Color(0xFF6B6B70),
        outline: dark ? const Color(0xFF6E6E73) : const Color(0xFF8E8E93),
        outlineVariant: dark
            ? const Color(0x24FFFFFF)
            : const Color(0xFFE6E6E9),
        surfaceTint: Colors.transparent,
      );
    }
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

  /// V3（新版界面）固定深色主题：背景/表面/描边全部取设计 Token，
  /// 不参与浅色、色板、纯黑开关；浅色切 V3 时由 app.dart 强制 dark。
  static ThemeData buildV3(bool television) {
    final base = build(
      const Color(0xFF8B5CF6),
      Brightness.dark,
      television: television,
    );
    final radius = BorderRadius.circular(V3.radiusPoster);
    return base.copyWith(
      colorScheme: V3.scheme(),
      scaffoldBackgroundColor: V3.bgPrimary,
      canvasColor: V3.bgPrimary,
      dividerTheme: const DividerThemeData(
        color: V3.borderDefault,
        space: 1,
        thickness: 1,
      ),
      appBarTheme: base.appBarTheme.copyWith(
        backgroundColor: V3.bgPrimary,
        foregroundColor: V3.textPrimary,
      ),
      cardTheme: base.cardTheme.copyWith(
        color: V3.bgSecondary,
        shape: RoundedRectangleBorder(
          borderRadius: radius,
          side: const BorderSide(color: V3.borderDefault),
        ),
      ),
      dialogTheme: base.dialogTheme.copyWith(backgroundColor: V3.bgTertiary),
      bottomSheetTheme: base.bottomSheetTheme.copyWith(
        backgroundColor: V3.bgSecondary,
        modalBackgroundColor: V3.bgSecondary,
      ),
      snackBarTheme: base.snackBarTheme.copyWith(
        backgroundColor: V3.bgTertiary,
        contentTextStyle: const TextStyle(fontSize: 14, color: V3.textPrimary),
      ),
      navigationBarTheme: base.navigationBarTheme.copyWith(
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return TextStyle(
            fontSize: 13,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            color: selected ? V3.textPrimary : V3.textTertiary,
          );
        }),
      ),
    );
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
