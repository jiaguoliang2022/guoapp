import 'package:duanju_app/models.dart';
import 'package:duanju_app/ui/app.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/explore/explore_page.dart';
import 'package:duanju_app/ui/swipe/swipe_feed_page.dart';
import 'package:duanju_app/ui/terms_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';
import 'support/pump_until.dart';

String? _label() => FocusManager.instance.primaryFocus?.debugLabel;

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await tester.pump();
}

class _EmptyRepository extends FakeRepository {
  @override
  CatalogPage pageFor(String source, String category, String query, int page) =>
      CatalogPage(const [], page: page);
}

void main() {
  testWidgets(
    'TV 壳层+首页：侧栏逐格、顶功能区原路回、分类 OK 落首图、追剧钮往返',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final store = (await tester.runAsync(
        () => openStore({}, null, null, false),
      ))!;
      addTearDown(store.dispose);
      await tester.runAsync(() => store.setAcceptedTerms(termsVersion));
      final repository = FakeRepository()
        ..recommended = [
          for (var i = 1; i <= 10; i++) drama('r$i', title: '推荐剧$i'),
        ];
      await tester.pumpWidget(
        DuanjuApp(
          repository: repository,
          store: store,
          television: true,
          touchscreen: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(_label(), 'nav-explore');

      // 侧栏下键逐格七入口：发现→推荐→追剧→历史→我的→
      // 下载→设置（各 1 键，307 历史追剧独立）。
      for (final expected in [
        'side-recommend',
        'nav-follow',
        'nav-history',
        'nav-mine',
        'side-downloads',
        'side-settings',
      ]) {
        await _key(tester, LogicalKeyboardKey.arrowDown);
        expect(_label(), expected);
      }
      // 设置右键进顶功能区首钮，左键原路回设置（各 1 键，
      // 不跳当前 tab 的发现钮）。
      await _key(tester, LogicalKeyboardKey.arrowRight);
      expect(_label(), 'top-source');
      await _key(tester, LogicalKeyboardKey.arrowLeft);
      expect(_label(), 'side-settings');
      // 上键逐格回发现，右进顶功能区、下进分类胶囊。
      for (var i = 0; i < 6; i++) {
        await _key(tester, LogicalKeyboardKey.arrowUp);
      }
      expect(_label(), 'nav-explore');
      await _key(tester, LogicalKeyboardKey.arrowRight);
      expect(_label(), 'top-source');
      await _key(tester, LogicalKeyboardKey.arrowDown);
      await pumpUntil(
        tester,
        () => (_label() ?? '').startsWith('home-category-'),
        reason: '顶功能区下键进分类胶囊',
      );
      // 分类 OK 落栅格第一张图（1 键），上键回胶囊、
      // 下键再进首图。
      await _key(tester, LogicalKeyboardKey.select);
      await pumpUntil(
        tester,
        () => _label() == 'home-grid-first',
        reason: '分类 OK 落栅格第一张图',
      );
      await _key(tester, LogicalKeyboardKey.arrowUp);
      expect(_label(), startsWith('home-category-'));
      await _key(tester, LogicalKeyboardKey.arrowDown);
      await pumpUntil(
        tester,
        () => _label() == 'home-grid-first',
        reason: '分类下键进栅格第一张图',
      );
      // 右移一格、下进追剧钮、上回原卡、左回首图、左回侧栏。
      await _key(tester, LogicalKeyboardKey.arrowRight);
      expect(_label(), startsWith('grid-tile-'));
      final secondTile = _label();
      await _key(tester, LogicalKeyboardKey.arrowDown);
      expect(_label(), 'poster-follow');
      await _key(tester, LogicalKeyboardKey.arrowUp);
      expect(_label(), secondTile);
      await _key(tester, LogicalKeyboardKey.arrowLeft);
      expect(_label(), 'home-grid-first');
      await _key(tester, LogicalKeyboardKey.arrowLeft);
      expect(_label(), 'nav-explore');
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 1));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    'TV 首页空态：分类下键落重试钮、上键回胶囊、重试后还焦',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final store = (await tester.runAsync(
        () => openStore({}, null, null, false),
      ))!;
      addTearDown(store.dispose);
      await tester.runAsync(() => store.setAcceptedTerms(termsVersion));
      final repository = _EmptyRepository()..recommended = const [];
      await tester.pumpWidget(
        DuanjuApp(
          repository: repository,
          store: store,
          television: true,
          touchscreen: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(_label(), 'nav-explore');
      await _key(tester, LogicalKeyboardKey.arrowRight);
      expect(_label(), 'top-source');
      await _key(tester, LogicalKeyboardKey.arrowDown);
      await pumpUntil(
        tester,
        () => (_label() ?? '').startsWith('home-category-'),
        reason: '顶功能区下键进分类胶囊',
      );
      // 空态下键落重试钮（与栅格首图共用节点），上键回胶囊。
      await _key(tester, LogicalKeyboardKey.arrowDown);
      await pumpUntil(
        tester,
        () => _label() == 'home-grid-first',
        reason: '空态分类下键落重试钮',
      );
      expect(find.text('重试'), findsOneWidget);
      await _key(tester, LogicalKeyboardKey.arrowUp);
      expect(_label(), startsWith('home-category-'));
      await _key(tester, LogicalKeyboardKey.arrowDown);
      await pumpUntil(
        tester,
        () => _label() == 'home-grid-first',
        reason: '再次下键落重试钮',
      );
      // OK 重试：转圈替换按钮后仍空，焦点回重试钮不悬空。
      await _key(tester, LogicalKeyboardKey.select);
      await pumpUntil(
        tester,
        () =>
            _label() == 'home-grid-first' &&
            find.text('重试').evaluate().isNotEmpty,
        maxFrames: 60,
        reason: '重试后焦点回重试钮',
      );
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 1));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    'TV 分类页筛选：视觉序分类→筛选→网格，逐区上下各 1 键不颠倒',
    (tester) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final store = (await tester.runAsync(
        () => openStore({}, null, null, false),
      ))!;
      addTearDown(store.dispose);
      await tester.runAsync(() => store.setExploreBanner(false));
      final repository = FakeRepository()
        ..categoryList = const [
          CatalogCategory.all,
          CatalogCategory(
            'short_play',
            '真人剧',
            filters: [
              CategoryFilter('year', '年份', [
                CategoryFilterValue('2026', '2026'),
                CategoryFilterValue('2025', '2025'),
              ]),
              CategoryFilter('area', '地区', [
                CategoryFilterValue('大陆', 'cn'),
                CategoryFilterValue('欧美', 'us'),
              ]),
            ],
          ),
        ];
      await tester.pumpWidget(
        AppScope(
          repository: repository,
          formFactor: FormFactor.television,
          child: MaterialApp(
            home: ExplorePage(store: store, initialTabId: 'short_play'),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      // 视觉序：分类行在筛选行上方、筛选行在网格上方。
      final tabY = tester.getTopLeft(find.text('真人剧').first).dy;
      final filterY = tester.getTopLeft(find.text('年份')).dy;
      final gridY = tester.getTopLeft(find.text('分类short_play')).dy;
      expect(tabY, lessThan(filterY), reason: '分类行应在筛选行上方');
      expect(filterY, lessThan(gridY), reason: '筛选行应在网格上方');
      // 初始落网格首图；上键逐区回：末组筛选→首组筛选→分类行。
      await pumpUntil(
        tester,
        () => _label() == 'explore-first-tile',
        reason: '分类页初始落网格首图',
      );
      await _key(tester, LogicalKeyboardKey.arrowUp);
      expect(_label(), 'explore-filter-area=cn');
      await _key(tester, LogicalKeyboardKey.arrowUp);
      expect(_label(), 'explore-filter-year=2026');
      await _key(tester, LogicalKeyboardKey.arrowUp);
      expect(_label(), 'explore-selected-tab');
      // 下键逐区进：首组筛选→右移一格→末组筛选→网格首图。
      await _key(tester, LogicalKeyboardKey.arrowDown);
      expect(_label(), 'explore-filter-year=2026');
      await _key(tester, LogicalKeyboardKey.arrowRight);
      expect(_label(), 'explore-filter-year=2025');
      await _key(tester, LogicalKeyboardKey.arrowDown);
      expect(_label(), 'explore-filter-area=cn');
      await _key(tester, LogicalKeyboardKey.arrowDown);
      await pumpUntil(
        tester,
        () => _label() == 'explore-first-tile',
        reason: '筛选末组下键进网格首图',
      );
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 1));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    'TV 刷一刷报错区：右键落重试、左右互移、上进胶囊、左进返回、连发下刷',
    (tester) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final store = (await tester.runAsync(
        () => openStore({}, null, null, false),
      ))!;
      addTearDown(store.dispose);
      // 清空假仓储默认推荐：否则 refill 灌池，下一条不保证
      // 是 seed 的另一条。池里只留 seed 两条。
      final repository = FakeRepository()
        ..detailFailure = '加载失败'
        ..recommended = const [];
      await tester.pumpWidget(
        AppScope(
          repository: repository,
          formFactor: FormFactor.television,
          child: MaterialApp(
            home: SwipeFeedPage(
              store: store,
              seed: [drama('a', title: '剧一'), drama('b', title: '剧二')],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(_label(), 'swipe-feed');
      expect(find.text('重试'), findsOneWidget);
      // 推荐池随机序：记下当前条，连发后应换到另一条。
      final firstTitle =
          find.text('剧一').evaluate().isNotEmpty ? '剧一' : '剧二';
      final secondTitle = firstTitle == '剧一' ? '剧二' : '剧一';
      // 报错时右键落重试钮，右移下一条、左回重试。
      await _key(tester, LogicalKeyboardKey.arrowRight);
      expect(_label(), 'swipe-error-retry');
      await _key(tester, LogicalKeyboardKey.arrowRight);
      expect(_label(), 'swipe-error-next');
      await _key(tester, LogicalKeyboardKey.arrowLeft);
      expect(_label(), 'swipe-error-retry');
      // 上键进当前分类胶囊，左键进返回钮，右键回首个胶囊，
      // 下键回喂流。
      await _key(tester, LogicalKeyboardKey.arrowUp);
      expect(_label(), 'swipe-tab-recommend');
      await _key(tester, LogicalKeyboardKey.arrowLeft);
      expect(_label(), 'swipe-back');
      await _key(tester, LogicalKeyboardKey.arrowRight);
      expect(_label(), 'swipe-tab-recommend');
      await _key(tester, LogicalKeyboardKey.arrowDown);
      expect(_label(), 'swipe-feed');
      // 长按连发下键同样刷下一条（确认键连发不重复激活）。
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowDown);
      // 翻页动画 320ms 须逐帧泵：单次 pump(500ms) 只让
      // ticker 在该帧起步、进度仍为 0，页不会换（真机连续
      // 帧无此问题）。分步泵满动画时长。
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.text(secondTitle), findsWidgets);
      expect(_label(), 'swipe-feed');
      // 卸载页面收掉菜单/跳过定时器，不留 pending timer。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
