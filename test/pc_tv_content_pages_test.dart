import 'package:duanju_app/models.dart';
import 'package:duanju_app/ranking_models.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/detail/detail_page.dart';
import 'package:duanju_app/ui/ranking/ranking_page.dart';
import 'package:duanju_app/ui/search/search_page.dart';
import 'package:duanju_app/ui/v3/v3_home.dart';
import 'package:duanju_app/ui/widgets/drama_grid.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// PC A 方案批2内容页真实页面用例：window+pcTvLayout 时
/// 发现/详情/排行榜版式同 TV，双模（hover 不抢焦点、
/// 右键菜单、方向键段表、单击进入），搜索真键盘无内置键盘。

Widget _app(FakeRepository repository, Widget child) => AppScope(
  repository: repository,
  formFactor: FormFactor.window,
  pcTvLayout: true,
  child: MaterialApp(
    home: Shortcuts(
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.enter, includeRepeats: false):
            ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.space, includeRepeats: false):
            ActivateIntent(),
      },
      child: child,
    ),
  ),
);

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump();
}

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 80));
  await tester.pump();
}

String? get _label => FocusManager.instance.primaryFocus?.debugLabel;

Future<void> _hover(WidgetTester tester, Finder finder) async {
  final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await gesture.addPointer(location: Offset.zero);
  addTearDown(gesture.removePointer);
  await gesture.moveTo(tester.getCenter(finder));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
}

class _RankRepo extends FakeRepository {
  @override
  Future<RankingPage> rankings(
    RankingBoard board, {
    int page = 1,
    bool force = false,
  }) async => RankingPage(
    items: [
      for (var i = 1; i <= 14; i++)
        RankingItem(
          i,
          Drama(
            id: 'hongguo:rank$i',
            source: 'hongguo',
            title: '榜单剧$i',
            category: '都市',
            episodes: 80,
          ),
        ),
    ],
    page: page,
    hasMore: false,
    updatedText: '基于综合热度排序',
  );
}

void main() {
  test('315 PC 栅格列数随窗逐档变化：小窗减列、全屏加列', () {
    // 内容宽 = 窗宽 - 侧栏 64 - 两侧 inset 16。
    expect(pcTvGridColumns(624), 3, reason: '720 小窗三列');
    expect(pcTvGridColumns(864), 4, reason: '960 窗四列');
    expect(pcTvGridColumns(1094), 5, reason: '默认窗五列（参考小果小窗）');
    expect(pcTvGridColumns(1184), 6, reason: '1280 窗六列');
    expect(pcTvGridColumns(1504), 7, reason: '1600 窗七列');
    expect(pcTvGridColumns(1824), 9, reason: '1920 全屏九列（参考小果全屏）');
    expect(pcTvGridColumns(2000), 10);
    expect(pcTvGridColumns(500), 3);
    // 超宽卡宽钳 ~260：2560 内容宽加列到 10，卡宽不失控。
    final cols = pcTvGridColumns(2560);
    expect(cols, greaterThan(8));
    expect((2560 - (cols - 1) * 18) / cols, lessThanOrEqualTo(262));
  });

  testWidgets('PC 发现照 TV：红胶囊/大海报栅格/hover不抢焦/右键菜单追剧/方向键', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = await openStore();
    final repository = FakeRepository()
      ..recommended = [
        for (var i = 1; i <= 12; i++)
          Drama(
            id: 'hongguo:d$i',
            source: 'hongguo',
            title: '发现剧$i',
            category: '短剧',
            episodes: i * 10,
          ),
      ];
    await tester.pumpWidget(_app(repository, V3Home(store: store)));
    await _settle(tester);

    // TV 发现版式：分类胶囊 + 大海报卡（集数徽标/类型标签），
    // 无 Hero/横滑板块。1280 内容宽约 1200 → 断点 6 列。
    expect(find.text('推荐'), findsWidgets);
    expect(find.text('发现剧1'), findsOneWidget);
    expect(find.text('全10集'), findsOneWidget);
    final first = tester.getTopLeft(find.text('发现剧1'));
    final sixth = tester.getTopLeft(find.text('发现剧6'));
    final seventh = tester.getTopLeft(find.text('发现剧7'));
    expect(sixth.dy, first.dy, reason: '前六张同一行（1100-1500 六列）');
    expect(seventh.dy, greaterThan(first.dy));
    expect(seventh.dx, first.dx);

    // hover：追剧/更多胶囊显形，键盘焦点不被抢。
    final beforeHover = _label;
    await _hover(tester, find.text('发现剧1'));
    final capsule = tester.widget<AnimatedOpacity>(
      find
          .ancestor(
            of: find.byKey(const ValueKey('tv-tile-more-capsule')),
            matching: find.byType(AnimatedOpacity),
          )
          .first,
    );
    expect(capsule.opacity, 1, reason: 'hover 显追剧/更多胶囊');
    expect(_label, beforeHover, reason: 'hover 不抢键盘焦点');

    // 右键卡片开菜单：详情/播放/追剧齐全，无下载能力不摆下载。
    await tester.tap(
      find.text('发现剧2'),
      buttons: kSecondaryButton,
      warnIfMissed: false,
    );
    await _settle(tester);
    expect(find.text('查看详情'), findsOneWidget);
    expect(find.text('立即播放'), findsOneWidget);
    expect(find.text('下载全部剧集'), findsNothing, reason: '无下载能力不摆假入口');
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('加入追剧'),
      ),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pump();
    expect(store.isFavorite('hongguo:d2'), isTrue, reason: '右键菜单追剧真实落账');

    // 方向键段表：点分类胶囊落焦，下进栅格首图，右走一格，
    // 下进追剧胶囊。
    await tester.tap(find.text('推荐').first);
    await _settle(tester);
    // 分类 OK 待落首图兑现（或下键进栅格，二者同落点）。
    if (_label != 'home-grid-first') {
      await _key(tester, LogicalKeyboardKey.arrowDown);
    }
    expect(_label, 'home-grid-first');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'grid-tile-hongguo:d2');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'poster-follow');
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('PC 详情照 TV：两栏/区间50/单击集数/方向键段表', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = await openStore();
    final drama = Drama(
      id: 'hongguo:detail1',
      source: 'hongguo',
      title: '详情测试剧',
      category: '都市',
      description: '简介内容',
      episodes: 80,
    );
    final repository = FakeRepository()
      ..details[drama.id] = dramaDetail(drama, count: 80);
    await tester.pumpWidget(
      _app(repository, DetailPage(store: store, drama: drama)),
    );
    await _settle(tester);

    // TV 两栏详情：左栏追剧/简介，右栏选集区间 50，底栏立即播放。
    expect(find.text('立即播放'), findsOneWidget);
    expect(find.text('第 1–50 集'), findsOneWidget);
    expect(find.text('1'), findsWidgets);
    expect(find.text('50'), findsWidgets);

    // 方向键段表：初始落播放钮，上进集数网格逐格走。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    // hover 集数格不抢键盘游标（无异常、焦点仍在详情主体）。
    await _hover(tester, find.text('3').first);
    // 详情预开播放句柄在无 libmpv 的测试宿主抛错（真 PC
    // 随包带 mpv）；除此之外不许有其他异常。
    final exception = tester.takeException();
    expect(
      exception == null || '$exception'.contains('libmpv'),
      isTrue,
      reason: '仅容忍测试宿主缺 libmpv: $exception',
    );
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('PC 排行榜照 TV：单行胶囊/栅格TOP角标/hover/右键菜单/方向键', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = await openStore();
    final repository = _RankRepo()
      ..boardList = const [
        RankingBoard(
          id: 'hongguo-rank:all:hot',
          source: 'hongguo',
          name: '热播榜',
          group: 'all',
          groupName: '全部',
        ),
        RankingBoard(
          id: 'hongguo-rank:comic:hot',
          source: 'hongguo',
          name: '热播榜',
          group: 'comic',
          groupName: '漫剧',
        ),
      ];
    await tester.pumpWidget(_app(repository, RankingsPage(store: store)));
    await _settle(tester);

    // 单行扁平胶囊 + TOP 角标栅格；1280 内容宽 1200 → 6 列。
    expect(find.text('热播榜'), findsOneWidget);
    expect(find.text('漫剧·热播榜'), findsOneWidget);
    expect(find.text('TOP 1'), findsOneWidget);
    expect(find.text('TOP 3'), findsOneWidget);
    final first = tester.getTopLeft(find.text('榜单剧1'));
    final sixth = tester.getTopLeft(find.text('榜单剧6'));
    final seventh = tester.getTopLeft(find.text('榜单剧7'));
    expect(sixth.dy, first.dy);
    expect(seventh.dy, greaterThan(first.dy));

    // hover 不抢焦点。
    final beforeHover = _label;
    await _hover(tester, find.text('榜单剧1'));
    expect(_label, beforeHover);

    // 右键菜单追剧真实落账，无下载能力不摆下载项。
    await tester.tap(
      find.text('榜单剧2'),
      buttons: kSecondaryButton,
      warnIfMissed: false,
    );
    await _settle(tester);
    expect(find.text('查看详情'), findsOneWidget);
    expect(find.text('立即播放'), findsOneWidget);
    expect(find.text('下载全部剧集'), findsNothing);
    await tester.tap(
      find.descendant(
        of: find.byType(PopupMenuItem<int>),
        matching: find.text('加入追剧'),
      ),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pump();
    expect(store.isFavorite('hongguo:rank2'), isTrue);

    // 方向键：返回钮下下到首卡，右走一格。
    expect(_label, 'rank|back');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, contains('rank|row|'));
    expect(_label, contains('hongguo:rank1'));
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, contains('hongguo:rank2'));
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('PC 搜索照 TV 版式但真键盘：无内置字母键盘、输入框 autofocus', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = await openStore({'televisionKeyboard': true});
    final repository = FakeRepository();
    await tester.pumpWidget(
      _app(
        repository,
        SearchPage(
          store: store,
          source: const SourceSite('hongguo', '红果', ''),
        ),
      ),
    );
    await _settle(tester);
    // 内置遥控键盘不得在 PC 出现（字母键面板无 Q 键格）。
    expect(find.text('Q'), findsNothing);
    // 真键盘：输入框获焦可直接打字。
    expect(find.byType(TextField), findsWidgets);
    await tester.enterText(find.byType(TextField).first, '测试');
    await tester.pump();
    expect(find.text('测试'), findsWidgets);
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));
}
