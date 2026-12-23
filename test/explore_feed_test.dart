import 'package:duanju_app/explore_feed.dart';
import 'package:duanju_app/local_store.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/ranking_models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';
import 'support/source_fixture.dart';

Future<ExploreFeed> _open(
  FakeRepository repository, [
  Future<void> Function(LocalStore store)? prepare,
  Map<String, Object> initial = const {},
]) async {
  final store = await openStore(initial);
  await prepare?.call(store);
  final explore = ExploreFeed(repository, store);
  addTearDown(explore.dispose);
  await pumpEventQueue();
  return explore;
}

List<String> _titles(ExploreFeed explore) => [
  for (final item in explore.items) item.title,
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('hongguo opens on picks with the first one featured', () async {
    final explore = await _open(FakeRepository());
    expect(explore.source?.id, 'hongguo');
    expect(
      [for (final tab in explore.tabs) tab.id],
      [recommendTab.id, '', 'short_play', 'local:未分类'],
    );
    expect(explore.recommending, isTrue);
    expect(explore.featured?.title, '推荐剧一');
    // 顶部轮播最多 5 张：fake 只有 3 条，全进轮播，
    // 下方网格不再重复展示（items 已扣除轮播位）。
    expect(
      [for (final item in explore.featureds) item.title],
      ['推荐剧一', '推荐剧二', '推荐剧三'],
    );
    expect(_titles(explore), isEmpty);
  });

  test('recent watching takes the lead on the first tab only', () async {
    final explore = await _open(
      FakeRepository(),
      (store) => store.saveWatch(watching(drama('w'), episode: 4)),
    );
    expect(explore.resume?.episode, 4);
    expect(explore.featured, isNull);
    expect(_titles(explore), ['推荐剧一', '推荐剧二', '推荐剧三']);

    explore.select('short_play');
    await pumpEventQueue();
    expect(explore.resume, isNull);
    expect(_titles(explore), ['分类short_play']);
  });

  test('disabling explore banner hides resume and featured cards', () async {
    final explore = await _open(FakeRepository(), (store) async {
      await store.setExploreBanner(false);
      await store.saveWatch(watching(drama('w'), episode: 4));
    });
    expect(explore.resume, isNull);
    expect(explore.featured, isNull);
    expect(_titles(explore), ['推荐剧一', '推荐剧二', '推荐剧三']);

    await explore.store.setExploreBanner(true);
    expect(explore.resume?.episode, 4);

    await explore.store.clearHistory();
    expect(explore.featured?.title, '推荐剧一');
    expect(_titles(explore), isEmpty);

    await explore.store.setExploreBanner(false);
    expect(explore.featured, isNull);
    expect(_titles(explore), ['推荐剧一', '推荐剧二', '推荐剧三']);
  });

  test(
    'a visited tab comes back with its list, without asking again',
    () async {
      final repository = FakeRepository();
      final explore = await _open(repository);
      final picks = explore.feed;
      final requests = repository.recommendRequests.length;

      explore.select('short_play');
      await pumpEventQueue();
      expect(_titles(explore), ['分类short_play']);

      explore.select(recommendTab.id);
      expect(explore.feed, same(picks));
      expect(explore.featured?.title, '推荐剧一');
      expect(_titles(explore), isEmpty);
      await pumpEventQueue();
      expect(repository.recommendRequests.length, requests);
    },
  );

  test('refresh forces the current tab only', () async {
    final repository = FakeRepository();
    final explore = await _open(repository);
    await explore.refresh();
    expect(repository.recommendRequests.last, (more: false, force: true));

    explore.select('short_play');
    await pumpEventQueue();
    await explore.refresh();
    expect(
      repository.catalogRequests.where((request) => request.endsWith('!')),
      ['hongguo|short_play||1!'],
    );
  });

  test(
    'neighbors of a loaded tab are fetched ahead on their own lane',
    () async {
      final repository = FakeRepository();
      final explore = await _open(repository);
      // 预取左右各 2 个邻 tab：全部与真人剧都已提前拉好。
      expect(repository.catalogRequests, [
        'hongguo|||1',
        'hongguo|short_play||1',
      ]);

      explore.select('');
      expect(explore.feed!.loading, isFalse);
      expect(_titles(explore), ['分类']);
      await pumpEventQueue();
      // 切到全部后邻 tab 都已预取过，不再重复请求。
      expect(repository.catalogRequests, [
        'hongguo|||1',
        'hongguo|short_play||1',
      ]);
      expect(repository.catalogLanes, ['ahead', 'ahead']);
    },
  );

  test('ranking boards follow major categories, with their ranks', () async {
    final repository = FakeRepository()
      ..boardList = const [
        RankingBoard(id: 'hongguo-hot', source: 'hongguo', name: '总热播榜'),
        RankingBoard(id: 'huangdou-all', source: 'huangdou', name: '总榜'),
      ];
    final explore = await _open(repository);
    final tabs = explore.tabs;
    // 官方层级：大类（全部/真人剧）在前、榜单居中、本地分类后置。
    expect(
      [for (final tab in tabs) tab.name],
      ['推荐', '全部', '真人剧', '总热播榜', '未分类'],
    );
    expect(explore.resume, isNull);

    explore.select(tabs[3].id);
    await pumpEventQueue();
    expect(explore.featured, isNull);
    expect(_titles(explore), ['hongguo-hot第1名', 'hongguo-hot第2名']);
    await explore.feed!.loadMore();
    expect(
      [for (final item in explore.items) explore.rankOf(item)],
      [1, 2, 3, 4],
    );
    await explore.refresh();
    expect(repository.rankingRequests, [
      'hongguo-hot|1',
      'hongguo-hot|2',
      'hongguo-hot|1!',
    ]);

    explore.select('short_play');
    await pumpEventQueue();
    expect(explore.rankOf(explore.items.single), isNull);
  });

  test(
    'grouped ranking tabs hide legacy and prefix group names, ids unchanged',
    () async {
      RankingBoard board(
        String id,
        String name,
        String group,
        String groupName,
      ) => RankingBoard(
        id: id,
        source: 'hongguo',
        name: name,
        group: group,
        groupName: groupName,
      );
      final repository = FakeRepository()
        ..boardList = [
          // 声明顺序交错且真人组在前：全部组仍裸名排榜单段首，
          // 其他组带组名前缀，组内保声明序；legacy 总热播榜
          // 与分组热播榜重复，必须隐藏。
          board('hongguo-rank:human:human_hot_play', '热播榜', 'human', '真人剧'),
          board('hongguo-rank:all:ranklist_hot_sc', '推荐榜', 'all', '全部'),
          board('hongguo-rank:human:human_hot_sc', '推荐榜', 'human', '真人剧'),
          board('hongguo-rank:all:ranklist_hot_play_sc', '热播榜', 'all', '全部'),
          board('hongguo-hot', '总热播榜', 'legacy', '热播'),
        ];
      final explore = await _open(repository);
      final tabs = explore.tabs;
      // 大类在前、榜单居中（同名榜靠组名前缀去重、legacy
      // 不占位）、本地分类后置，入口一个不丢。
      expect(
        [for (final tab in tabs) tab.name],
        ['推荐', '全部', '真人剧', '推荐榜', '热播榜', '真人剧·热播榜', '真人剧·推荐榜', '未分类'],
      );
      // tab id 不随改名/重排变化，仍是 app:rank:<board.id>。
      expect(
        [for (final tab in tabs) tab.id],
        [
          recommendTab.id,
          '',
          'short_play',
          'app:rank:hongguo-rank:all:ranklist_hot_sc',
          'app:rank:hongguo-rank:all:ranklist_hot_play_sc',
          'app:rank:hongguo-rank:human:human_hot_play',
          'app:rank:hongguo-rank:human:human_hot_sc',
          'local:未分类',
        ],
      );
      expect(tabs.any((tab) => tab.id == 'app:rank:hongguo-hot'), isFalse);

      // 改名后选中仍按 id 对回原榜单，名次照常。
      explore.select('app:rank:hongguo-rank:human:human_hot_play');
      await pumpEventQueue();
      expect(explore.tab.name, '真人剧·热播榜');
      expect(_titles(explore), [
        'hongguo-rank:human:human_hot_play第1名',
        'hongguo-rank:human:human_hot_play第2名',
      ]);
      expect([for (final item in explore.items) explore.rankOf(item)], [1, 2]);
      expect(
        repository.rankingRequests,
        contains('hongguo-rank:human:human_hot_play|1'),
      );
    },
  );

  test('legacy-only boards keep their tab without a group prefix', () async {
    final repository = FakeRepository()
      ..boardList = const [
        RankingBoard(
          id: 'hongguo-hot',
          source: 'hongguo',
          name: '总热播榜',
          group: 'legacy',
          groupName: '热播',
        ),
      ];
    final explore = await _open(repository);
    // 没有真实分组榜时 legacy 是唯一榜单入口，不能隐藏成死路。
    expect(
      [for (final tab in explore.tabs) tab.name],
      ['推荐', '全部', '真人剧', '总热播榜', '未分类'],
    );
    expect(explore.tabs[3].id, 'app:rank:hongguo-hot');
  });

  test('character board excluded from explore tabs, series kept', () async {
    final repository = FakeRepository()
      ..boardList = const [
        RankingBoard(
          id: 'hongguo-rank:all:ranklist_hot_play_sc',
          source: 'hongguo',
          name: '热播榜',
          group: 'all',
          groupName: '全部',
        ),
        RankingBoard(
          id: 'hongguo-rank:series_album:series_album_new_rank',
          source: 'hongguo',
          name: '新季榜',
          group: 'series_album',
          groupName: '系列剧',
        ),
        RankingBoard(
          id: 'hongguo-rank:character:starlight',
          source: 'hongguo',
          name: '星光榜',
          group: 'character',
          groupName: '角色',
        ),
      ];
    final explore = await _open(repository);
    // 角色榜行是角色不是剧集，发现页 tab 排除（只在
    // 排行榜页展示）；系列剧榜照常进 tab。
    expect(
      explore.tabs.any(
        (tab) => tab.id == 'app:rank:hongguo-rank:character:starlight',
      ),
      isFalse,
    );
    expect(
      explore.tabs.any(
        (tab) =>
            tab.id == 'app:rank:hongguo-rank:series_album:series_album_new_rank',
      ),
      isTrue,
    );
  });

  test('tabs follow official hierarchy: majors, boards, then topics', () async {
    final repository = FakeRepository()
      // 站源声明交错：题材（tag:）夹在大类中间，tabs 仍按
      // 大类→榜单→题材三段整理，段内保声明序、不删入口。
      ..categoryList = const [
        CatalogCategory.all,
        CatalogCategory('tag:cate_96', '甜宠'),
        CatalogCategory('series', '系列'),
        CatalogCategory('comic', '漫剧'),
        CatalogCategory('tag:cate_1', '都市'),
        CatalogCategory('short_play', '真人剧'),
        CatalogCategory('ai', 'AI剧'),
        CatalogCategory('role', '角色'),
      ]
      ..boardList = const [
        RankingBoard(
          id: 'hongguo-rank:all:ranklist_hot_sc',
          source: 'hongguo',
          name: '推荐榜',
          group: 'all',
          groupName: '全部',
        ),
        RankingBoard(
          id: 'hongguo-rank:all:ranklist_hot_play_sc',
          source: 'hongguo',
          name: '热播榜',
          group: 'all',
          groupName: '全部',
        ),
        RankingBoard(
          id: 'hongguo-rank:comic:comic_hot_play',
          source: 'hongguo',
          name: '热播榜',
          group: 'comic',
          groupName: '漫剧',
        ),
        RankingBoard(
          id: 'hongguo-hot',
          source: 'hongguo',
          name: '总热播榜',
          group: 'legacy',
          groupName: '热播',
        ),
      ];
    final explore = await _open(repository);
    expect(
      [for (final tab in explore.tabs) tab.name],
      [
        '推荐',
        // 大类在前（官方：全部/系列/漫剧/真人/AI/角色）。
        '全部',
        '系列',
        '漫剧',
        '真人剧',
        'AI 剧',
        '角色',
        // 榜单居中：全部组裸名、其他组带组名、legacy 隐藏。
        '推荐榜',
        '热播榜',
        '漫剧·热播榜',
        // 题材后置。
        '甜宠',
        '都市',
      ],
    );
    expect(
      [for (final tab in explore.tabs) tab.id],
      [
        recommendTab.id,
        '',
        'series',
        'comic',
        'short_play',
        'ai',
        'role',
        'app:rank:hongguo-rank:all:ranklist_hot_sc',
        'app:rank:hongguo-rank:all:ranklist_hot_play_sc',
        'app:rank:hongguo-rank:comic:comic_hot_play',
        'tag:cate_96',
        'tag:cate_1',
      ],
    );
  });

  test('turning the source off moves on, then back when it returns', () async {
    late LocalStore store;
    // 关红果只在变身+载入配置后允许（零配置默认只红果、
    // 不能关成无站源死路）。
    final explore = await _open(FakeRepository(), (value) async {
      store = value;
    }, {'transformed': true, 'configLoaded': true});
    await store.setSourceEnabled('hongguo', false);
    await pumpEventQueue();
    expect(explore.source?.id, allSourcesEnabled ? 'hanxiaoquan' : null);
    expect(explore.feed == null, !allSourcesEnabled);

    await store.setSourceEnabled('hongguo', true);
    await pumpEventQueue();
    expect(explore.source?.id, 'hongguo');
    expect(explore.featured?.title, '推荐剧一');
  });

  test('loaded and updated dramas refresh saved records', () async {
    final repository = FakeRepository();
    late LocalStore store;
    final explore = await _open(repository, (value) async {
      store = value;
      await store.toggleFavorite(drama('r1', title: '旧名'));
    });
    expect(store.favorites.single.title, '推荐剧一');

    repository.catalogUpdates.publish(drama('r2', title: '新名'));
    await pumpEventQueue();
    expect(
      [for (final item in explore.featureds) item.title],
      ['推荐剧一', '新名', '推荐剧三'],
    );
  });

  test(
    'switching sources does not reuse cached resume from another source',
    () async {
      if (!allSourcesEnabled) return;
      late LocalStore store;
      // 非红果站源须变身+载入配置后才可切换（零配置只红果）。
      final explore = await _open(FakeRepository(), (value) async {
        store = value;
        await store.setSource('hanxiaoquan');
        await store.saveWatch(
          watching(drama('h1', source: 'hanxiaoquan'), episode: 3),
        );
      }, {'transformed': true, 'configLoaded': true});
      expect(explore.source?.id, 'hanxiaoquan');
      expect(explore.resume?.drama.source, 'hanxiaoquan');

      await store.setSource('guipian');
      await pumpEventQueue();
      expect(explore.source?.id, 'guipian');
      expect(explore.resume, isNull);
    },
  );
}
