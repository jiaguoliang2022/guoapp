import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../app_scope.dart';

/// V3 设计规范（糖果App全端UI设计规范_V3）的 Token 层。
/// 规范是固定一套：全屏深色 + 紫蓝渐变强调色，不再跟随浅色/色板/纯黑开关。
/// 任何 V3 组件只能从这里取色、取圆角、取间距，不允许在组件里写死数值。
abstract final class V3 {
  // ---- 颜色 ----
  static const bgPrimary = Color(0xFF0E1014);
  static const bgSecondary = Color(0xFF1C1F26);
  static const bgTertiary = Color(0xFF262932);
  static const glass = Color(0xB81C1F26); // 72% 不透明，配背景模糊
  static const textPrimary = Color(0xFFFFFFFF);
  static const textSecondary = Color(0xFFB8BCC6);
  static const textTertiary = Color(0xFF7A7F8A);
  static const accentStart = Color(0xFF8B5CF6);
  static const accentEnd = Color(0xFF3B82F6);
  static const accentSolid = Color(0xFF8B5CF6);
  static const borderDefault = Color(0xFF2E313B);
  static const borderFocus = Color(0xFF8B5CF6);
  static const rating = Color(0xFFF5B544);

  /// 毛玻璃背景模糊强度（sigma）。低端机卡顿可下调。
  static const glassBlur = 18.0;

  static const accentGradient = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [accentStart, accentEnd],
  );

  /// 海报 / Hero 底部压暗：黑 0% → 65%。
  static const scrim = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    stops: [0.35, 1],
    colors: [Color(0x00000000), Color(0xA6000000)],
  );

  // ---- 圆角 ----
  static const radiusPoster = 18.0;
  static const radiusCard = 12.0;
  static const radiusPill = 999.0;
  static const radiusSheet = 20.0;
  static const radiusHero = 24.0;

  // ---- 间距（基准 4dp）----
  static const xs = 4.0;
  static const sm = 8.0;
  static const md = 12.0;
  static const lg = 16.0;
  static const xl = 24.0;
  static const xxl = 32.0;

  // ---- 动效 ----
  static const short = Duration(milliseconds: 150);
  static const medium = Duration(milliseconds: 250);
  static const long = Duration(milliseconds: 350);
  static const ease = Curves.easeOutCubic;

  /// TV/PC 观看距离远，字号整体放大一档。
  static double textScale(FormFactor form) => switch (form) {
    FormFactor.television || FormFactor.window => 1.15,
    _ => 1.0,
  };

  /// 页面左右边距。
  static double pageInset(FormFactor form) => switch (form) {
    FormFactor.phone => xl,
    FormFactor.pad => xxl,
    FormFactor.television => 40,
    FormFactor.window => xxl,
  };

  static TextStyle display(BuildContext context) => TextStyle(
    fontSize: 28 * textScale(AppScope.formFactorOf(context)),
    fontWeight: FontWeight.w800,
    letterSpacing: -0.8,
    height: 1.2,
    color: textPrimary,
  );

  static TextStyle titleLg(BuildContext context) => TextStyle(
    fontSize: 22 * textScale(AppScope.formFactorOf(context)),
    fontWeight: FontWeight.w700,
    letterSpacing: -0.4,
    color: textPrimary,
  );

  static TextStyle titleMd(BuildContext context) => TextStyle(
    fontSize: 18 * textScale(AppScope.formFactorOf(context)),
    fontWeight: FontWeight.w600,
    letterSpacing: -0.3,
    color: textPrimary,
  );

  static TextStyle bodyLg(BuildContext context) => TextStyle(
    fontSize: 16 * textScale(AppScope.formFactorOf(context)),
    height: 1.5,
    color: textSecondary,
  );

  static TextStyle bodyMd(BuildContext context) => TextStyle(
    fontSize: 14 * textScale(AppScope.formFactorOf(context)),
    height: 1.45,
    color: textSecondary,
  );

  static TextStyle caption(BuildContext context) => TextStyle(
    fontSize: 12 * textScale(AppScope.formFactorOf(context)),
    height: 1.35,
    color: textTertiary,
  );

  /// V3 模式固定的深色 ColorScheme，不参与浅色/色板/纯黑开关。
  static ColorScheme scheme() =>
      ColorScheme.fromSeed(
        seedColor: accentSolid,
        brightness: Brightness.dark,
        dynamicSchemeVariant: DynamicSchemeVariant.fidelity,
      ).copyWith(
        primary: accentSolid,
        onPrimary: Colors.white,
        primaryContainer: accentSolid,
        onPrimaryContainer: Colors.white,
        secondary: accentEnd,
        onSecondary: Colors.white,
        secondaryContainer: bgTertiary,
        onSecondaryContainer: textSecondary,
        surface: bgPrimary,
        surfaceDim: bgPrimary,
        surfaceBright: bgSecondary,
        surfaceContainerLowest: const Color(0xFF0A0B0F),
        surfaceContainerLow: bgSecondary,
        surfaceContainer: bgSecondary,
        surfaceContainerHigh: bgTertiary,
        surfaceContainerHighest: bgTertiary,
        onSurface: textPrimary,
        onSurfaceVariant: textSecondary,
        outline: textTertiary,
        outlineVariant: borderDefault,
        surfaceTint: Colors.transparent,
      );
}

/// V3 毛玻璃容器：背景模糊 + 半透明表面 + 细描边。
/// 规范 `surface/glass`：控制条、浮层、Tab、悬浮按钮统一走这里，
/// 不再各处手写半透明色（145 版只有半透明、没有真模糊）。
class V3Glass extends StatelessWidget {
  const V3Glass({
    super.key,
    required this.child,
    this.radius = 20,
    this.color,
    this.borderColor,
    this.blur = V3.glassBlur,
  });

  final Widget child;
  final double radius;

  /// 表面色，默认 [V3.glass]（72% 不透明）。
  final Color? color;
  final Color? borderColor;
  final double blur;

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(radius),
    child: BackdropFilter(
      filter: ImageFilter.blur(sigmaX: blur, sigmaY: blur),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: color ?? V3.glass,
          borderRadius: BorderRadius.circular(radius),
          border: Border.all(
            color: borderColor ?? Colors.white.withValues(alpha: 0.10),
          ),
        ),
        child: child,
      ),
    ),
  );
}
