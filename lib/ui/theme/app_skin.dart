import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

/// 两套视觉皮肤：黑曜（深色）与米黄白（浅色）。
///
/// 皮肤只描述中性色与几何参数（背景、卡片、分隔线、圆角、玻璃），
/// 品牌强调色仍由用户选择的主题色（[seed]）提供，因此切换皮肤不会改变任何业务设定。
class AppSkin {
  const AppSkin({
    required this.name,
    required this.background,
    required this.backgroundDeep,
    required this.card,
    required this.cardStrong,
    required this.primaryText,
    required this.secondaryText,
    required this.tertiaryText,
    required this.divider,
    required this.border,
    required this.chipFill,
    required this.chipText,
    required this.switchOn,
    required this.glassAlpha,
    required this.glassSigma,
  });

  final String name;
  final Color background;
  final Color backgroundDeep;
  final Color card;
  final Color cardStrong;
  final Color primaryText;
  final Color secondaryText;
  final Color tertiaryText;
  final Color divider;
  final Color border;
  final Color chipFill;
  final Color chipText;
  final Color switchOn;
  final double glassAlpha;
  final double glassSigma;

  static const radiusCard = 24.0;
  static const radiusControl = 14.0;
  static const radiusSheet = 28.0;

  static const spaceXs = 4.0;
  static const spaceSm = 8.0;
  static const spaceMd = 12.0;
  static const spaceLg = 16.0;
  static const spaceXl = 20.0;
  static const spaceXxl = 24.0;

  static AppSkin obsidian({bool pureBlack = false}) => AppSkin(
    name: 'obsidian',
    background: pureBlack ? const Color(0xFF000000) : const Color(0xFF0A0A0B),
    backgroundDeep: const Color(0xFF000000),
    card: pureBlack ? const Color(0xFF141416) : const Color(0xFF1C1C1E),
    cardStrong: pureBlack ? const Color(0xFF1F1F22) : const Color(0xFF26262A),
    primaryText: const Color(0xFFF5F5F7),
    secondaryText: const Color(0xFFA1A1A6),
    tertiaryText: const Color(0xFF6E6E73),
    divider: const Color(0x1AFFFFFF),
    border: const Color(0x24FFFFFF),
    chipFill: const Color(0x1FFFFFFF),
    chipText: const Color(0xFFF5F5F7),
    switchOn: const Color(0xFF30D158),
    glassAlpha: 0.72,
    glassSigma: 24,
  );

  /// 预设色板驱动的皮肤：中性色直接取自 Material 生成的配色，
  /// 选什么种子色，背景、卡片、文字、分隔线就跟着一起变。
  /// 只有用户单独打开「纯黑深色模式」时才强制黑底，其余情况不再写死黑色。
  static AppSkin fromScheme(ColorScheme scheme, {bool pureBlack = false}) {
    final dark = scheme.brightness == Brightness.dark;
    final black = pureBlack && dark;
    return AppSkin(
      name: black ? 'pure-black' : 'palette',
      background: black ? const Color(0xFF000000) : scheme.surface,
      backgroundDeep: black
          ? const Color(0xFF000000)
          : scheme.surfaceContainerLowest,
      card: black ? const Color(0xFF141416) : scheme.surfaceContainerLow,
      cardStrong: black ? const Color(0xFF1F1F22) : scheme.surfaceContainerHigh,
      primaryText: scheme.onSurface,
      secondaryText: scheme.onSurfaceVariant,
      tertiaryText: scheme.outline,
      divider: scheme.outlineVariant,
      border: scheme.outlineVariant,
      chipFill: scheme.secondaryContainer,
      chipText: scheme.onSecondaryContainer,
      switchOn: scheme.primary,
      glassAlpha: dark ? 0.72 : 0.62,
      glassSigma: dark ? 24 : 22,
    );
  }

  static AppSkin cream() => const AppSkin(
    name: 'cream',
    background: Color(0xFFEDE7E0),
    backgroundDeep: Color(0xFFE4DCD3),
    card: Color(0xFFFCFAF7),
    cardStrong: Color(0xFFFFFFFF),
    primaryText: Color(0xFF1C1C1E),
    secondaryText: Color(0xFF6E6E73),
    tertiaryText: Color(0xFF8E8E93),
    divider: Color(0x14000000),
    border: Color(0x1F000000),
    chipFill: Color(0xFFF1ECE6),
    chipText: Color(0xFF3A3A3C),
    switchOn: Color(0xFF34C759),
    glassAlpha: 0.62,
    glassSigma: 22,
  );
}

class AppSkinTokens extends ThemeExtension<AppSkinTokens> {
  const AppSkinTokens(this.skin);
  final AppSkin skin;

  @override
  AppSkinTokens copyWith({AppSkin? skin}) => AppSkinTokens(skin ?? this.skin);

  @override
  AppSkinTokens lerp(AppSkinTokens? other, double t) {
    if (other == null) return this;
    Color mix(Color a, Color b) => Color.lerp(a, b, t) ?? a;
    return AppSkinTokens(
      AppSkin(
        name: skin.name,
        background: mix(skin.background, other.skin.background),
        backgroundDeep: mix(skin.backgroundDeep, other.skin.backgroundDeep),
        card: mix(skin.card, other.skin.card),
        cardStrong: mix(skin.cardStrong, other.skin.cardStrong),
        primaryText: mix(skin.primaryText, other.skin.primaryText),
        secondaryText: mix(skin.secondaryText, other.skin.secondaryText),
        tertiaryText: mix(skin.tertiaryText, other.skin.tertiaryText),
        divider: mix(skin.divider, other.skin.divider),
        border: mix(skin.border, other.skin.border),
        chipFill: mix(skin.chipFill, other.skin.chipFill),
        chipText: mix(skin.chipText, other.skin.chipText),
        switchOn: mix(skin.switchOn, other.skin.switchOn),
        glassAlpha:
            skin.glassAlpha + (other.skin.glassAlpha - skin.glassAlpha) * t,
        glassSigma:
            skin.glassSigma + (other.skin.glassSigma - skin.glassSigma) * t,
      ),
    );
  }
}

/// 取当前皮肤；未注册时退回浅色皮肤，保证老代码路径仍然可用。
AppSkin appSkinOf(BuildContext context) =>
    Theme.of(context).extension<AppSkinTokens>()?.skin ?? AppSkin.cream();

/// 半透明玻璃面：用于导航条、播放器控制层与 hero 之上的浮层。
class GlassSurface extends StatelessWidget {
  const GlassSurface({
    super.key,
    required this.child,
    this.blur = true,
    this.padding = EdgeInsets.zero,
    this.borderRadius,
    this.tint,
  });

  final Widget child;
  final bool blur;
  final EdgeInsets padding;
  final BorderRadius? borderRadius;
  final Color? tint;

  @override
  Widget build(BuildContext context) {
    final skin = appSkinOf(context);
    final theme = Theme.of(context);
    final radius = borderRadius ?? BorderRadius.circular(AppSkin.radiusCard);
    final fill = (tint ?? theme.colorScheme.surface).withValues(
      alpha: skin.glassAlpha,
    );
    Widget surface = DecoratedBox(
      decoration: BoxDecoration(
        color: fill,
        borderRadius: radius,
        border: Border.all(color: skin.border),
      ),
      child: Padding(padding: padding, child: child),
    );
    if (!blur) return surface;
    return ClipRRect(
      borderRadius: radius,
      child: BackdropFilter(
        filter: ImageFilter.blur(
          sigmaX: skin.glassSigma,
          sigmaY: skin.glassSigma,
        ),
        child: surface,
      ),
    );
  }
}
