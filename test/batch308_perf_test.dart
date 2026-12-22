import 'dart:typed_data';

import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/ui/widgets/cover_image.dart';
import 'package:duanju_app/ui/widgets/focus_ring.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

// 308 流畅度批量化用例：封面解码分桶 + 焦点广播重建收窄。
// 改前实测（同用例跑旧代码）：20 个 TileFocus 5 次移焦
// builder 跑 40 次；封面不分显示宽一律按 380 解码。

final _pngBytes = Uint8List.fromList(const <int>[
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  0x00,
  0x00,
  0x00,
  0x0D,
  0x49,
  0x48,
  0x44,
  0x52,
  0x00,
  0x00,
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x01,
  0x08,
  0x06,
  0x00,
  0x00,
  0x00,
  0x1F,
  0x15,
  0xC4,
  0x89,
  0x00,
  0x00,
  0x00,
  0x0D,
  0x49,
  0x44,
  0x41,
  0x54,
  0x78,
  0x9C,
  0x63,
  0xF8,
  0xCF,
  0xC0,
  0xF0,
  0x1F,
  0x00,
  0x05,
  0x00,
  0x01,
  0xFF,
  0x89,
  0x99,
  0x3D,
  0x1D,
  0x00,
  0x00,
  0x00,
  0x00,
  0x49,
  0x45,
  0x4E,
  0x44,
  0xAE,
  0x42,
  0x60,
  0x82,
]);

class _CachedCoverRepository extends FakeRepository {
  @override
  CoverAsset? cachedCover(Drama drama) => CoverAsset.memory(_pngBytes);
}

void main() {
  group('coverDecodeWidthFor 分桶', () {
    test('列表缩略图/TV 卡/手机卡各选够用最小桶，上限 380', () {
      // 42 宽缩略图 × 手机 DPR 2.75 ≈ 116 -> 128（旧 380，
      // 解码像素面积约降到 11%）。
      expect(coverDecodeWidthFor(42, 2.75), 128);
      // TV 榜单行 84 宽 × DPR1 -> 96（面积约 6%）。
      expect(coverDecodeWidthFor(84, 1), 96);
      // TV 栅格卡约 150 宽 × DPR1 -> 160（面积约 18%）。
      expect(coverDecodeWidthFor(150, 1), 160);
      // 手机 3 列卡约 115 宽 × DPR 2.75 ≈ 317 -> 320，
      // 清晰度不降档。
      expect(coverDecodeWidthFor(115, 2.75), 320);
      // 大海报/无界宽保持历史默认 380，不放大不猜。
      expect(coverDecodeWidthFor(400, 2), CoverImage.defaultDecodeWidth);
      expect(
        coverDecodeWidthFor(double.infinity, 2),
        CoverImage.defaultDecodeWidth,
      );
      expect(coverDecodeWidthFor(0, 2), CoverImage.defaultDecodeWidth);
    });

    testWidgets('未显式指定时 Image 按显示宽桶解码，显式宽照旧', (tester) async {
      Widget subject({int? decodeWidth}) => MaterialApp(
        home: Center(
          child: SizedBox(
            width: 84,
            height: 112,
            child: CoverImage(
              drama: drama('bucket-1'),
              repository: _CachedCoverRepository(),
              placeholder: const SizedBox.expand(),
              decodeWidth: decodeWidth,
            ),
          ),
        ),
      );
      await tester.pumpWidget(subject());
      var image = tester.widget<Image>(find.byType(Image));
      // 测试视图 DPR 默认 3：84×3=252 -> 256 桶，仍小于 380。
      expect((image.image as ResizeImage).width, coverDecodeWidthFor(84, 3));
      expect(
        (image.image as ResizeImage).width,
        lessThan(CoverImage.defaultDecodeWidth),
      );

      await tester.pumpWidget(subject(decodeWidth: 720));
      image = tester.widget<Image>(find.byType(Image));
      expect((image.image as ResizeImage).width, 720);
    });
  });

  testWidgets('TileFocus 移焦只重建得焦/失焦两格，不全页广播重建', (tester) async {
    var builds = 0;
    final nodes = [for (var i = 0; i < 20; i++) FocusNode()];
    addTearDown(() {
      for (final node in nodes) {
        node.dispose();
      }
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              for (final node in nodes)
                TileFocus(
                  focusNode: node,
                  builder: (focusNode) {
                    builds++;
                    return Focus(
                      focusNode: focusNode,
                      child: const SizedBox(width: 10, height: 10),
                    );
                  },
                ),
            ],
          ),
        ),
      ),
    );
    nodes[0].requestFocus();
    await tester.pump();
    builds = 0;
    for (var i = 1; i <= 5; i++) {
      nodes[i].requestFocus();
      await tester.pump();
    }
    // 改前实测 40 次，改后实测 6 次；每次移焦只重建失焦+得焦两格，
    // 5 次约 10 次，留少量余量给帧内重复通知。
    expect(builds, lessThanOrEqualTo(12));
    expect(nodes[5].hasPrimaryFocus, isTrue);
  });

  testWidgets('FocusPill 焦点可见态随得焦/失焦切换，广播不误伤', (tester) async {
    final a = FocusNode();
    final b = FocusNode();
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTraditional;
    addTearDown(
      () => FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.automatic,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              FocusPill(
                focusNode: a,
                selected: false,
                textStyle: null,
                child: InkWell(
                  focusNode: a,
                  onTap: () {},
                  child: const SizedBox(width: 80, height: 40),
                ),
              ),
              FocusPill(
                focusNode: b,
                selected: false,
                textStyle: null,
                child: InkWell(
                  focusNode: b,
                  onTap: () {},
                  child: const SizedBox(width: 80, height: 40),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    double scaleOf(int index) => tester
        .widget<AnimatedScale>(find.byType(AnimatedScale).at(index))
        .scale;
    a.requestFocus();
    await tester.pump();
    expect(scaleOf(0), 1.05);
    expect(scaleOf(1), 1);
    b.requestFocus();
    await tester.pump();
    expect(scaleOf(0), 1);
    expect(scaleOf(1), 1.05);
  });
}
