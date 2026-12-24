import 'package:duanju_app/ui/app.dart';
import 'package:duanju_app/ui/follow/follow_page.dart';
import 'package:duanju_app/ui/history/history_page.dart';
import 'package:duanju_app/ui/mine/mine_page.dart';
import 'package:duanju_app/ui/search/search_page.dart';
import 'package:duanju_app/ui/settings/settings_page.dart';
import 'package:duanju_app/ui/shell/app_shell.dart';
import 'package:duanju_app/ui/terms_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// 防回归：2.5.55 顶/底栏常驻锁定误删自动隐藏后，追剧批量
/// 「取消追剧」被悬浮底栏+系统导航遮挡只露上半截。批量选择
/// 场景底栏必须让位隐藏，操作按钮完整落在系统安全区上方
/// 且可点；退出批量后底栏恢复。历史批量同口径。
void main() {
  testWidgets('追剧/历史批量选择时底栏让位，操作按钮完整可见可点', (tester) async {
    const screen = Size(390, 844);
    const systemBottom = 48.0; // 虚拟键高度，手势条同理只小不大
    tester.view.physicalSize = screen;
    tester.view.devicePixelRatio = 1.0;
    tester.view.padding = const FakeViewPadding(top: 24, bottom: systemBottom);
    tester.view.viewPadding = const FakeViewPadding(
      top: 24,
      bottom: systemBottom,
    );
    addTearDown(tester.view.reset);

    final store = await openStore();
    await store.setAcceptedTerms(termsVersion);
    for (var i = 0; i < 3; i++) {
      await store.toggleFavorite(drama('f$i', title: '追剧短剧$i'));
      await store.saveWatch(
        watching(drama('h$i', title: '历史短剧$i'), episode: 3),
        quiet: true,
      );
    }

    await tester.pumpWidget(
      DuanjuApp(repository: FakeRepository(), store: store),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    final tabBar = find.byKey(const ValueKey('shell-tab-bar'));
    expect(tabBar, findsOneWidget);
    expect(tester.getSize(tabBar).height, greaterThan(60));

    void expectBatchBarFullyVisible(Finder bar) {
      expect(bar, findsOneWidget);
      final rect = tester.getRect(bar);
      expect(rect.height, 48);
      // 按钮底边在系统导航上方并留 12dp 边距，不被遮挡。
      expect(
        rect.bottom,
        lessThanOrEqualTo(screen.height - systemBottom - 12 + 0.5),
      );
      expect(rect.top, greaterThanOrEqualTo(0));
      // 悬浮底栏已让位收拢，不压操作栏。
      expect(tester.getSize(tabBar).height, 0);
    }

    // 追剧批量：头部批量钮进入选择再点选（312长按改直删）。
    await tester.tap(find.byKey(const ValueKey('nav-follow')));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byTooltip('批量取消追剧'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(
      find.descendant(
        of: find.byType(FollowPage),
        matching: find.text('追剧短剧0'),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expectBatchBarFullyVisible(find.byKey(const ValueKey('follow-batch-bar')));

    // 按钮真可点：单部取消追剧不再弹确认，直接取消 +
    // SnackBar 撤销（傻瓜化 P0）；点撤销原样恢复。
    await tester.tap(
      find.descendant(of: find.byType(FollowPage), matching: find.text('取消追剧')),
    );
    await tester.pump(const Duration(milliseconds: 400));
    // 删除走真实落盘队列，须给真实异步时间再断言。
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('取消追剧 1 部？'), findsNothing);
    expect(store.isFavorite('hongguo:f0'), isFalse);
    expect(find.text('撤销'), findsOneWidget);
    await tester.tap(find.text('撤销'));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(store.isFavorite('hongguo:f0'), isTrue);

    // 单条操作后已退出批量，底栏恢复常驻。让位同步在帧后、
    // 恢复动画下一帧才起步，须先 pump 两帧再推进动画时长。
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('follow-batch-bar')), findsNothing);
    expect(tester.getSize(tabBar).height, greaterThan(60));

    // 历史批量同口径。
    await tester.tap(find.byKey(const ValueKey('nav-history')));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(
      find.descendant(
        of: find.byType(HistoryPage),
        matching: find.text('批量删除'),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(
      find.descendant(
        of: find.byType(HistoryPage),
        matching: find.text('历史短剧0'),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expectBatchBarFullyVisible(find.byKey(const ValueKey('history-batch-bar')));
    await tester.tap(
      find.descendant(of: find.byType(HistoryPage), matching: find.text('删除')),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pump(const Duration(milliseconds: 400));
    // 单条历史删除同样直接删 + 撤销，不弹确认。
    expect(find.text('删除 1 条观看记录？'), findsNothing);
    expect(store.watched('hongguo:h0'), isNull);
    expect(find.text('撤销'), findsOneWidget);
    await tester.tap(find.text('撤销'));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(store.watched('hongguo:h0')?.episode, 3);
    // 同上：帧后同步+动画起始帧，再推进时长。
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.getSize(tabBar).height, greaterThan(60));

    // 设置主页面底栏常驻；进设置子页走根路由整屏覆盖底栏。
    await tester.tap(find.byKey(const ValueKey('nav-mine')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.getSize(tabBar).height, greaterThan(60));
    // 组标题与入口同名，取入口行（最后一个）。
    final settingsEntry = find
        .descendant(of: find.byType(MinePage), matching: find.text('设置'))
        .last;
    await tester.scrollUntilVisible(
      settingsEntry,
      200,
      scrollable: find.descendant(
        of: find.byType(MinePage),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(settingsEntry);
    // 子页转场须先 pump 一帧起步，再推进时长（只 pump 一次
    // 600ms 时页面尚未构建）。返回钮是自定义 BarButton，
    // pageBack 找不到，按 tooltip 点。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(SettingsPage), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byType(SettingsPage),
        matching: find.byTooltip('返回'),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(SettingsPage), findsNothing);
    expect(tester.getSize(tabBar).height, greaterThan(60));

    // 发现主页面底栏常驻；搜索子页整屏覆盖，返回后恢复。
    await tester.tap(find.byKey(const ValueKey('nav-explore')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.getSize(tabBar).height, greaterThan(60));
    await tester.tap(find.byKey(const ValueKey('nav-search')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(SearchPage), findsOneWidget);
    // 返回钮 tooltip 已本地化，pageBack 按 'Back' 找不到。
    await tester.tap(
      find.descendant(
        of: find.byType(SearchPage),
        matching: find.byType(BackButton),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(SearchPage), findsNothing);
    expect(tester.getSize(tabBar).height, greaterThan(60));

    await tester.pump(const Duration(seconds: 3));
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('ShellTabBar 让位标记按 token 独立进出', (tester) async {
    final notifier = ValueNotifier<Set<Object>>({});
    addTearDown(notifier.dispose);
    late BuildContext pageContext;
    await tester.pumpWidget(
      MaterialApp(
        home: ShellTabBar(
          notifier: notifier,
          child: Builder(
            builder: (context) {
              pageContext = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    final follow = Object();
    final history = Object();
    ShellTabBar.sync(pageContext, follow, true);
    ShellTabBar.sync(pageContext, history, true);
    expect(notifier.value, {follow, history});
    // 一页退出批量不清掉另一页的让位标记。
    ShellTabBar.sync(pageContext, follow, false);
    expect(notifier.value, {history});
    // 重复同步不发多余通知（值不变）。
    final before = notifier.value;
    ShellTabBar.sync(pageContext, history, true);
    expect(identical(notifier.value, before), isTrue);
    ShellTabBar.sync(pageContext, history, false);
    expect(notifier.value, isEmpty);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('bottomInsetOf：壳内 viewPadding 被剥时用壳层下传安全区', (tester) async {
    final notifier = ValueNotifier<Set<Object>>({});
    addTearDown(notifier.dispose);
    double? inset;
    Widget app({required bool shell, required double own}) => MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(viewPadding: EdgeInsets.only(bottom: own)),
        child: shell
            ? ShellTabBar(
                notifier: notifier,
                systemBottomInset: 48,
                child: Builder(
                  builder: (context) {
                    inset = ShellTabBar.bottomInsetOf(context);
                    return const SizedBox.shrink();
                  },
                ),
              )
            : Builder(
                builder: (context) {
                  inset = ShellTabBar.bottomInsetOf(context);
                  return const SizedBox.shrink();
                },
              ),
      ),
    );
    // 壳内 viewPadding.bottom 被剥成 0：虚拟键 48 必须补回来，
    // 否则追剧/历史/我的列表末行被悬浮底栏压住。
    await tester.pumpWidget(app(shell: true, own: 0));
    expect(inset, 48);
    // 壳层与自身都有值时取大不叠加，同一安全区只算一次。
    await tester.pumpWidget(app(shell: true, own: 30));
    expect(inset, 48);
    // 非根页无壳层祖先：用自身 viewPadding。
    await tester.pumpWidget(app(shell: false, own: 30));
    expect(inset, 30);
  }, timeout: const Timeout(Duration(seconds: 90)));
}
