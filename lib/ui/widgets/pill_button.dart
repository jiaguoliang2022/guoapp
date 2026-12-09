import 'package:flutter/material.dart';

import '../theme/app_skin.dart';
import '../theme/chip_ink.dart';

enum PillStyle {
  /// 强调色实心：全屏只有一个，用于最主要的动作（播放 / 登录 / 应用筛选）。
  primary,

  /// 描边玻璃：并列的次要动作。
  secondary,

  /// 实心浅色块：分段控件、筛选胶囊。
  chip,
}

/// 全站唯一的按钮形态：胶囊。
///
/// 参数只有三个：文案、图标、样式，避免页面各写一套 ButtonStyle。
class PillButton extends StatelessWidget {
  const PillButton({
    super.key,
    required this.label,
    this.icon,
    this.onPressed,
    this.style = PillStyle.primary,
    this.dense = false,
    this.expand = false,
  });

  final String label;
  final IconData? icon;
  final VoidCallback? onPressed;
  final PillStyle style;

  /// 36 高的小胶囊，用于筛选/分段；默认 52 高。
  final bool dense;
  final bool expand;

  @override
  Widget build(BuildContext context) {
    final skin = appSkinOf(context);
    final colors = Theme.of(context).colorScheme;
    final height = dense ? 36.0 : 52.0;
    final (Color background, Color _, BorderSide? side) = switch (style) {
      PillStyle.primary => (
        colors.primaryContainer,
        colors.onPrimaryContainer,
        null,
      ),
      PillStyle.secondary => (
        Colors.transparent,
        skin.primaryText,
        BorderSide(color: skin.border),
      ),
      PillStyle.chip => (skin.chipFill, skin.chipText, null),
    };
    final enabled = onPressed != null;
    // 通用规则：胶囊文字按实际底色明暗自动反色，浅底给深字、深底给白字。
    // 底色原样保留（半透明玻璃底不会被写成实心白），字色与最终呈现色算对比度。
    final ink = chipInk(context, background);
    // 主按钮直接用强调色的前景色，保证淡底深字、深底浅字，不再靠反色黑硬顶。
    final base = style == PillStyle.primary
        ? colors.onPrimaryContainer
        : ink.text;
    final fg = enabled ? base : base.withValues(alpha: 0.4);
    final radius = BorderRadius.circular(999);
    return Opacity(
      opacity: enabled ? 1 : 0.7,
      child: Material(
        color: ink.fill,
        shape: RoundedRectangleBorder(
          borderRadius: radius,
          side: side ?? BorderSide.none,
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed,
          borderRadius: radius,
          child: Container(
            height: height,
            padding: EdgeInsets.symmetric(horizontal: dense ? 16 : 22),
            alignment: Alignment.center,
            child: Row(
              mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              spacing: 8,
              children: [
                if (icon != null) Icon(icon, size: dense ? 16 : 18, color: fg),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: dense ? 14 : 16,
                      fontWeight: FontWeight.w600,
                      letterSpacing: -0.2,
                      color: fg,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 圆形图标按钮：直径 48，灰玻璃底，线性图标 20。
class CircleAction extends StatelessWidget {
  const CircleAction({
    super.key,
    required this.icon,
    this.onTap,
    this.badge,
    this.size = 48,
  });

  final IconData icon;
  final VoidCallback? onTap;
  final String? badge;
  final double size;

  @override
  Widget build(BuildContext context) {
    final skin = appSkinOf(context);
    return Material(
      color: skin.chipFill,
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        customBorder: const CircleBorder(),
        child: SizedBox(
          width: size,
          height: size,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Icon(icon, size: 20, color: skin.primaryText),
              if (badge != null)
                Positioned(
                  right: size * 0.16,
                  top: size * 0.16,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: skin.primaryText,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      badge!,
                      style: TextStyle(
                        fontSize: 9,
                        fontWeight: FontWeight.w600,
                        color: skin.background,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
