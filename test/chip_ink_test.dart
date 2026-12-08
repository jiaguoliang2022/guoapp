import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:duanju_app/ui/theme/chip_ink.dart';

void main() {
  const darkSurface = Color(0xFF0B0B0F);
  const creamSurface = Color(0xFFF6F1EA);

  test('半透明玻璃胶囊在深色主题上得到白字、且底色原样保留', () {
    const fill = Color(0x1FFFFFFF);
    final text = inkOn(fill, darkSurface);
    expect(text, chipInkLight);
    expect(
      contrastRatio(Color.alphaBlend(fill, darkSurface), text),
      greaterThan(4.5),
    );
  });

  test('浅色实心底在深色主题上得到深字', () {
    const fill = Color(0xFFF1ECE6);
    final text = inkOn(fill, darkSurface);
    expect(text, chipInkDark);
    expect(
      contrastRatio(Color.alphaBlend(fill, darkSurface), text),
      greaterThan(4.5),
    );
  });

  test('浅色主题上的深色选中块得到白字', () {
    expect(inkOn(const Color(0xFF141416), creamSurface), chipInkLight);
  });

  test('任何胶囊底色都至少有一种字色达到 4.5:1', () {
    const fills = [
      Color(0x1FFFFFFF),
      Color(0x33FFFFFF),
      Color(0xFFF1ECE6),
      Color(0xFFFFFFFF),
      Color(0xFF141416),
      Color(0xFF8C7BFF),
      Color(0xFFF5C451),
      Colors.transparent,
    ];
    for (final surface in [darkSurface, creamSurface]) {
      for (final fill in fills) {
        final text = inkOn(fill, surface);
        final ratio = contrastRatio(Color.alphaBlend(fill, surface), text);
        expect(
          ratio,
          greaterThan(4.5),
          reason: 'fill=$fill surface=$surface text=$text',
        );
      }
    }
  });

  testWidgets('chipInk 从主题表面色算出字色，并保留原始底色', (tester) async {
    for (final surface in [darkSurface, creamSurface]) {
      late ChipInk ink;
      await tester.pumpWidget(
        MaterialApp(
          home: Theme(
            data: ThemeData(
              colorScheme: ColorScheme.fromSeed(
                seedColor: const Color(0xFF8C7BFF),
              ).copyWith(surface: surface),
            ),
            child: Builder(
              builder: (context) {
                ink = chipInk(context, const Color(0x1FFFFFFF));
                return const SizedBox();
              },
            ),
          ),
        ),
      );
      expect(ink.fill, const Color(0x1FFFFFFF));
      expect(ink.text, inkOn(const Color(0x1FFFFFFF), surface));
    }
  });
}
