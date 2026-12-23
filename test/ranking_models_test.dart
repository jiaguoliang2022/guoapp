import 'package:flutter_test/flutter_test.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/ranking_models.dart';

Drama drama(String id, {String heat = ''}) =>
    Drama(id: id, source: 'hongguo', title: '剧$id', heat: heat);

void main() {
  test('两级分组隐藏 legacy 兼容榜，无分组退回单组', () {
    RankingBoard board(String id, String group, String groupName) =>
        RankingBoard(
          id: id,
          source: 'hongguo',
          name: id,
          group: group,
          groupName: groupName,
        );
    final groups = groupRankingBoards([
      board('hongguo-rank:all:ranklist_hot_sc', 'all', '全部'),
      board('hongguo-rank:all:ranklist_subscribe', 'all', '全部'),
      board('hongguo-rank:human:human_hot_play', 'human', '真人剧'),
      board('hongguo-hot', 'legacy', '热播'),
    ]);
    expect(groups.map((g) => g.name), ['全部', '真人剧']);
    expect(groups.first.boards.length, 2);
    expect(groups.expand((g) => g.boards).any((b) => b.isLegacy), isFalse);

    final flat = groupRankingBoards([board('hongguo-hot', 'legacy', '热播')]);
    expect(flat.single.boards.single.id, 'hongguo-hot');
    expect(groupRankingBoards(const []), isEmpty);
  });

  test('预约榜识别与指标口径透传', () {
    const board = RankingBoard(
      id: 'hongguo-rank:comic_series_rank:comic_series_subscribe',
      source: 'hongguo',
      name: '预约榜',
      group: 'comic_series_rank',
      groupName: '漫剧',
    );
    expect(board.isSubscribe, isTrue);
    final item = RankingItem.fromJson({
      'rank': 1,
      'drama': {'id': 'hongguo:1', 'source': 'hongguo', 'title': '待上线剧'},
      'metric': '681.9万人预约 · 预计12月18日上线',
      'metricType': 'expect',
    });
    expect(item.isUpcoming, isTrue);
    expect(item.metric, contains('万人预约'));
    // 旧缓存无 metricType/group 字段不崩。
    final legacy = RankingItem.fromJson({
      'rank': 2,
      'drama': {'id': 'hongguo:2', 'source': 'hongguo', 'title': '旧剧'},
    });
    expect(legacy.metricType, '');
    expect(RankingBoard.fromJson({'id': 'x'}).group, '');
  });

  test('热度万亿换算', () {
    expect(heatValue(drama('1', heat: '7129万')), 71290000);
    expect(heatValue(drama('2', heat: '1.2亿')), 120000000);
    expect(heatValue(drama('3')), 0);
  });

  test('空成功不覆盖旧榜，翻页空页停翻保留', () {
    final current = RankingPage(
      items: [RankingItem(1, drama('1'), metricType: 'expect')],
      page: 1,
      hasMore: true,
    );
    const empty = RankingPage(items: [], page: 1);
    final kept = mergeRankingPage(current, empty, more: false);
    expect(kept.items.length, 1);
    expect(kept.items.single.isUpcoming, isTrue);
    expect(kept.stale, isTrue);
    final stopped = mergeRankingPage(current, empty, more: true);
    expect(stopped.items.length, 1);
    expect(stopped.hasMore, isFalse);
    // 无旧数据时空页如实空；有新数据正常替换/追加。
    expect(mergeRankingPage(null, empty, more: false).items, isEmpty);
    final next = RankingPage(items: [RankingItem(2, drama('2'))], page: 2);
    expect(mergeRankingPage(current, next, more: true).items.length, 2);
    expect(mergeRankingPage(current, next, more: false).items.single.rank, 2);
  });

  test('榜名/组名/口径取接口原文，缺失才回退 manifest', () {
    const board = RankingBoard(
      id: 'hongguo-rank:all:ranklist_hot_play_sc',
      source: 'hongguo',
      name: '热播榜',
      description: 'manifest 自述口径',
      group: 'all',
      groupName: '全部',
    );
    const page = RankingPage(
      items: [],
      boardName: '接口热播榜',
      groupName: '接口全部',
      updatedText: '接口口径原文 · 每日更新',
    );
    expect(rankingBoardDisplayName(board, page), '接口热播榜');
    expect(
      rankingGroupDisplayName(RankingGroup('all', '全部', [board]), {
        board.id: page,
      }),
      '接口全部',
    );
    // 口径只显接口原文，不拼接 manifest 自述。
    expect(rankingBasisText(board, page), '接口口径原文 · 每日更新');
    // 接口缺失（未加载/旧缓存/网页回退）回退 manifest。
    expect(rankingBoardDisplayName(board, null), '热播榜');
    expect(rankingBasisText(board, null), 'manifest 自述口径');
    const bare = RankingPage(items: []);
    expect(rankingBoardDisplayName(board, bare), '热播榜');
    expect(rankingBasisText(board, bare), 'manifest 自述口径');
    // fromJson 透传原文名，旧 JSON 无字段不崩。
    final parsed = RankingPage.fromJson({
      'items': [],
      'boardName': '接口榜名',
      'groupName': '接口组名',
      'updatedText': '接口口径',
    });
    expect(parsed.boardName, '接口榜名');
    expect(parsed.groupName, '接口组名');
    expect(RankingPage.fromJson({'items': []}).boardName, '');
  });

  test('翻页合并保留接口原文名与口径', () {
    final current = RankingPage(
      items: [RankingItem(1, drama('1'))],
      page: 1,
      hasMore: true,
      boardName: '接口榜名',
      groupName: '接口组名',
      updatedText: '接口口径',
    );
    final next = RankingPage(items: [RankingItem(2, drama('2'))], page: 2);
    final merged = mergeRankingPage(current, next, more: true);
    expect(merged.boardName, '接口榜名');
    expect(merged.groupName, '接口组名');
    expect(merged.updatedText, '接口口径');
  });

  test('首页热门剧选全部组热播榜，不拿排第一的推荐榜冒充', () {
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
    // 红果声明顺序：全部·推荐榜在全部·热播榜前，各组同名榜并存，
    // 末尾还有 legacy 总热播榜——必须选全部·热播榜。
    final boards = [
      board('hongguo-rank:all:ranklist_hot_sc', '推荐榜', 'all', '全部'),
      board('hongguo-rank:all:ranklist_hot_play_sc', '热播榜', 'all', '全部'),
      board('hongguo-rank:human:human_hot_sc', '推荐榜', 'human', '真人剧'),
      board('hongguo-rank:human:human_hot_play', '热播榜', 'human', '真人剧'),
      board('hongguo-hot', '总热播榜', 'legacy', '热播'),
    ];
    expect(
      homeHotRankingBoard(boards)?.id,
      'hongguo-rank:all:ranklist_hot_play_sc',
    );
    // 无全部组时选第一个热播榜；只有 legacy 时选总热播榜。
    expect(
      homeHotRankingBoard(boards.sublist(2))?.id,
      'hongguo-rank:human:human_hot_play',
    );
    expect(homeHotRankingBoard([boards.last])?.id, 'hongguo-hot');
    // 没有热播/热门榜（只有推荐/热搜）返回 null，不冒充。
    expect(
      homeHotRankingBoard([
        board('a', '推荐榜', 'all', '全部'),
        board('b', '热搜榜', 'all', '全部'),
      ]),
      isNull,
    );
    expect(homeHotRankingBoard(const []), isNull);
  });

  test('角色星光榜行解析与 null 行隐藏', () {
    const board = RankingBoard(
      id: 'hongguo-rank:character:starlight',
      source: 'hongguo',
      name: '星光榜',
      group: 'character',
      groupName: '角色',
    );
    expect(board.isCharacterBoard, isTrue);
    final page = RankingPage.fromJson({
      'items': [
        {
          'rank': 1,
          'character': {
            'id': '1215418799502275',
            'name': '独孤求败',
            'avatar': 'https://example.com/a.jpg',
            'dynamic': '2小时前发布：滑雪',
            'tags': ['近期翻牌6次', '近期发表动态4条'],
          },
          'metric': '5050万星光',
          'metricType': 'starlight',
        },
        // null 行隐藏：drama/character 皆空、无名角色都不展示。
        {'rank': 2, 'drama': null, 'character': null},
        {
          'rank': 3,
          'character': {'id': '2', 'name': '  '},
        },
        {
          'rank': 4,
          'drama': {'id': 'hongguo:9', 'source': 'hongguo', 'title': '剧'},
        },
      ],
    });
    expect(page.items.length, 2);
    final first = page.items.first;
    expect(first.isCharacter, isTrue);
    expect(first.drama, isNull);
    expect(first.character?.name, '独孤求败');
    expect(first.character?.dynamicText, contains('滑雪'));
    expect(first.metric, '5050万星光');
    expect(first.metricType, 'starlight');
    expect(page.items.last.drama?.title, '剧');
    expect(page.items.last.character, isNull);
  });
}
