import 'dart:async';

import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/local_store.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/ranking_models.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/ranking/ranking_page.dart';
import 'package:duanju_app/ui/search/search_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';
import 'support/source_fixture.dart';

RankingBoard _board(
  String group,
  String groupName,
  String name, {
  String source = 'hongguo',
}) => RankingBoard(
      id: '$source-rank:$group:$name',
      source: source,
      name: name,
      group: group,
      groupName: groupName,
    );

class _RankingRepository extends FakeRepository {
  int itemCount = 3;
  final requests = <String>[];

  /// 在途请求闸门：切源弃旧用例里让旧源榜单迟到。
  Completer<void>? gate;
  String? gateSource;

  @override
  Future<RankingPage> rankings(
    RankingBoard board, {
    int page = 1,
    bool force = false,
  }) async {
    requests.add('${board.id}|$page');
    if (gate != null && board.source == gateSource) await gate!.future;
    if (board.name == '坏榜') throw AppFailure('榜单接口挂了');
    if (board.name == '空榜') {
      return RankingPage(items: const [], page: page, hasMore: false);
    }
    if (board.group == 'character') {
      return RankingPage(
        items: const [
          RankingItem(
            1,
            null,
            character: RankingCharacter(
              id: '1215418799502275',
              name: '独孤求败',
              dynamicText: '2小时前发布：我的隐藏技能之滑雪！',
              tags: ['近期翻牌6次', '近期发表动态4条'],
            ),
            metric: '5050万星光',
            metricType: 'starlight',
          ),
        ],
        page: page,
        hasMore: false,
      );
    }
    final start = page == 1 ? 1 : itemCount + 1;
    final count = page == 1 ? itemCount : 5;
    return RankingPage(
      items: [
        for (var i = 0; i < count; i++)
          RankingItem(
            start + i,
            Drama(
              id: '${board.source}:${board.id}-${start + i}',
              source: board.source,
              title: '${board.groupName}${board.name}第${start + i}名',
              category: '真人剧',
              episodes: 80,
            ),
          ),
      ],
      page: page,
      hasMore: page < 2,
    );
  }
}

Widget _app(
  _RankingRepository repository,
  LocalStore store, {
  FormFactor formFactor = FormFactor.phone,
  String? initialBoardId,
}) => AppScope(
  repository: repository,
  formFactor: formFactor,
  child: MaterialApp(
    home: RankingsPage(store: store, initialBoardId: initialBoardId),
  ),
);

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump();
}

/// 内容左右滑切榜：fling 后等分页落定 + 胶囊滚入动画。
Future<void> _swipePage(WidgetTester tester, double dx) async {
  await tester.fling(find.byType(PageView), Offset(dx, 0), 1000);
  // PageScrollPhysics 弹簧落定是渐近的，单帧跳 650ms 时页码
  // 可能还没贴齐目标页（邻页文字仍在屏外不可命中）；分帧泵
  // 足够时长等弹簧真正停稳再断言。
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  await tester.pump();
}

/// 当前可见榜单的纵向列表（邻页列表在屏外不可命中）。
Finder _visibleList() => find
    .byWidgetPredicate(
      (widget) =>
          widget is ListView && widget.scrollDirection == Axis.vertical,
    )
    .hitTestable();

void main() {
  testWidgets('点胶囊与左右滑只切第二级榜单，切组停同名榜/第一榜', (tester) async {
    final repository = _RankingRepository()
      ..boardList = [
        _board('all', '全部', '热播'),
        _board('all', '全部', '新剧'),
        _board('all', '全部', '热搜'),
        _board('human', '真人', '热播'),
        _board('human', '真人', '新剧'),
      ];
    final store = await openStore();
    await tester.pumpWidget(_app(repository, store));
    await _settle(tester);
    expect(find.byType(PageView), findsOneWidget);
    expect(find.text('全部热播第1名').hitTestable(), findsOneWidget);

    // 点胶囊跨榜 animateToPage，途经的新剧榜不误拉。
    await tester.tap(find.text('热搜'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 650));
    await tester.pump();
    expect(find.text('全部热搜第1名').hitTestable(), findsOneWidget);
    expect(repository.requests.where((r) => r.contains(':新剧|')), isEmpty);

    // 左右滑切榜，第一级内容组不动。
    await _swipePage(tester, 500);
    expect(find.text('全部新剧第1名').hitTestable(), findsOneWidget);
    await _swipePage(tester, -500);
    expect(find.text('全部热搜第1名').hitTestable(), findsOneWidget);
    // 末榜再左滑不越界。
    await _swipePage(tester, -500);
    expect(find.text('全部热搜第1名').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 切内容组：真人组没有热搜，落第一榜热播，分页直接跳页。
    await tester.tap(find.text('真人'));
    await _settle(tester);
    expect(find.text('真人热播第1名').hitTestable(), findsOneWidget);
    // 切回全部组停在同名热播榜。
    await tester.tap(find.text('全部'));
    await _settle(tester);
    expect(find.text('全部热播第1名').hitTestable(), findsOneWidget);
  },
    // testWidgets 默认超时 10 分钟且 --timeout 压不住，显式封顶 90 秒防挂死拖整步。
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets('切榜回顶：滚过的榜滑走再回来从榜首看，触底独立翻页', (tester) async {
    final repository = _RankingRepository()
      ..itemCount = 30
      ..boardList = [
        _board('all', '全部', '热播'),
        _board('all', '全部', '新剧'),
      ];
    final store = await openStore();
    await tester.pumpWidget(_app(repository, store));
    await _settle(tester);
    expect(find.text('全部热播第1名').hitTestable(), findsOneWidget);

    // 热播榜滚下去，榜首离开屏幕。
    await tester.drag(_visibleList(), const Offset(0, -1200));
    await _settle(tester);
    expect(find.text('全部热播第1名').hitTestable(), findsNothing);

    // 点胶囊切到新剧：从榜首看。
    await tester.tap(find.text('新剧'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 650));
    await tester.pump();
    expect(find.text('全部新剧第1名').hitTestable(), findsOneWidget);

    // 滑回热播：已回顶，不停在刚才滚到的位置。
    await _swipePage(tester, 500);
    expect(find.text('全部热播第1名').hitTestable(), findsOneWidget);

    // 触底只给当前榜翻第二页并追加。
    for (var i = 0; i < 6; i++) {
      await tester.drag(_visibleList(), const Offset(0, -2000));
      await _settle(tester);
      if (repository.requests.contains('hongguo-rank:all:热播|2')) break;
    }
    expect(repository.requests, contains('hongguo-rank:all:热播|2'));
    expect(
      repository.requests.where((r) => r.endsWith('|2')),
      everyElement(contains('热播')),
    );
  },
    // testWidgets 默认超时 10 分钟且 --timeout 压不住，显式封顶 90 秒防挂死拖整步。
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets('空榜与坏榜进分页器，状态页上仍可左右滑走', (tester) async {
    final repository = _RankingRepository()
      ..boardList = [
        _board('all', '全部', '热播'),
        _board('all', '全部', '空榜'),
        _board('all', '全部', '坏榜'),
      ];
    final store = await openStore();
    await tester.pumpWidget(_app(repository, store));
    await _settle(tester);
    expect(find.text('全部热播第1名').hitTestable(), findsOneWidget);

    await _swipePage(tester, -500);
    expect(find.text('这个榜单还没有内容').hitTestable(), findsOneWidget);

    await _swipePage(tester, -500);
    expect(find.text('榜单加载失败').hitTestable(), findsOneWidget);
    expect(find.text('重试').hitTestable(), findsOneWidget);
    // 坏榜只请求一次，不自动重试打转。
    expect(repository.requests.where((r) => r.contains('坏榜')), hasLength(1));

    await _swipePage(tester, 500);
    expect(find.text('这个榜单还没有内容').hitTestable(), findsOneWidget);
    await _swipePage(tester, 500);
    expect(find.text('全部热播第1名').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  },
    // testWidgets 默认超时 10 分钟且 --timeout 压不住，显式封顶 90 秒防挂死拖整步。
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets('窄屏多榜：滑到末榜时选中胶囊自动滚入可见', (tester) async {
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const names = [
      '推荐榜',
      '热播榜',
      '臻果榜',
      '预约榜',
      '新剧榜',
      '热搜榜',
      '追更榜',
      '必看榜',
      '收藏榜',
    ];
    final repository = _RankingRepository()
      ..boardList = [for (final name in names) _board('all', '全部', name)];
    final store = await openStore();
    await tester.pumpWidget(_app(repository, store));
    await _settle(tester);

    for (var i = 0; i < names.length - 1; i++) {
      await _swipePage(tester, -500);
    }
    expect(find.text('全部收藏榜第1名').hitTestable(), findsOneWidget);
    final chipCenter = tester.getCenter(find.text('收藏榜'));
    expect(chipCenter.dx, inInclusiveRange(0, 360));
    expect(tester.takeException(), isNull);
  },
    // testWidgets 默认超时 10 分钟且 --timeout 压不住，显式封顶 90 秒防挂死拖整步。
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets('切组跳页与连点胶囊后守卫不残留，手指滑切照常', (tester) async {
    final repository = _RankingRepository()
      ..boardList = [
        _board('all', '全部', '热播'),
        _board('all', '全部', '新剧'),
        _board('all', '全部', '热搜'),
        _board('human', '真人', '热播'),
        _board('human', '真人', '新剧'),
        _board('human', '真人', '热搜'),
      ];
    final store = await openStore();
    await tester.pumpWidget(_app(repository, store));
    await _settle(tester);
    expect(find.text('全部热播第1名').hitTestable(), findsOneWidget);

    // 连点胶囊：滑向热搜中途改点热播，旧一轮 animate 的
    // 完成释放不能清掉新一轮守卫，最终停在热播。
    await tester.tap(find.text('热搜'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.text('热播'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump();
    expect(find.text('全部热播第1名').hitTestable(), findsOneWidget);
    expect(
      repository.requests.where((r) => r.contains(':新剧|')),
      isEmpty,
      reason: '途经榜不应被误拉',
    );

    // 点到末榜后切组停同名热搜：分页已在目标页，jump
    // 不触发 onPageChanged，守卫也必须按时释放。
    await tester.tap(find.text('热搜'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump();
    expect(find.text('全部热搜第1名').hitTestable(), findsOneWidget);
    await tester.tap(find.text('真人'));
    await _settle(tester);
    expect(find.text('真人热搜第1名').hitTestable(), findsOneWidget);

    // 跳页后手指右滑照常切到新剧，守卫没有卡住滑切。
    await _swipePage(tester, 500);
    expect(find.text('真人新剧第1名').hitTestable(), findsOneWidget);
    // 切回全部组停同名新剧，再左滑到热搜。
    await tester.tap(find.text('全部'));
    await _settle(tester);
    expect(find.text('全部新剧第1名').hitTestable(), findsOneWidget);
    await _swipePage(tester, -500);
    expect(find.text('全部热搜第1名').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  },
    // testWidgets 默认超时 10 分钟且 --timeout 压不住，显式封顶 90 秒防挂死拖整步。
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets('TV 不分页：胶囊点选切榜', (tester) async {
    final repository = _RankingRepository()
      ..boardList = [
        _board('all', '全部', '热播'),
        _board('all', '全部', '新剧'),
      ];
    final store = await openStore();
    await tester.pumpWidget(
      _app(repository, store, formFactor: FormFactor.television),
    );
    await _settle(tester);
    expect(find.byType(PageView), findsNothing);
    expect(find.text('全部热播第1名'), findsOneWidget);
    await tester.tap(find.text('新剧'));
    await _settle(tester);
    expect(find.text('全部新剧第1名'), findsOneWidget);
  },
    // testWidgets 默认超时 10 分钟且 --timeout 压不住，显式封顶 90 秒防挂死拖整步。
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets('TV 非预约行行尾追剧钮可切换，预约榜不重复加钮', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repository = _RankingRepository()
      ..boardList = [
        _board('all', '全部', '热播'),
        const RankingBoard(
          id: 'hongguo-rank:all_subscribe',
          source: 'hongguo',
          name: '预约',
          group: 'all',
          groupName: '全部',
        ),
      ];
    final store = await openStore();
    await tester.pumpWidget(
      _app(repository, store, formFactor: FormFactor.television),
    );
    await _settle(tester);
    // TV 默认栅格：追剧胶囊仅聚焦显形；切列表视图后行尾钮常显可点。
    await tester.tap(find.byIcon(Icons.view_list_rounded));
    await _settle(tester);
    expect(find.text('加入追剧'), findsWidgets);
    await tester.tap(find.text('加入追剧').first);
    await _settle(tester);
    expect(find.text('已追剧'), findsOneWidget);
    expect(store.favorites, isNotEmpty);

    await tester.tap(find.text('预约'));
    await _settle(tester);
    expect(find.text('全部预约第1名'), findsOneWidget);
    expect(find.text('预约'), findsWidgets);
    expect(find.text('加入追剧'), findsNothing);
    expect(find.text('已追剧'), findsNothing);
    await tester.pump(const Duration(seconds: 5));
  },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets('切组停同名远榜时选中胶囊自动滚入可见', (tester) async {
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const others = ['推荐榜', '臻果榜', '预约榜', '新剧榜', '热搜榜', '追更榜', '必看榜', '收藏榜'];
    final repository = _RankingRepository()
      ..boardList = [
        _board('all', '全部', '热播榜'),
        for (final name in others) _board('all', '全部', name),
        for (final name in others) _board('human', '真人', name),
        // 真人组同名热播榜在末位：切组后选中胶囊在屏外远处。
        _board('human', '真人', '热播榜'),
      ];
    final store = await openStore();
    await tester.pumpWidget(_app(repository, store));
    await _settle(tester);
    expect(find.text('全部热播榜第1名').hitTestable(), findsOneWidget);

    await tester.tap(find.text('真人'));
    await _settle(tester);
    // 胶囊滚入动画 220ms 从帧后回调起步，分帧泵等它走完。
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('真人热播榜第1名').hitTestable(), findsOneWidget);
    final chip = tester.getRect(find.text('热播榜'));
    expect(chip.left, greaterThanOrEqualTo(0));
    expect(chip.right, lessThanOrEqualTo(360));
    expect(tester.takeException(), isNull);
  },
    // testWidgets 默认超时 10 分钟且 --timeout 压不住，显式封顶 90 秒防挂死拖整步。
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets('切源弃旧：在途旧源榜单迟到不串到新源', (tester) async {
    if (!allSourcesEnabled) return;
    final repository = _RankingRepository()
      ..boardList = [
        _board('all', '全部', '热播'),
        _board('all', '新源', '热播', source: 'hanxiaoquan'),
      ]
      ..gate = Completer<void>()
      ..gateSource = 'hongguo';
    final store = await openStore({'transformed': true, 'configLoaded': true});
    await tester.pumpWidget(_app(repository, store));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 旧源榜单还在途时切源：按新源重拉并展示新源数据。
    await store.setSource('hanxiaoquan');
    await _settle(tester);
    await _settle(tester);
    expect(find.text('新源热播第1名').hitTestable(), findsOneWidget);

    // 旧源在途请求迟到完成：结果弃掉，不覆盖新源榜单。
    repository.gate!.complete();
    await _settle(tester);
    expect(find.text('新源热播第1名').hitTestable(), findsOneWidget);
    expect(find.text('全部热播第1名'), findsNothing);
    expect(tester.takeException(), isNull);
  },
    // testWidgets 默认超时 10 分钟且 --timeout 压不住，显式封顶 90 秒防挂死拖整步。
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets('指定初始榜：首页热门剧点进落热播榜不落推荐榜', (tester) async {
    final repository = _RankingRepository()
      ..boardList = [
        _board('all', '全部', '推荐榜'),
        _board('all', '全部', '热播榜'),
        _board('human', '真人', '热播榜'),
      ];
    final store = await openStore();
    await tester.pumpWidget(
      _app(repository, store, initialBoardId: 'hongguo-rank:all:热播榜'),
    );
    await _settle(tester);
    expect(find.text('全部热播榜第1名').hitTestable(), findsOneWidget);
    expect(
      repository.requests.where((r) => r.contains('推荐榜')),
      isEmpty,
      reason: '初始落热播榜不应先拉推荐榜',
    );
    expect(tester.takeException(), isNull);
  },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets('角色星光榜行显头像名星光动态，点击相关搜索进搜索页', (tester) async {
    final repository = _RankingRepository()
      ..boardList = [
        _board('all', '全部', '热播'),
        const RankingBoard(
          id: 'hongguo-rank:character:starlight',
          source: 'hongguo',
          name: '星光榜',
          group: 'character',
          groupName: '角色',
        ),
      ];
    final store = await openStore();
    await tester.pumpWidget(
      _app(
        repository,
        store,
        initialBoardId: 'hongguo-rank:character:starlight',
      ),
    );
    await _settle(tester);
    expect(find.text('独孤求败'), findsOneWidget);
    expect(find.text('5050万星光'), findsOneWidget);
    expect(find.textContaining('滑雪'), findsOneWidget);
    expect(find.textContaining('近期翻牌6次'), findsOneWidget);
    // 点击去向标注明示相关搜索，不冒充角色主页。
    expect(find.text('相关搜索'), findsOneWidget);
    await tester.tap(find.text('相关搜索'));
    await _settle(tester);
    expect(find.byType(SearchPage), findsOneWidget);
    final field = tester.widget<TextField>(
      find.descendant(
        of: find.byType(SearchPage),
        matching: find.byType(TextField),
      ),
    );
    expect(field.controller?.text, '独孤求败');
    // 搜索页防抖/建议定时器泵完再收尾。
    await tester.pump(const Duration(seconds: 3));
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('TV 栅格角色卡显星光与相关搜索标注', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repository = _RankingRepository()
      ..boardList = const [
        RankingBoard(
          id: 'hongguo-rank:character:starlight',
          source: 'hongguo',
          name: '星光榜',
          group: 'character',
          groupName: '角色',
        ),
      ];
    final store = await openStore();
    await tester.pumpWidget(
      _app(repository, store, formFactor: FormFactor.television),
    );
    await _settle(tester);
    expect(find.text('独孤求败'), findsOneWidget);
    expect(find.text('5050万星光'), findsOneWidget);
    expect(find.text('相关搜索'), findsOneWidget);
    expect(find.text('TOP 1'), findsOneWidget);
  }, timeout: const Timeout(Duration(seconds: 90)));
}
