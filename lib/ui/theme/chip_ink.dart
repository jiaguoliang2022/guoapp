import 'package:flutter/material.dart';

/// 深色字（近黑）与浅色字，供胶囊按底色自动二选一。
const chipInkDark = Color(0xFF0B0B0F);
const chipInkLight = Color(0xFFFFFFFF);

/// WCAG 2.1 相对亮度对比度，范围 1.0–21.0。
double contrastRatio(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  final hi = la > lb ? la : lb;
  final lo = la > lb ? lb : la;
  return (hi + 0.05) / (lo + 0.05);
}

/// 胶囊的取色结果：fill 是真正要画上去的底色（不做任何透明度改写），
/// text 是在该底色上对比度更高的字色。
class ChipInk {
  const ChipInk({required this.fill, required this.text});

  final Color fill;
  final Color text;
}

/// 全站胶囊/选中块的唯一取色入口。
///
/// 规则：先用主题表面色把半透明底合成成实际呈现的颜色，再在白字和近黑字之间
/// 选对比度更高的那个。因此浅底必然深字、深底必然白字，换主题、换强调色、
/// 半透明玻璃底都不会出现「底和字同色」。
ChipInk chipInk(BuildContext context, Color fill) {
  final surface = Theme.of(context).colorScheme.surface;
  return ChipInk(fill: fill, text: inkOn(fill, surface));
}

/// 任意底色（可带透明度）上最稳的字色。
Color inkOn(Color background, Color surface) {
  final painted = Color.alphaBlend(background, surface);
  final onLight = contrastRatio(painted, chipInkDark);
  final onDark = contrastRatio(painted, chipInkLight);
  return onLight >= onDark ? chipInkDark : chipInkLight;
}

/// 当前背景是否属于浅色（用于需要显式分支的地方，例如图标颜色）。
bool isLightSurface(Color background, Color surface) =>
    inkOn(background, surface) == chipInkDark;
