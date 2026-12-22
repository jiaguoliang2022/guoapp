import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../v3/v3_tokens.dart';
import 'app_skin.dart';
import 'glass_surface.dart';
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

    /// 宽屏（TV/PC/平板）SnackBar 限宽居中：浮动条此前
    /// 拉满整屏宽（1080p 近 1900 长条贴底，与触发控件
    /// 脱节）。手机不传，仍满宽减边距。
    bool wideSnackBar = false,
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
      // 按钮/胶囊整体调小一档：去掉 Material 48 最小触摸高，
      // ChoiceChip 与首页胶囊同高，按钮按主题档位走。
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      brightness: brightness,
      colorScheme: scheme,
      // 裸 Material 控件聚焦洗色统一白/黑，不冒种子紫。
      focusColor: brightness == Brightness.dark
          ? Colors.white.withValues(alpha: 0.18)
          : Colors.black.withValues(alpha: 0.12),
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
          fontSize: 20,
          fontWeight: FontWeight.w800,
          letterSpacing: -0.4,
          color: skin.primaryText,
        ),
        contentTextStyle: TextStyle(
          fontSize: 14,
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
        width: wideSnackBar ? 640 : null,
      ),
      sliderTheme: SliderThemeData(
        trackHeight: 4,
        activeTrackColor: skin.primaryText,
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
      // 裸 Material 控件统一白/黑，不吃种子紫。
      checkboxTheme: CheckboxThemeData(
        fillColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? skin.primaryText
              : Colors.transparent,
        ),
        checkColor: WidgetStatePropertyAll(skin.background),
        side: BorderSide(color: skin.secondaryText),
      ),
      radioTheme: RadioThemeData(
        fillColor: WidgetStatePropertyAll(skin.primaryText),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: skin.primaryText,
        linearTrackColor: skin.primaryText.withValues(alpha: 0.16),
        circularTrackColor: skin.primaryText.withValues(alpha: 0.16),
      ),
      tabBarTheme: TabBarThemeData(
        labelColor: skin.primaryText,
        unselectedLabelColor: skin.secondaryText,
        indicatorColor: skin.primaryText,
        dividerColor: skin.divider,
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: skin.cardStrong,
        surfaceTintColor: Colors.transparent,
        textStyle: TextStyle(color: skin.primaryText),
      ),
      inputDecorationTheme: InputDecorationTheme(
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppSkin.radiusControl),
          borderSide: BorderSide(color: skin.primaryText, width: 1.5),
        ),
      ),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: skin.primaryText,
        selectionColor: skin.primaryText.withValues(alpha: 0.24),
        selectionHandleColor: skin.primaryText,
      ),
      // 按钮毛玻璃（写死）：主要/胶囊/图标按钮统一半透明填充+细描边，
      // 形状与尺寸保留 Material 现有形态；列表小按钮不挂实时模糊，
      // 真模糊只在浮层/顶栏/播放器少量按钮（GlassBackdrop）。
      // 文字按钮保持透明底（行内动作），只统一前景与焦点反馈。
      // 中按钮统一一档：高 40 / 字 14 w600 / 内边距 18，
      // Filled/Outlined/Text 同尺寸，对话框成对按钮不再一大一小。
      filledButtonTheme: FilledButtonThemeData(
        style: glassButtonStyle(
          brightness: brightness,
          primary: true,
          shape: const StadiumBorder(),
          padding: const EdgeInsets.symmetric(
            horizontal: V3.mediumButtonPaddingH,
          ),
          minimumSize: const Size(0, V3.mediumButtonHeight),
          textStyle: const TextStyle(
            fontSize: V3.fontMediumButton,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: glassButtonStyle(
          brightness: brightness,
          shape: const StadiumBorder(),
          padding: const EdgeInsets.symmetric(
            horizontal: V3.mediumButtonPaddingH,
          ),
          minimumSize: const Size(0, V3.mediumButtonHeight),
          textStyle: const TextStyle(
            fontSize: V3.fontMediumButton,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: glassButtonStyle(
          brightness: brightness,
          shape: const CircleBorder(),
          padding: const EdgeInsets.all(8),
          minimumSize: const Size.square(V3.headerCircleSize),
        ).copyWith(iconSize: const WidgetStatePropertyAll(20)),
      ),
      textButtonTheme: TextButtonThemeData(
        style: ButtonStyle(
          shape: const WidgetStatePropertyAll(StadiumBorder()),
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: V3.mediumButtonPaddingH),
          ),
          minimumSize: const WidgetStatePropertyAll(
            Size(0, V3.mediumButtonHeight),
          ),
          textStyle: const WidgetStatePropertyAll(
            TextStyle(
              fontSize: V3.fontMediumButton,
              fontWeight: FontWeight.w600,
            ),
          ),
          foregroundColor: WidgetStatePropertyAll(skin.primaryText),
          overlayColor: WidgetStateProperty.resolveWith(
            (states) => skin.primaryText.withValues(
              alpha: states.contains(WidgetState.focused) ? 0.14 : 0.08,
            ),
          ),
        ),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: GlassButtonTokens.fill(brightness),
        selectedColor: GlassButtonTokens.primaryFill(brightness),
        labelStyle: TextStyle(
          color: GlassButtonTokens.foreground(brightness),
          fontSize: V3.fontChip,
          fontWeight: FontWeight.w600,
        ),
        padding: const EdgeInsets.symmetric(
          horizontal: V3.chipPaddingH,
          vertical: V3.chipPaddingV,
        ),
        // 去掉 Material 默认 labelPadding 与 48 最小触摸高，
        // ChoiceChip 与首页 GlassChip 同高同宽，不再大一圈。
        labelPadding: EdgeInsets.zero,
        secondaryLabelStyle: TextStyle(
          color: GlassButtonTokens.primaryForeground(brightness),
          fontSize: V3.fontChip,
          fontWeight: FontWeight.w600,
        ),
        side: GlassButtonTokens.side(brightness),
        shape: const StadiumBorder(),
        showCheckmark: false,
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.selected)
                ? GlassButtonTokens.primaryFill(brightness)
                : GlassButtonTokens.fill(brightness),
          ),
          foregroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.selected)
                ? GlassButtonTokens.primaryForeground(brightness)
                : GlassButtonTokens.foreground(brightness),
          ),
          side: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.focused)
                ? GlassButtonTokens.focusedSide(brightness)
                : GlassButtonTokens.side(brightness),
          ),
          shape: const WidgetStatePropertyAll(StadiumBorder()),
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(
              horizontal: V3.chipPaddingH,
              vertical: V3.chipPaddingV,
            ),
          ),
          minimumSize: const WidgetStatePropertyAll(Size(0, V3.chipHeight)),
          textStyle: const WidgetStatePropertyAll(
            TextStyle(fontSize: V3.fontChip, fontWeight: FontWeight.w600),
          ),
          visualDensity: VisualDensity.compact,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
      ),
      iconTheme: IconThemeData(color: skin.primaryText, size: 22),
      listTileTheme: ListTileThemeData(
        selectedColor: skin.primaryText,
        iconColor: skin.secondaryText,
        textColor: skin.primaryText,
        titleTextStyle: TextStyle(
          fontSize: V3.fontCardTitle,
          fontWeight: FontWeight.w600,
          color: skin.primaryText,
        ),
        subtitleTextStyle: TextStyle(
          fontSize: V3.fontCardSub,
          color: skin.secondaryText,
        ),
      ),
    );

    final titled = theme.copyWith(
      textTheme: _typography(theme.textTheme, skin),
      appBarTheme: theme.appBarTheme.copyWith(
        titleTextStyle: TextStyle(
          fontSize: 20,
          fontWeight: FontWeight.w800,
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
            fontSize: 12,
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
  static ThemeData buildV3(bool television, {bool wideSnackBar = false}) {
    final base = build(
      const Color(0xFF8B5CF6),
      Brightness.dark,
      television: television,
      wideSnackBar: wideSnackBar,
    );
    final radius = BorderRadius.circular(V3.radiusCard);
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
            fontSize: 12,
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
      headlineSmall: base.headlineSmall?.copyWith(
        fontSize: 20,
        fontWeight: FontWeight.w800,
        letterSpacing: -0.6,
      ),
      titleLarge: base.titleLarge?.copyWith(
        fontSize: 20,
        fontWeight: FontWeight.w800,
        letterSpacing: -0.6,
      ),
      titleMedium: base.titleMedium?.copyWith(
        fontSize: 15,
        fontWeight: FontWeight.w600,
        letterSpacing: -0.4,
      ),
      titleSmall: base.titleSmall?.copyWith(
        fontSize: 14,
        fontWeight: FontWeight.w600,
      ),
      bodyLarge: base.bodyLarge?.copyWith(fontSize: 14, height: 1.55),
      bodyMedium: base.bodyMedium?.copyWith(fontSize: 14, height: 1.5),
      bodySmall: base.bodySmall?.copyWith(
        fontSize: 12,
        height: 1.45,
        color: skin.secondaryText,
      ),
      labelLarge: base.labelLarge?.copyWith(
        fontSize: V3.fontChip,
        fontWeight: FontWeight.w600,
      ),
      labelMedium: base.labelMedium?.copyWith(
        fontSize: 12,
        color: skin.tertiaryText,
      ),
      labelSmall: base.labelSmall?.copyWith(
        fontSize: 11,
        fontWeight: FontWeight.w600,
        color: skin.tertiaryText,
      ),
    );
  }

  static ThemeData _television(ThemeData theme) {
    final colors = theme.colorScheme;
    final overlay = ButtonStyle(
      overlayColor: WidgetStateProperty.resolveWith<Color?>(
        (states) => states.contains(WidgetState.focused)
            ? colors.onSurface.withValues(alpha: 0.12)
            : null,
      ),
    );
    final button = overlay.copyWith(
      minimumSize: const WidgetStatePropertyAll(Size(52, 48)),
    );
    // TV 只叠加焦点反馈与最小尺寸，合并而非覆盖按钮毛玻璃主题。
    // ButtonStyle.merge 以 this 的非空属性优先：必须 TV 样式
    // 在前 merge 基础样式，否则基础 minimumSize(0,40) 反盖
    // TV 的 52x48。图标按钮只叠焦点反馈，不放大最小尺寸。
    ButtonStyle merged(ButtonStyle? base, {bool sized = true}) {
      final tv = sized ? button : overlay;
      return base == null ? tv : tv.merge(base);
    }

    return theme.copyWith(
      chipTheme: theme.chipTheme.copyWith(
        labelStyle: theme.chipTheme.labelStyle?.copyWith(
          fontSize: V3.fontChipTv,
        ),
        secondaryLabelStyle: theme.chipTheme.secondaryLabelStyle?.copyWith(
          fontSize: V3.fontChipTv,
        ),
        padding: const EdgeInsets.symmetric(
          horizontal: V3.chipPaddingHTv,
          vertical: V3.chipPaddingVTv,
        ),
      ),
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      focusColor: Colors.white.withValues(alpha: 0.12),
      iconButtonTheme: IconButtonThemeData(
        style: merged(theme.iconButtonTheme.style, sized: false),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: merged(theme.filledButtonTheme.style),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: merged(theme.outlinedButtonTheme.style),
      ),
      textButtonTheme: TextButtonThemeData(
        style: merged(theme.textButtonTheme.style),
      ),
    );
  }
}
