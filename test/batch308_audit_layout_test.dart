import 'package:duanju_app/music/music_models.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/music/music_page.dart';
import 'package:duanju_app/ui/theme/app_theme.dart';
import 'package:duanju_app/ui/widgets/page_header.dart';
import 'package:duanju_app/ui/widgets/tv_focus_sections.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// 308 全端合理性审计小修：二级页限宽居中、子页可见
/// 返回钮、宽屏 SnackBar 限宽、听歌脚本行点按切换。
Future<void> _pump(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
  await tester.pump();
}

void _size(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Widget _scoped(FormFactor form, Widget child) => AppScope(
  repository: FakeRepository(),
  formFactor: form,
  child: MaterialApp(key: UniqueKey(), theme: ThemeData.dark(), home: child),
);

void main() {
  testWidgets('PageContentCap：TV/PC 限宽 1180 居中，手机满宽不变', (tester) async {
    const probe = SizedBox(key: ValueKey('probe'), width: double.infinity, height: 10);
    _size(tester, const Size(1920, 1080));
    await tester.pumpWidget(
      _scoped(
        FormFactor.television,
        const Scaffold(body: PageContentCap(child: probe)),
      ),
    );
    var rect = tester.getRect(find.byKey(const ValueKey('probe')));
    expect(rect.width, 1180);
    expect(rect.left, closeTo((1920 - 1180) / 2, 0.5));

    _size(tester, const Size(1600, 900));
    await tester.pumpWidget(
      _scoped(
        FormFactor.window,
        const Scaffold(body: PageContentCap(child: probe)),
      ),
    );
    rect = tester.getRect(find.byKey(const ValueKey('probe')));
    expect(rect.width, 1180);
    expect(rect.left, closeTo((1600 - 1180) / 2, 0.5));

    _size(tester, const Size(390, 844));
    await tester.pumpWidget(
      _scoped(
        FormFactor.phone,
        const Scaffold(body: PageContentCap(child: probe)),
      ),
    );
    rect = tester.getRect(find.byKey(const ValueKey('probe')));
    expect(rect.width, 390);
    expect(rect.left, 0);
  });

  testWidgets('PageHeader 返回钮：PC 子页可见可退，TV 不摆，根页不摆', (tester) async {
    _size(tester, const Size(1280, 800));
    await tester.pumpWidget(
      _scoped(
        FormFactor.window,
        Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const Scaffold(
                      body: PageHeader(title: '预约', showBack: true),
                    ),
                  ),
                ),
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await _pump(tester);
    expect(find.byIcon(Icons.arrow_back_rounded), findsOneWidget);
    await tester.tap(find.byIcon(Icons.arrow_back_rounded));
    await _pump(tester);
    expect(find.text('打开'), findsOneWidget);

    // TV 出口是遥控 BACK，返回钮不摆（段表未登记，摆了像死钮）。
    await tester.pumpWidget(
      _scoped(
        FormFactor.television,
        const Scaffold(body: PageHeader(title: '预约', showBack: true)),
      ),
    );
    expect(find.byIcon(Icons.arrow_back_rounded), findsNothing);

    // 根页无可退路由不摆。
    await tester.pumpWidget(
      _scoped(
        FormFactor.window,
        const Scaffold(body: PageHeader(title: '预约', showBack: true)),
      ),
    );
    expect(find.byIcon(Icons.arrow_back_rounded), findsNothing);
  });

  test('宽屏 SnackBar 主题限宽 640，手机不限', () {
    expect(
      AppTheme.buildV3(false, wideSnackBar: true).snackBarTheme.width,
      640,
    );
    expect(AppTheme.buildV3(false).snackBarTheme.width, isNull);
    expect(
      AppTheme.build(
        Colors.orange,
        Brightness.dark,
        television: true,
        wideSnackBar: true,
      ).snackBarTheme.width,
      640,
    );
  });

  testWidgets('宽屏 SnackBar 实测 640 居中不拉满', (tester) async {
    _size(tester, const Size(1920, 1080));
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.buildV3(false, wideSnackBar: true),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () => ScaffoldMessenger.of(
                  context,
                ).showSnackBar(const SnackBar(content: Text('已保存'))),
                child: const Text('提示'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('提示'));
    await _pump(tester);
    final rect = tester.getRect(find.descendant(of: find.byType(SnackBar), matching: find.byType(Material)).first);
    expect(rect.width, closeTo(640, 1));
    expect(rect.center.dx, closeTo(960, 1));
  });

  testWidgets('听歌脚本行点按切换启用（原空动作）', (tester) async {
    final store = await openStore();
    await store.files.write('users/${store.profile.id}/music.json', {
      'scripts': [
        const LxSourceScript(
          id: 's1',
          name: '测试音源',
          script: '// js',
        ).toJson(),
      ],
      'playlists': const [],
      'favorites': const [],
      'quality': '320k',
      'playMode': 'sequence',
      'lastSourceUrl': '',
    });
    _size(tester, const Size(1280, 720));
    await tester.pumpWidget(
      _scoped(FormFactor.television, MusicPage(store: store)),
    );
    await _pump(tester);
    await _pump(tester);
    await tester.tap(
      find.descendant(of: find.byType(TvTabRow), matching: find.text('音源')),
    );
    await _pump(tester);
    await _pump(tester);
    Switch scriptSwitch() => tester.widget<Switch>(
      find.descendant(
        of: find.byKey(const ValueKey('script-s1')),
        matching: find.byType(Switch),
      ),
    );
    expect(scriptSwitch().value, isTrue);
    await tester.tap(find.text('测试音源'));
    await _pump(tester);
    expect(scriptSwitch().value, isFalse);
    await tester.tap(find.text('测试音源'));
    await _pump(tester);
    expect(scriptSwitch().value, isTrue);
  });
}
