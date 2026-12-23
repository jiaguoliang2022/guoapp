import 'models.dart';

class RankingBoard {
  const RankingBoard({
    required this.id,
    required this.source,
    required this.name,
    this.description = '',
    this.group = '',
    this.groupName = '',
  });
  final String id;
  final String source;
  final String name;
  final String description;

  /// 两级分组：内容组标识/名称（如 all/全部、human/真人剧）。
  /// 无分组的站源为空，排行榜页退回单排胶囊。
  final String group;
  final String groupName;
  String get groupId => SourceSite.byId(source).groupId;

  /// 旧版榜单 id 的兼容声明（如红果旧四热播榜）：官方分组榜
  /// 存在时不在分组展示里重复出现，只保老缓存/旧入口可达。
  bool get isLegacy => group == 'legacy';

  /// 预约榜（未上线）：行点击走预约，不进普通详情。
  bool get isSubscribe =>
      id.startsWith('hongguo-rank:') && id.endsWith('_subscribe');

  /// 角色榜（如红果角色星光榜）：行是角色不是剧集，
  /// 只在排行榜页展示，不进发现页榜单 tab（无剧集可播）。
  bool get isCharacterBoard => group == 'character';

  factory RankingBoard.fromJson(Map<String, dynamic> json) => RankingBoard(
    id: json['id'] as String? ?? '',
    source: json['source'] as String? ?? '',
    name: json['name'] as String? ?? '',
    description: json['description'] as String? ?? '',
    group: json['group'] as String? ?? '',
    groupName: json['groupName'] as String? ?? '',
  );
}

/// 排行榜两级分组的一组：第一排内容组，第二排组内榜单。
class RankingGroup {
  const RankingGroup(this.id, this.name, this.boards);
  final String id;
  final String name;
  final List<RankingBoard> boards;
}

/// 首页「热门剧」对接的榜单：全部组的热播榜优先，其次
/// 其他组的热播榜、含「热播/热门」的榜（含 legacy 总热播榜）。
/// 绝不拿排第一的推荐榜冒充热门（红果声明顺序推荐榜在
/// 热播榜前，首页曾因此把推荐榜挂成热门剧）；站源没有
/// 热播/热门榜时返回 null，首页改走热门分类板块。
RankingBoard? homeHotRankingBoard(List<RankingBoard> boards) {
  String norm(String name) => name.replaceAll(RegExp(r'\s+'), '');
  bool isAll(RankingBoard board) =>
      board.group == 'all' || norm(board.groupName) == '全部';
  RankingBoard? pick(bool Function(RankingBoard board) test) {
    for (final board in boards) {
      if (test(board)) return board;
    }
    return null;
  }

  return pick(
        (board) => !board.isLegacy && isAll(board) && norm(board.name) == '热播榜',
      ) ??
      pick((board) => !board.isLegacy && norm(board.name) == '热播榜') ??
      pick(
        (board) =>
            !board.isLegacy &&
            (norm(board.name).contains('热播') ||
                norm(board.name).contains('热门')),
      ) ??
      pick(
        (board) =>
            norm(board.name).contains('热播') || norm(board.name).contains('热门'),
      );
}

/// 按声明顺序分组。存在真实分组榜单时隐藏 legacy 兼容榜，
/// 避免同一热播榜在分组与旧入口重复出现；只有无分组/legacy
/// 榜单时退回单组（旧单排胶囊形态）。
List<RankingGroup> groupRankingBoards(List<RankingBoard> boards) {
  final grouped = boards.where((b) => b.group.isNotEmpty && !b.isLegacy);
  if (grouped.isEmpty) {
    return boards.isEmpty ? const [] : [RankingGroup('', '', boards)];
  }
  final order = <String>[];
  final byGroup = <String, List<RankingBoard>>{};
  final names = <String, String>{};
  for (final board in boards) {
    if (board.isLegacy) continue;
    final key = board.group;
    if (!byGroup.containsKey(key)) {
      order.add(key);
      byGroup[key] = [];
      names[key] = board.groupName.isNotEmpty ? board.groupName : key;
    }
    byGroup[key]!.add(board);
  }
  return [
    for (final key in order)
      RankingGroup(key, names[key] ?? key, byGroup[key]!),
  ];
}

/// 角色榜行（如红果角色星光榜）：角色不是剧集，不假造
/// Drama；点击走角色名相关搜索（见排行榜页标注）。
class RankingCharacter {
  const RankingCharacter({
    this.id = '',
    required this.name,
    this.avatar = '',
    this.actorId = '',
    this.dynamicText = '',
    this.tags = const [],
  });
  final String id;
  final String name;
  final String avatar;
  final String actorId;

  /// 动态文案原文（如「2小时前发布：…」），缺失为空不显。
  final String dynamicText;

  /// 近期翻牌/动态等原文标签，缺失为空不显。
  final List<String> tags;

  factory RankingCharacter.fromJson(Map<String, dynamic> json) =>
      RankingCharacter(
        id: json['id'] as String? ?? '',
        name: (json['name'] as String? ?? '').trim(),
        avatar: json['avatar'] as String? ?? '',
        actorId: json['actorId'] as String? ?? '',
        dynamicText: json['dynamic'] as String? ?? '',
        tags: [
          for (final tag in json['tags'] as List? ?? [])
            if (tag is String && tag.trim().isNotEmpty) tag.trim(),
        ],
      );
}

class RankingItem {
  const RankingItem(
    this.rank,
    this.drama, {
    this.character,
    this.metric = '',
    this.metricType = '',
  });
  final int rank;

  /// 剧集行；角色行为 null（不假造 Drama）。
  final Drama? drama;

  /// 角色行；剧集行为 null。两者皆 null 的行在
  /// RankingPage.fromJson 过滤隐藏。
  final RankingCharacter? character;

  bool get isCharacter => character != null;

  /// 指标原文（如「5290万热度」「5050万星光」）。
  final String metric;

  /// 指标口径：heat/score/expect/share/collect/like/starlight，
  /// 旧数据为空。
  final String metricType;

  /// 预约榜行（未上线）：点击走预约而非详情播放。
  bool get isUpcoming => metricType == 'expect';

  factory RankingItem.fromJson(Map<String, dynamic> json) {
    final dramaJson = json['drama'];
    final characterJson = json['character'];
    final character = characterJson is Map
        ? RankingCharacter.fromJson(Map<String, dynamic>.from(characterJson))
        : null;
    return RankingItem(
      intValue(json['rank']),
      dramaJson is Map
          ? Drama.fromJson(Map<String, dynamic>.from(dramaJson))
          : null,
      // 无名字角色行视为 null 行，整行隐藏（见 fromJson 过滤）。
      character: character != null && character.name.isNotEmpty
          ? character
          : null,
      metric: json['metric'] as String? ?? '',
      metricType: json['metricType'] as String? ?? '',
    );
  }
}

class RankingPage {
  const RankingPage({
    required this.items,
    this.page = 1,
    this.hasMore = false,
    this.warning = '',
    this.boardName = '',
    this.groupName = '',
    this.updatedText = '',
    this.stale = false,
  });
  final List<RankingItem> items;
  final int page;
  final bool hasMore;
  final String warning;

  /// 接口原文榜名/组名（selector show_name）；为空回退
  /// manifest 声明的 RankingBoard.name/groupName，不自造。
  final String boardName;
  final String groupName;

  /// 接口原文口径/更新文案（selector sub_title）；为空才
  /// 回退 manifest description。
  final String updatedText;
  final bool stale;
  factory RankingPage.fromJson(Map<String, dynamic> json) => RankingPage(
    items: [
      for (final row in json['items'] as List? ?? [])
        if (row is Map)
          // null 行隐藏：drama 与 character 皆空不展示、
          // 不假造剧集（角色榜空行/旧缓存脏行同口径）。
          if (RankingItem.fromJson(Map<String, dynamic>.from(row))
              case final item when item.drama != null || item.character != null)
            item,
    ],
    page: intValue(json['page']),
    hasMore: json['hasMore'] == true,
    warning: json['warning'] as String? ?? '',
    boardName: json['boardName'] as String? ?? '',
    groupName: json['groupName'] as String? ?? '',
    updatedText: json['updatedText'] as String? ?? '',
    stale: json['stale'] == true,
  );
}

/// 热度数值：heat/views 里的数字（含「万」换算），无榜单站源排序用。
double heatValue(Drama drama) {
  for (final raw in [drama.heat, drama.views]) {
    final match = RegExp(r'([\d.]+)\s*(万|亿)?').firstMatch(raw);
    if (match == null) continue;
    final value = double.tryParse(match.group(1)!) ?? 0;
    if (value <= 0) continue;
    return switch (match.group(2)) {
      '万' => value * 10000,
      '亿' => value * 100000000,
      _ => value,
    };
  }
  return 0;
}

/// 榜单刷新合并口径（与日历同规）：成功但空页不覆盖已有内容，
/// 上游瞬时空结果不能把旧榜清零；翻页空页保留已加载并停翻。
RankingPage mergeRankingPage(
  RankingPage? current,
  RankingPage page, {
  required bool more,
}) {
  if (page.items.isEmpty && current != null && current.items.isNotEmpty) {
    return RankingPage(
      items: current.items,
      page: current.page,
      hasMore: more ? false : current.hasMore,
      warning: current.warning,
      boardName: current.boardName,
      groupName: current.groupName,
      updatedText: current.updatedText,
      stale: true,
    );
  }
  if (more && current != null) {
    return RankingPage(
      items: [...current.items, ...page.items],
      page: page.page,
      hasMore: page.hasMore,
      warning: page.warning,
      boardName: page.boardName.isNotEmpty ? page.boardName : current.boardName,
      groupName: page.groupName.isNotEmpty ? page.groupName : current.groupName,
      updatedText: page.updatedText.isNotEmpty
          ? page.updatedText
          : current.updatedText,
      stale: page.stale,
    );
  }
  return page;
}

/// 榜单显示名：接口原文优先，缺失回退 manifest 声明。
String rankingBoardDisplayName(RankingBoard board, RankingPage? page) {
  final name = page?.boardName.trim() ?? '';
  return name.isNotEmpty ? name : board.name;
}

/// 内容组显示名：组内任一已加载榜单的接口组名原文优先，
/// 缺失回退 manifest 分组名。
String rankingGroupDisplayName(
  RankingGroup group,
  Map<String, RankingPage> pages,
) {
  for (final board in group.boards) {
    final name = pages[board.id]?.groupName.trim() ?? '';
    if (name.isNotEmpty) return name;
  }
  return group.name;
}

/// 口径行文案：接口 sub_title 原文优先且只显原文（不再
/// 拼接 manifest 自述）；接口缺失才回退 manifest description。
String rankingBasisText(RankingBoard board, RankingPage? page) {
  final updated = page?.updatedText.trim() ?? '';
  return updated.isNotEmpty ? updated : board.description.trim();
}
