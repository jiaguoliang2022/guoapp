import 'dart:async';
import 'dart:typed_data';

import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/ui/widgets/cover_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

// 1x1 opaque red RGBA PNG.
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

class _CoverImageRepository extends FakeRepository {
  Completer<CoverAsset>? pendingCover;
  CoverAsset? memoryCached;

  @override
  CoverAsset? cachedCover(Drama drama) => memoryCached;

  @override
  Future<CoverAsset> cover(Drama drama, {bool force = false}) =>
      (pendingCover ??= Completer<CoverAsset>()).future;
}

class _RetryCoverRepository extends FakeRepository {
  final calls = <bool>[];
  final pending = <Completer<CoverAsset>>[];

  @override
  Future<CoverAsset> cover(Drama drama, {bool force = false}) {
    calls.add(force);
    final completer = Completer<CoverAsset>();
    pending.add(completer);
    return completer.future;
  }
}

const _placeholderKey = ValueKey('cover-placeholder');

Widget _buildSubject({
  required Drama drama,
  required AppRepository repository,
  bool disableAnimations = false,
}) => MaterialApp(
  home: MediaQuery(
    data: MediaQueryData(disableAnimations: disableAnimations),
    child: Center(
      child: SizedBox(
      width: 120,
      height: 180,
      child: CoverImage(
        drama: drama,
        repository: repository,
        placeholder: const SizedBox.expand(key: _placeholderKey),
        ),
      ),
    ),
  ),
);

Future<void> _pumpUntilImageDecoded(WidgetTester tester) async {
  for (var i = 0; i < 40; i++) {
    if (find.byType(RawImage).evaluate().isNotEmpty) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump();
  }
  fail('Timed out waiting for RawImage to decode');
}

void main() {
  setUp(() {
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  });

  testWidgets('async decoded cover starts fade at opacity 0 without flashing', (
    tester,
  ) async {
    final repository = _CoverImageRepository();
    await tester.pumpWidget(
      _buildSubject(drama: drama('fade-1'), repository: repository),
    );
    expect(find.byKey(_placeholderKey), findsOneWidget);
    expect(find.byType(RawImage), findsNothing);

    repository.pendingCover!.complete(CoverAsset.memory(_pngBytes));
    await tester.pump();

    await _pumpUntilImageDecoded(tester);

    final firstFrameImage = tester.widget<RawImage>(find.byType(RawImage));
    expect(firstFrameImage.opacity, isNotNull);
    expect(firstFrameImage.opacity!.value, 0.0);
    expect(find.byKey(_placeholderKey), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 125));
    final midFadeImage = tester.widget<RawImage>(find.byType(RawImage));
    expect(midFadeImage.opacity, isNotNull);
    expect(midFadeImage.opacity!.value, greaterThan(0.0));
    expect(midFadeImage.opacity!.value, lessThan(1.0));

    await tester.pumpAndSettle();
    final settledImage = tester.widget<RawImage>(find.byType(RawImage));
    expect(settledImage.opacity, isNull);
    expect(find.byKey(_placeholderKey), findsNothing);
  },
    // testWidgets 默认超时 10 分钟且 --timeout 压不住，显式封顶 90 秒防挂死拖整步。
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets('cached cover renders immediately at full opacity without fade', (
    tester,
  ) async {
    final repository = _CoverImageRepository()
      ..memoryCached = CoverAsset.memory(_pngBytes);
    final targetDrama = drama('cached-1');

    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: SizedBox.shrink(),
      ),
    );
    final context = tester.element(find.byType(SizedBox));
    await tester.runAsync(
      () => precacheImage(
        // 308 自适应分桶：120 宽×DPR1 选 128 桶，预缓存
        // 按同一桶宽才同步命中（旧口径一律 380）。
        ResizeImage.resizeIfNeeded(
          coverDecodeWidthFor(120, 1),
          null,
          MemoryImage(_pngBytes),
        ),
        context,
      ),
    );

    await tester.pumpWidget(
      _buildSubject(drama: targetDrama, repository: repository),
    );

    final rawImage = tester.widget<RawImage>(find.byType(RawImage));
    expect(rawImage.opacity?.value ?? 1.0, 1.0);
    expect(find.byKey(_placeholderKey), findsNothing);
    await tester.pump(const Duration(milliseconds: 250));
  },
    // testWidgets 默认超时 10 分钟且 --timeout 压不住，显式封顶 90 秒防挂死拖整步。
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    'disableAnimations shows decoded cover immediately without fade',
    (tester) async {
      final repository = _CoverImageRepository();
      await tester.pumpWidget(
        _buildSubject(
          drama: drama('reduced-1'),
          repository: repository,
          disableAnimations: true,
        ),
      );

      repository.pendingCover!.complete(CoverAsset.memory(_pngBytes));
      await tester.pump();
      await _pumpUntilImageDecoded(tester);

      final rawImage = tester.widget<RawImage>(find.byType(RawImage));
      expect(rawImage.opacity?.value ?? 1.0, 1.0);
      expect(find.byKey(_placeholderKey), findsNothing);
      await tester.pump(const Duration(milliseconds: 250));
    },
    // testWidgets 默认超时 10 分钟且 --timeout 压不住，显式封顶 90 秒防挂死拖整步。
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets('disposing mid-fade cleans up controller without errors', (
    tester,
  ) async {
    final repository = _CoverImageRepository();
    await tester.pumpWidget(
      _buildSubject(drama: drama('dispose-1'), repository: repository),
    );

    repository.pendingCover!.complete(CoverAsset.memory(_pngBytes));
    await tester.pump();
    await _pumpUntilImageDecoded(tester);
    await tester.pump(const Duration(milliseconds: 50));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 250));
  },
    // testWidgets 默认超时 10 分钟且 --timeout 压不住，显式封顶 90 秒防挂死拖整步。
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    '封面失败重试走限流 force，连点只发一轮且能恢复出图',
    (tester) async {
      final repository = _RetryCoverRepository();
      await tester.pumpWidget(
        _buildSubject(drama: drama('retry-1'), repository: repository),
      );
      expect(repository.calls, [false]);
      // 首轮给坏字节：解码失败进重试态（evict 坏图即使抛错也不挡重试）。
      repository.pending.single.complete(
        CoverAsset.memory(Uint8List.fromList(const [0, 1, 2, 3])),
      );
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        if (find.byIcon(Icons.refresh_rounded).evaluate().isNotEmpty) break;
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
      expect(find.byIcon(Icons.refresh_rounded), findsOneWidget);

      await tester.tap(find.byIcon(Icons.refresh_rounded));
      if (find.byIcon(Icons.refresh_rounded).evaluate().isNotEmpty) {
        await tester.tap(
          find.byIcon(Icons.refresh_rounded),
          warnIfMissed: false,
        );
      }
      // 重试经 CoverLoader 排队（突发延迟）后以 force 发出，只一轮。
      await tester.pump(const Duration(milliseconds: 250));
      expect(repository.calls, [false, true]);

      repository.pending.last.complete(CoverAsset.memory(_pngBytes));
      await tester.pump();
      await _pumpUntilImageDecoded(tester);
      expect(find.byType(RawImage), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 300));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
