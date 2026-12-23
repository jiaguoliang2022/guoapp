import 'dart:convert';

import 'app_language.dart';

const hongguoSourceId = 'hongguo';

/// 隐藏的在线仓库地址：变身后在关于页显示，点击复制，
/// 粘贴到「仓库与接口」输入框载入。
const officialModuleIndexUrl =
    'https://raw.githubusercontent.com/guoapp-modules/index/main/index.json';
const personalModuleIndexUrl =
    'https://raw.githubusercontent.com/1021419217/xg-modules/main/index.json';

// 与 Go 核心 moduleIDPattern 同口径：允许点（反域名式标识）。
final _sourceIdPattern = RegExp(r'^[a-z0-9][a-z0-9._-]{0,63}$');

bool validSourceId(String id) => _sourceIdPattern.hasMatch(id);

/// 宽松文本/布尔：上游模块数据字段写法不统一时不抛强转错。
String _flexText(Object? value) => switch (value) {
  final String text => text.trim(),
  final num number => number.toString(),
  final bool flag => flag.toString(),
  _ => '',
};

bool _flexFlag(Object? value) => switch (value) {
  final bool flag => flag,
  final num number => number != 0,
  final String text => switch (text.trim().toLowerCase()) {
    'true' || 'yes' || 'on' || '1' => true,
    _ => false,
  },
  _ => false,
};

class SourceSite {
  const SourceSite(
    this.id,
    this.name,
    this.description, {
    this.group = '',
    this.groupLabel = '',
    this.entryLabel = '',
    this.available = true,
    this.pagedSearch = false,
    this.quickSearch = false,
    this.searchSuggestions = false,
    this.recommends = false,
    this.danmaku = false,
    this.reviews = false,
    this.devices = false,
    this.account = false,
    this.metadata = false,
    this.seasons = false,
    this.adult = false,
    this.vipPrompt = true,
  });
  factory SourceSite.fromJson(Map<String, dynamic> json) => SourceSite(
    _flexText(json['id']),
    _flexText(json['name'] ?? json['title']),
    _flexText(json['description'] ?? json['desc']),
    group: _flexText(json['group']),
    groupLabel: _flexText(json['groupName'] ?? json['groupLabel']),
    entryLabel: _flexText(json['entryName'] ?? json['entryLabel']),
    available: _flexFlag(json['available']),
    pagedSearch: _flexFlag(json['search']),
    quickSearch: _flexFlag(json['quickSearch']),
    searchSuggestions: _flexFlag(json['suggestions']),
    recommends: _flexFlag(json['recommendations']),
    danmaku: _flexFlag(json['danmaku']),
    reviews: _flexFlag(json['reviews']),
    devices: _flexFlag(json['devices']),
    account: _flexFlag(json['account']),
    metadata: _flexFlag(json['metadata']),
    seasons: _flexFlag(json['seasons']),
    adult: _flexFlag(json['adult']),
    vipPrompt:
        !_flexFlag(json['skipVipPrompt'] ?? json['skipVIPPrompt']) &&
        json['vipPrompt'] != false &&
        json['vipPrompt'] != 0 &&
        json['vipPrompt'] != 'false',
  );
  final String id;
  final String name;
  final String description;
  final String group;
  final String groupLabel;
  final String entryLabel;
  final bool available;
  final bool pagedSearch;

  /// FongMi quickSearch：聚搜优先参与标记（不限制普通聚合）。
  final bool quickSearch;
  final bool searchSuggestions;
  final bool recommends;
  final bool danmaku;

  /// 整剧剧评能力（模块 reviews 导出）；无此能力的站源不显示剧评入口。
  final bool reviews;
  final bool devices;
  final bool account;
  final bool metadata;
  final bool seasons;
  final bool adult;
  final bool vipPrompt;
  bool get onlineSearch => pagedSearch;
  String get groupId => group.isEmpty ? id : group;
  String get groupName => groupLabel.isEmpty ? name : groupLabel;
  String get entryName => entryLabel.isEmpty ? name : entryLabel;

  static List<SourceSite> _installed = const [];
  static List<String> _order = const [];
  static List<SourceSite> _all = const [];
  static List<SourceSite> _available = const [];
  static Map<String, SourceSite> _byId = const {};
  static Set<String> _availableIds = const {};

  static void install(Iterable<SourceSite> sites) {
    _installed = List.unmodifiable(sites.where((site) => site.id.isNotEmpty));
    _arrange();
  }

  static void arrange(Iterable<String> order) {
    final next = List<String>.unmodifiable(order);
    // 311: 顺序未变不重排，避免每次保存设置都生成新列表
    // 触发全 App 重建（模块开关卡死感根因）。
    if (next.length == _order.length &&
        List.generate(
          next.length,
          (i) => next[i] == _order[i],
        ).every((same) => same)) {
      return;
    }
    _order = next;
    _arrange();
  }

  static void _arrange() {
    final orderIndex = <String, int>{
      for (var i = 0; i < _order.length; i++) _order[i]: i,
    };
    final installedIndex = <SourceSite, int>{
      for (var i = 0; i < _installed.length; i++) _installed[i]: i,
    };
    int rank(SourceSite site) =>
        orderIndex[site.id] ?? _order.length + (installedIndex[site] ?? 0);

    final sorted = [..._installed]..sort((a, b) => rank(a).compareTo(rank(b)));
    bool sameSites(List<SourceSite> a, List<SourceSite> b) =>
        a.length == b.length &&
        List.generate(
          a.length,
          (i) => identical(a[i], b[i]),
        ).every((same) => same);
    if (!sameSites(sorted, _all)) _all = List.unmodifiable(sorted);
    final available = _all.where((site) => site.available).toList();
    if (!sameSites(available, _available)) {
      _available = List.unmodifiable(available);
    }
    _byId = {for (final site in _all) site.id: site};
    _availableIds = {for (final site in _available) site.id};
  }

  /// 当前站源顺序（配置导入顺序/用户手动排序），供模块列表同序展示。
  static List<String> get order => _order;
  static List<SourceSite> get allValues => _all;
  static List<SourceSite> get values => _available;
  static bool isAvailable(String id) => _availableIds.contains(id);
  static bool isKnown(String id) => _byId.containsKey(id);
  static bool isAdult(String id) => _byId[id]?.adult ?? false;
  static SourceSite byId(String id) =>
      _byId[id] ?? SourceSite(id, id, '', available: false);
}

class SourceGroup {
  const SourceGroup(this.id, this.name, this.sources);
  final String id;
  final String name;
  final List<SourceSite> sources;

  static List<SourceGroup> fromSources(Iterable<SourceSite> sources) {
    final groups = <String, List<SourceSite>>{};
    for (final source in sources) {
      (groups[source.groupId] ??= []).add(source);
    }
    return [
      for (final group in groups.entries)
        SourceGroup(group.key, group.value.first.groupName, group.value),
    ];
  }
}

class CategoryFilterValue {
  const CategoryFilterValue(this.name, this.value);
  final String name;
  final String value;
}

class CategoryFilter {
  const CategoryFilter(this.key, this.name, this.values);
  final String key;
  final String name;
  final List<CategoryFilterValue> values;
}

class CatalogCategory {
  const CatalogCategory(
    this.id,
    this.name, {
    this.local = false,
    this.filters = const [],
  });
  static const all = CatalogCategory('', '全部');
  final String id;
  final String name;
  final bool local;

  /// catvod 筛选器组（homeContent filters），无则为空。
  final List<CategoryFilter> filters;
  factory CatalogCategory.fromJson(
    Map<String, dynamic> json,
  ) => CatalogCategory(
    _flexText(json['id'] ?? json['key']),
    _flexText(json['name'] ?? json['title']).isEmpty
        ? '全部'
        : _flexText(json['name'] ?? json['title']),
    filters:
        [
              for (final group in json['filters'] as List? ?? const [])
                if (group is Map)
                  CategoryFilter(
                    '${group['key'] ?? ''}',
                    '${group['name'] ?? ''}',
                    [
                      for (final value in group['values'] as List? ?? const [])
                        if (value is Map)
                          CategoryFilterValue(
                            '${value['name'] ?? ''}',
                            '${value['value'] ?? ''}',
                          ),
                    ],
                  ),
            ]
            .where((group) => group.key.isNotEmpty && group.values.isNotEmpty)
            .toList(),
  );
}

int intValue(Object? value) =>
    value is num ? value.toInt() : int.tryParse('$value') ?? 0;

Map<String, dynamic> _jsonMap(Object? value) => value is Map<String, dynamic>
    ? value
    : Map<String, dynamic>.from(value as Map);

/// 标签展示口径：付费词与日期/预约文案不是题材标签，过滤。
bool isDisplayTag(String tag) {
  final text = tag.trim();
  if (text.isEmpty) return false;
  final lower = text.toLowerCase();
  if (lower == 'vip' ||
      text == '付费' ||
      text == '付费短剧' ||
      lower == 'vip专享' ||
      lower == 'vip 专享') {
    return false;
  }
  if (text.contains('上线') || text.contains('人预约')) return false;
  return true;
}

int _remarkEpisodeCount(String remark) {
  final match = RegExp(r'(\d+)\s*集').firstMatch(remark);
  return match == null ? 0 : int.parse(match.group(1)!);
}

/// 真实分集数文案（详情/播放选集面板）：与卡片同口径。
String episodeCountLabel(int count, {bool ongoing = false}) {
  if (count <= 0) return '';
  return ongoing ? tr('更新至{0}集', [count]) : tr('全{0}集', [count]);
}

class Drama {
  const Drama({
    required this.id,
    required this.source,
    required this.title,
    this.sourceId = '',
    this.description = '',
    this.cover = '',
    this.episodes = 0,
    this.category = '',
    bool? vip,
    this.heat = '',
    this.views = '',
    this.onlineDate = '',
    this.score = '',
    this.tags = const [],
    this.releaseStatus = '',
    this.badge = '',
    this.remark = '',
  }) : vipStatus = vip;
  final String id;
  final String source;
  final String sourceId;
  final String title;
  final String description;
  final String cover;
  final int episodes;
  final String category;
  final bool? vipStatus;
  bool get vip => vipStatus == true;
  final String heat;
  final String views;
  final String onlineDate;
  final String score;
  final List<String> tags;
  final String releaseStatus;
  final String badge;

  /// 站源集数文案原文（红果 episode_right_text，如「全80集」
  /// 「更新至40集」），卡片角标优先展示其规范化结果。
  final String remark;

  /// 展示用集数：目录接口偶有占位/上限值（如红果 episode_cnt
  /// 返回 1000，App 与模块均无截断，系上游灌水），短剧真实集数
  /// 极少过千。不可信时返回 0，卡片/Hero 不显集数；详情页真实
  /// 分集数（details.episodes.length）不走这里，听书章节数可
  /// 真实过千也不走这里。
  int get displayEpisodes => episodes > 0 && episodes < 1000 ? episodes : 0;

  /// 展示标签：过滤付费词（vip/付费/付费短剧/vip专享）与
  /// 非题材文案（含「上线」「人预约」的日期/预约标签），
  /// 详情标签行不出现付费词和日期文案。
  List<String> get displayTags => [
    for (final tag in tags)
      if (isDisplayTag(tag)) tag.trim(),
  ];

  bool get _ongoing =>
      releaseStatus == 'ongoing' ||
      remark.contains('更新至') ||
      remark.contains('未完结') ||
      remark.contains('连载');

  /// 全站统一集数文案：完结/未知「全N集」，连载中「更新至N集」。
  /// remark（episode_right_text）优先取数规范化；占位集数
  /// （≥1000）不展示，无可信集数返回空。
  String get episodeLabel {
    final fromRemark = _remarkEpisodeCount(remark);
    final count = fromRemark > 0 ? fromRemark : displayEpisodes;
    if (count <= 0 || count >= 1000) return '';
    return _ongoing ? tr('更新至{0}集', [count]) : tr('全{0}集', [count]);
  }

  String get releaseLabel => switch (releaseStatus) {
    'finished' || 'completed' => tr('已完结'),
    'ongoing' => tr('连载中'),
    'upcoming' => tr('待上线'),
    _ => tr('状态未知'),
  };

  factory Drama.fromJson(Map<String, dynamic> json) => Drama(
    id: json['id'] as String? ?? '',
    source: json['source'] as String? ?? 'hongguo',
    sourceId: json['sourceId'] as String? ?? '',
    title: json['title'] as String? ?? '短剧',
    description: json['description'] as String? ?? '',
    cover: json['cover'] as String? ?? '',
    episodes: intValue(json['episodes']),
    category: json['category'] as String? ?? '',
    vip: json['vip'] == true
        ? true
        : json['vip'] == false &&
              (json['source'] != 'huangdou' ||
                  intValue(json['metadataSchema']) >= 1)
        ? false
        : null,
    heat: json['heat']?.toString() ?? '',
    views: json['views']?.toString() ?? '',
    onlineDate: json['onlineDate'] as String? ?? '',
    score: json['score'] as String? ?? '',
    tags: (json['tags'] as List? ?? const []).whereType<String>().toList(),
    releaseStatus: json['releaseStatus'] as String? ?? '',
    badge: json['badge'] as String? ?? '',
    remark: json['remark'] as String? ?? '',
  );
  Map<String, dynamic> toJson() => {
    'metadataSchema': 1,
    'id': id,
    'source': source,
    'sourceId': sourceId,
    'title': title,
    'description': description,
    'cover': cover,
    'episodes': episodes,
    'category': category,
    'vip': vipStatus,
    'heat': heat,
    'views': views,
    'onlineDate': onlineDate,
    'score': score,
    'tags': tags,
    'releaseStatus': releaseStatus,
    'badge': badge,
    'remark': remark,
  };

  Drama merge(Drama fresh) {
    if (id != fresh.id) return fresh;
    const genericCategories = {
      '短剧',
      '真人剧',
      '漫剧',
      'AI剧',
      'AI 剧',
      'AI短剧',
      'AI 短剧',
      'AI漫剧',
      'AI 漫剧',
    };
    return Drama(
      id: id,
      source: fresh.source.isEmpty ? source : fresh.source,
      sourceId: fresh.sourceId.isEmpty ? sourceId : fresh.sourceId,
      title: fresh.title.isEmpty || fresh.title == '短剧' ? title : fresh.title,
      description: fresh.description.isEmpty ? description : fresh.description,
      cover: fresh.cover.isEmpty || _sameImage(cover, fresh.cover)
          ? cover
          : fresh.cover,
      episodes: fresh.episodes > 0 ? fresh.episodes : episodes,
      category:
          fresh.category.isEmpty ||
              genericCategories.contains(fresh.category) &&
                  category.isNotEmpty &&
                  !genericCategories.contains(category)
          ? category
          : fresh.category,
      vip: fresh.vipStatus ?? vipStatus,
      heat: fresh.heat.isEmpty ? heat : fresh.heat,
      views: fresh.views.isEmpty ? views : fresh.views,
      onlineDate: fresh.onlineDate.isEmpty ? onlineDate : fresh.onlineDate,
      score: fresh.score.isEmpty ? score : fresh.score,
      tags: fresh.tags.isEmpty ? tags : fresh.tags,
      releaseStatus:
          fresh.releaseStatus.isEmpty || fresh.releaseStatus == 'unknown'
          ? releaseStatus
          : fresh.releaseStatus,
      badge: fresh.badge.isEmpty ? badge : fresh.badge,
      remark: fresh.remark.isEmpty ? remark : fresh.remark,
    );
  }
}

bool _sameImage(String a, String b) {
  if (a.isEmpty) return false;
  final left = Uri.tryParse(a);
  final right = Uri.tryParse(b);
  return left != null &&
      right != null &&
      left.hasAuthority &&
      left.host == right.host &&
      left.path == right.path;
}

class Episode {
  Episode(this.raw, int fallback)
    : id = raw['id'] as String? ?? '',
      title = raw['title'] as String? ?? tr('第{0}集', [fallback]),
      number = intValue(raw['currentEpisode']) > 0
          ? intValue(raw['currentEpisode'])
          : fallback,
      vip = raw['vip'] == true,
      vertical = raw['vertical'] as bool?,
      audio = raw['mediaType'] == 'audio';
  final Map<String, dynamic> raw;
  final String id;
  final String title;
  final int number;
  final bool vip;
  final bool? vertical;
  final bool audio;

  static final _numbered = RegExp(
    r'^(第|ep\.?|e)?\s*\d+\s*[集章话話回期节節]?$',
    caseSensitive: false,
  );

  bool get named {
    final text = title.trim();
    return text.isNotEmpty && !_numbered.hasMatch(text);
  }

  String get label => named ? title.trim() : tr('第 {0} 集', [number]);
}

/// 选集分组大小：手机/PC 详情/竖屏/横屏 1-20、21-40… 分组切换。
/// TV 详情与 TV 播放选集面板共用 tvEpisodeRangeSize（50，见
/// episode_order.dart），经 [size] 传入，不改手机/PC 口径。
const episodeGroupSize = 20;

int episodeGroupCount(int count, {int size = episodeGroupSize}) =>
    count <= 0 ? 0 : (count + size - 1) ~/ size;

String episodeGroupLabel(
  List<Episode> episodes,
  int group, {
  int size = episodeGroupSize,
}) {
  final start = group * size;
  final end = (start + size).clamp(0, episodes.length) - 1;
  return '${episodes[start].number}-${episodes[end].number}';
}

final _episodesNamedCache = Expando<bool>();

bool episodesNamed(List<Episode> episodes) {
  if (episodes.isEmpty) return false;
  if (_episodesNamedCache[episodes] case final cached?) return cached;
  final threshold = episodes.length ~/ 2;
  var named = 0;
  var remaining = episodes.length;
  for (final episode in episodes) {
    if (episode.named && ++named > threshold) {
      return _episodesNamedCache[episodes] = true;
    }
    remaining--;
    if (named + remaining <= threshold) {
      return _episodesNamedCache[episodes] = false;
    }
  }
  return _episodesNamedCache[episodes] = named * 2 > episodes.length;
}

/// 一条播放线路（子片源）：同一剧在该线路下的完整选集。
class PlayLine {
  const PlayLine({
    required this.id,
    required this.name,
    required this.episodes,
  });
  final String id;
  final String name;
  final List<Episode> episodes;

  factory PlayLine.fromJson(Map<String, dynamic> json) {
    final rows = json['chapters'] as List? ?? const [];
    return PlayLine(
      id: json['id'] as String? ?? '',
      name: json['name'] as String? ?? '',
      episodes: [
        for (var i = 0; i < rows.length; i++) Episode(_jsonMap(rows[i]), i + 1),
      ],
    );
  }
}

class DramaDetail {
  DramaDetail(
    this.drama,
    this.episodes, {
    this.warning = '',
    this.seasons = const [],
    this.playLines = const [],
    this.lineId = '',
  });
  final Drama drama;
  final List<Episode> episodes;
  final String warning;
  final List<DramaSeason> seasons;

  /// 全部播放线路；不足两条时为空（UI 不显示切换）。
  final List<PlayLine> playLines;

  /// 当前 episodes 所属线路 id。
  final String lineId;

  /// 可直接连播的下一季：待上线季不算，播完本季不能往没上线的季跳，
  /// 那种季走预约提醒（相关季条里仍展示为待上线）。
  DramaSeason? get nextSeason {
    final index = seasons.indexWhere((season) => season.drama.id == drama.id);
    if (index < 0 || index + 1 >= seasons.length) return null;
    final next = seasons[index + 1];
    return next.upcoming ? null : next;
  }

  factory DramaDetail.fromJson(Map<String, dynamic> json) {
    final rows = json['chapters'] as List? ?? const [];
    final lines = [
      for (final row in json['playLines'] as List? ?? const [])
        PlayLine.fromJson(_jsonMap(row)),
    ].where((line) => line.episodes.isNotEmpty).toList();
    return DramaDetail(
      Drama.fromJson(_jsonMap(json['drama'])),
      [for (var i = 0; i < rows.length; i++) Episode(_jsonMap(rows[i]), i + 1)],
      warning: json['warning'] as String? ?? '',
      playLines: lines.length > 1 ? lines : const [],
      lineId: lines.isEmpty ? '' : lines.first.id,
    );
  }
}

class DramaSeason {
  const DramaSeason({required this.number, required this.drama});
  final int number;
  final Drama drama;

  String get label => tr('第{0}季', [number]);

  bool get upcoming {
    final date = DateTime.tryParse(drama.onlineDate);
    if (date == null) return drama.episodes == 0;
    final now = DateTime.now();
    return date.isAfter(DateTime(now.year, now.month, now.day));
  }

  String? get onlineLabel {
    final date = DateTime.tryParse(drama.onlineDate);
    if (date == null) return null;
    String two(int value) => value.toString().padLeft(2, '0');
    final day = '${two(date.month)}-${two(date.day)}';
    return upcoming ? tr('{0} 待上线', [day]) : tr('{0} 上线', [day]);
  }

  factory DramaSeason.fromJson(Map<String, dynamic> json) => DramaSeason(
    number: json['number'] as int? ?? 0,
    drama: Drama.fromJson(_jsonMap(json['drama'])),
  );
}

class CatalogPage {
  CatalogPage(
    this.items, {
    this.hasMore = false,
    this.warning = '',
    this.page = 1,
    this.fresh = false,
  });
  final List<Drama> items;
  final bool hasMore;
  final String warning;
  final int page;
  final bool fresh;
  factory CatalogPage.fromJson(Map<String, dynamic> json) => CatalogPage(
    [
      for (final row in json['items'] as List? ?? const [])
        Drama.fromJson(_jsonMap(row)),
    ],
    hasMore: json['hasMore'] == true,
    warning: json['warning'] as String? ?? '',
    page: intValue(json['page']) > 0 ? intValue(json['page']) : 1,
    fresh: json['fresh'] == true,
  );
}

class ExternalSubtitle {
  const ExternalSubtitle({
    required this.url,
    this.title = '',
    this.language = '',
    this.codec = '',
    this.isDefault = false,
  });
  final String url;
  final String title;
  final String language;
  final String codec;
  final bool isDefault;

  factory ExternalSubtitle.fromJson(Map<String, dynamic> json) =>
      ExternalSubtitle(
        url: json['url'] as String? ?? '',
        title: json['title'] as String? ?? '',
        language: json['language'] as String? ?? '',
        codec: json['codec'] as String? ?? '',
        isDefault: json['isDefault'] == true,
      );

  Map<String, dynamic> toJson() => {
    'url': url,
    'title': title,
    'language': language,
    'codec': codec,
    'isDefault': isDefault,
  };
}

class PlaybackPlan {
  const PlaybackPlan({
    required this.url,
    this.decryptedUrl = '',
    this.headers = const {},
    this.decryptionKey = '',
    this.quality = 0,
    this.qualities = const [],
    this.session = '',
    this.danmakuId = '',
    this.danmakuLocal = false,
    this.prefetchedBytes = 0,
    this.expiresAt = 0,
    this.routeIndex = 0,
    this.routeCount = 1,
    this.local = false,
    this.subtitles = const [],
  });
  final String url;
  final String decryptedUrl;
  final Map<String, String> headers;
  final String decryptionKey;
  final int quality;
  final List<int> qualities;
  final String session;
  final String danmakuId;
  final bool danmakuLocal;
  final int prefetchedBytes;
  final int expiresAt;
  final int routeIndex;
  final int routeCount;
  final bool local;
  final List<ExternalSubtitle> subtitles;
  bool get hasDanmaku => session.isNotEmpty && danmakuId.isNotEmpty;
  bool get hasAlternative => session.isNotEmpty && routeIndex + 1 < routeCount;
  String get decryptedOrRawUrl => decryptedUrl.isNotEmpty ? decryptedUrl : url;
  factory PlaybackPlan.fromJson(Map<String, dynamic> json) => PlaybackPlan(
    url: json['url'] as String? ?? '',
    decryptedUrl: json['decryptedUrl'] as String? ?? '',
    local: json['local'] == true,
    headers: (json['headers'] as Map? ?? {}).map(
      (key, value) => MapEntry(key.toString(), value.toString()),
    ),
    decryptionKey: json['decryptionKey'] as String? ?? '',
    quality: intValue(json['quality']),
    qualities: (json['qualities'] as List? ?? []).map(intValue).toSet().toList()
      ..sort((a, b) => b.compareTo(a)),
    session: json['session'] as String? ?? '',
    danmakuId: json['danmakuId'] as String? ?? '',
    danmakuLocal: json['danmakuLocal'] == true,
    prefetchedBytes: intValue(json['prefetchedBytes']),
    expiresAt: intValue(json['expiresAt']),
    routeIndex: intValue(json['routeIndex']),
    routeCount: intValue(json['routeCount']) > 0
        ? intValue(json['routeCount'])
        : 1,
    subtitles: [
      for (final row in json['subtitles'] as List? ?? const [])
        if (row is Map) ExternalSubtitle.fromJson(_jsonMap(row)),
    ].where((subtitle) => subtitle.url.isNotEmpty).toList(),
  );
}

class WatchEntry {
  WatchEntry({
    required this.drama,
    required this.episode,
    required this.position,
    required this.duration,
    required this.updatedAt,
  });
  final Drama drama;
  final int episode;
  final double position;
  final double duration;
  final DateTime updatedAt;
  bool get finished => duration > 1 && position >= duration - 1;
  Map<String, dynamic> toJson() => {
    'drama': drama.toJson(),
    'episode': episode,
    'position': position,
    'duration': duration,
    'updatedAt': updatedAt.toIso8601String(),
  };
  factory WatchEntry.fromJson(Map<String, dynamic> json) => WatchEntry(
    drama: Drama.fromJson(Map<String, dynamic>.from(json['drama'] as Map)),
    episode: intValue(json['episode']),
    position: (json['position'] as num?)?.toDouble() ?? 0,
    duration: (json['duration'] as num?)?.toDouble() ?? 0,
    updatedAt:
        DateTime.tryParse(json['updatedAt'].toString()) ?? DateTime(2000),
  );
}

class DownloadJob {
  const DownloadJob({
    required this.id,
    required this.drama,
    required this.episode,
    required this.state,
    this.bytes = 0,
    this.total = 0,
    this.progress = 0,
    this.quality = 0,
    this.actualQuality = 0,
    this.error = '',
    this.created = 0,
    this.revision = 0,
    this.archived = false,
    this.durationMs = 0,
    this.danmakuCached = false,
    this.danmakuCount = 0,
  });
  final int created;
  final int revision;
  final bool archived;
  final int durationMs;
  final bool danmakuCached;
  final int danmakuCount;
  final String id;
  final Drama drama;
  final Episode episode;
  final String state;
  final int bytes;
  final int total;
  final double progress;
  final int quality;
  final int actualQuality;
  final String error;
  bool get completed => state == 'completed';
  bool get active => state == 'queued' || state == 'downloading';
  bool get resumable => state == 'paused' || state == 'failed';
  bool get converting => state == 'converting';
  String get stateLabel => switch (state) {
    'queued' => tr('等待下载'),
    'downloading' => tr('正在下载'),
    'converting' => tr('正在处理'),
    'paused' => tr('已暂停'),
    'failed' => tr('下载失败'),
    'completed' => tr('已下载'),
    'removing' => tr('正在取消'),
    _ => tr('等待更新'),
  };
  factory DownloadJob.fromJson(Map<String, dynamic> value) => DownloadJob(
    id: value['id'] as String? ?? '',
    drama: Drama.fromJson(Map<String, dynamic>.from(value['drama'] as Map)),
    episode: Episode(
      Map<String, dynamic>.from(value['chapter'] as Map),
      intValue(value['index']),
    ),
    state: value['state'] as String? ?? 'failed',
    bytes: intValue(value['bytes']),
    total: intValue(value['total']),
    progress: ((value['progress'] as num?)?.toDouble() ?? 0).clamp(0, 1),
    quality: intValue(value['quality']),
    actualQuality: intValue(value['actualQuality']),
    error: value['error'] as String? ?? '',
    created: intValue(value['created']),
    revision: intValue(value['revision']),
    archived: value['archived'] == true,
    durationMs: intValue(value['durationMs']),
    danmakuCached: value['danmakuCached'] == true,
    danmakuCount: intValue(value['danmakuCount']),
  );
}

typedef DownloadConversion = ({String input, String key, String output});
typedef CastDevice = ({String id, String name});
typedef CastStatus = ({String state, double position, double duration});

List<Map<String, dynamic>> readJsonList(String? value) {
  try {
    return (jsonDecode(value ?? '[]') as List)
        .whereType<Map>()
        .map((row) => Map<String, dynamic>.from(row))
        .toList();
  } catch (_) {
    return [];
  }
}
