import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'core_bridge.dart';
import 'detail_cache_service.dart';
import 'drama_feed.dart';
import 'local_store.dart';
import 'models.dart';
import 'ranking_models.dart';
import 'source_catalog.dart';

const recommendTab = CatalogCategory('app:recommend', '推荐');

/// 榜单 tab：id 恒为 `app:rank:<board.id>`（改名不换 id，
/// 已选 tab/预取 feed/首页热门剧对接都不受影响）；全部组
/// （主组）裸榜名、其他组「组名·榜名」去重同名榜（如热播榜
/// 与真人剧·热播榜），与排行榜页单行胶囊同口径；无组名
/// （无分组/legacy 兜底）只显榜名。
CatalogCategory rankingTab(RankingBoard board, {String groupName = ''}) =>
    CatalogCategory(
      'app:rank:${board.id}',
      groupName.isEmpty ? board.name : '$groupName·${board.name}',
    );

class _ExploreSignal extends ChangeNotifier {
  void emit() => notifyListeners();
}

class ExploreFeed extends ChangeNotifier {
  ExploreFeed(this.repository, this.store) {
    store.addListener(_storeChanged);
    repository.catalogUpdates.addListener(_metadataChanged);
    _open();
    _storeSignature = _captureStoreSignature();
    _prefetchContinue();
  }
  final AppRepository repository;
  final LocalStore store;
  final _structure = _ExploreSignal();
  SourceCatalog? _catalog;
  CatalogCategory _tab = CatalogCategory.all;
  DramaFeed? _feed;
  final _feeds = <String, DramaFeed>{};
  final _filterSelection = <String, Map<String, String>>{};
  final _rankings = <String, Map<String, int>>{};
  Object? _storeSignature;
  List<CatalogCategory>? _tabsCache;
  int _tabsRevision = -1;
  String? _resumeSource;
  String? _resumeTab;
  int _resumeRevision = -1;
  WatchEntry? _resumeEntry;
  String _prefetchSignature = '';
  bool _disposed = false;

  Listenable get structure => _structure;
  SourceSite? get source => _catalog?.source;
  DramaFeed? get feed => _feed;
  CatalogCategory get tab => _tab;
  bool get recommending => _tab.id == recommendTab.id;

  /// 当前站源声明的榜单（带分组）：首页热门剧按组+榜名
  /// 选热播榜，tabs 只剩 id+名分不清全部/真人同名榜。
  List<RankingBoard> get boards => _catalog?.boards ?? const [];

  Object _captureStoreSignature() {
    final currentSource = store.source;
    final banner = store.exploreBanner;
    WatchEntry? resume;
    if (banner && currentSource.isNotEmpty) {
      for (final entry in store.history) {
        if (entry.drama.source == currentSource) {
          resume = entry;
          break;
        }
      }
    }
    return (
      currentSource,
      banner,
      store.libraryRevision,
      resume?.drama.id,
      resume?.episode,
      resume?.finished,
      resume?.drama.episodes,
      resume?.drama.title,
      resume?.drama.cover,
      SourceSite.values,
    );
  }

  List<CatalogCategory> get tabs {
    final catalog = _catalog;
    if (catalog == null) return const [];
    final cached = _tabsCache;
    if (cached != null && _tabsRevision == catalog.revision) return cached;
    final [all, ...genres] = catalog.categories;
    // 分类行按官方层级分三段（段内保站源声明序，不删入口）：
    // 大类（全部/系列/漫剧/真人/AI/角色等非题材分类）在前，
    // 榜单居中，题材（tag:）与本地分类后置；分类自带的
    // 筛选（综合/时代/主题）仍在选中后走筛选行，不占 tab。
    bool isTopic(CatalogCategory category) =>
        category.local || category.id.startsWith(SourceCatalog.topicPrefix);
    final majors = [
      for (final category in genres)
        if (!isTopic(category)) category,
    ];
    final topics = [
      for (final category in genres)
        if (isTopic(category)) category,
    ];
    // 榜单与排行榜页同口径走 groupRankingBoards：有真实
    // 分组榜时 legacy 兼容榜隐藏（不再与分组榜重复占位），
    // 全部组（无全部组时第一组）裸榜名在前、其他组按
    // 「组名·榜名」去重；只有 legacy/无分组榜时退回单组
    // 原样显示，不丢入口。
    final groups = groupRankingBoards(catalog.boards);
    var primary = groups.indexWhere(
      (group) => group.id == 'all' || group.name.trim() == '全部',
    );
    if (primary < 0) primary = 0;
    final groupOrder = [
      if (groups.isNotEmpty) primary,
      for (var i = 0; i < groups.length; i++)
        if (i != primary) i,
    ];
    _tabsRevision = catalog.revision;
    return _tabsCache = [
      if (catalog.recommends) recommendTab,
      all,
      ...majors,
      for (final index in groupOrder)
        for (final board in groups[index].boards)
          // 角色榜行是角色不是剧集，发现页 tab 无剧可播，
          // 排除（只在排行榜页展示）；其余榜单照常进 tab。
          if (!board.isCharacterBoard)
            rankingTab(
              board,
              groupName: index == primary ? '' : groups[index].name,
            ),
      ...topics,
    ];
  }

  int? rankOf(Drama drama) => rankIn(_tab, drama);
  WatchEntry? get resume => resumeIn(_tab);
  Drama? get featured => featuredIn(_tab);
  List<Drama> get featureds => featuredsIn(_tab);
  List<Drama> get items => itemsIn(_tab);

  /// 「今日推荐」轮播位最多几张大海报。
  static const featuredCount = 5;

  Map<String, String> filterSelectionOf(CatalogCategory tab) =>
      _filterSelection[tab.id] ?? const {};

  /// 筛选选择编码进分类 id 透传 Go/shim（基础分类~f~base64url(JSON)）。
  String _feedKey(CatalogCategory tab) {
    final selection = _filterSelection[tab.id];
    if (selection == null || selection.isEmpty) return tab.id;
    final encoded = base64Url
        .encode(utf8.encode(jsonEncode(selection)))
        .replaceAll('=', '');
    return '${tab.id}~f~$encoded';
  }

  void selectFilter(CatalogCategory tab, String key, String value) {
    final selection = {...?_filterSelection[tab.id]};
    if (value.isEmpty) {
      selection.remove(key);
    } else {
      selection[key] = value;
    }
    if (selection.isEmpty) {
      _filterSelection.remove(tab.id);
    } else {
      _filterSelection[tab.id] = selection;
    }
    if (tab.id == _tab.id) {
      final feedKey = _feedKey(tab);
      final feed = _feed = _feeds[feedKey] ?? _create(tab);
      if (feed.items.isEmpty && !feed.loading) unawaited(feed.reload());
    }
    _notify(structural: true);
  }

  DramaFeed feedOf(CatalogCategory tab) =>
      _feeds[_feedKey(tab)] ?? _create(tab);

  int? rankIn(CatalogCategory tab, Drama drama) => _rankings[tab.id]?[drama.id];

  WatchEntry? resumeIn(CatalogCategory tab) {
    if (!store.exploreBanner) return null;
    final source = this.source;
    if (source == null || tab.id != tabs.first.id) return null;
    final revision = store.libraryRevision;
    if (_resumeSource == source.id &&
        _resumeTab == tab.id &&
        _resumeRevision == revision) {
      return _resumeEntry;
    }
    _resumeSource = source.id;
    _resumeTab = tab.id;
    _resumeRevision = revision;
    return _resumeEntry = store.history
        .where((entry) => entry.drama.source == source.id)
        .firstOrNull;
  }

  Drama? featuredIn(CatalogCategory tab) => featuredsIn(tab).firstOrNull;

  /// 推荐首页顶部轮播的大海报（最多 [featuredCount] 张），继续观看位优先。
  List<Drama> featuredsIn(CatalogCategory tab) {
    if (!store.exploreBanner ||
        tab.id != recommendTab.id ||
        resumeIn(tab) != null) {
      return const [];
    }
    final items = _feeds[_feedKey(tab)]?.items ?? const <Drama>[];
    return items.take(featuredCount).toList();
  }

  List<Drama> itemsIn(CatalogCategory tab) {
    final items = _feeds[_feedKey(tab)]?.items ?? const <Drama>[];
    final featured = featuredsIn(tab).length;
    return featured == 0 ? items : items.skip(featured).toList();
  }

  void select(String id) {
    if (id == _tab.id) return;
    final tab = tabs.where((tab) => tab.id == id).firstOrNull;
    if (tab != null) _select(tab);
  }

  Future<void> refresh() async {
    final catalog = _catalog;
    if (catalog == null) return;
    unawaited(_loadCategories(catalog, force: true));
    await _feed?.reload(force: true);
  }

  void _open() {
    final id = store.source;
    if (id == _catalog?.source.id) return;
    unawaited(repository.cancelCatalog());
    unawaited(repository.cancelRecommendations());
    _dropFeeds();
    _tabsCache = null;
    _tabsRevision = -1;
    _resumeSource = null;
    _resumeTab = null;
    _resumeRevision = -1;
    _resumeEntry = null;
    if (id.isEmpty) {
      _catalog = null;
      return;
    }
    final catalog = _catalog = SourceCatalog(repository, SourceSite.byId(id));
    _select(catalog.recommends ? recommendTab : CatalogCategory.all);
    unawaited(_loadCategories(catalog));
  }

  Future<void> _loadCategories(
    SourceCatalog catalog, {
    bool force = false,
  }) async {
    try {
      await catalog.loadCategories(force: force);
    } catch (_) {
      // 换站源时分类首拉失败会被吞掉，首页只剩空态要点重试；
      // 自动再试一次（force 绕缓存），仍失败才放弃。
      await Future<void>.delayed(const Duration(seconds: 1));
      if (_disposed || catalog != _catalog) return;
      try {
        await catalog.loadCategories(force: true);
      } catch (_) {}
    }
    if (_disposed || catalog != _catalog) return;
    _tabsCache = null;
    _prefetch();
    _notify(structural: true);
  }

  void _select(CatalogCategory tab) {
    if (recommending) unawaited(repository.cancelRecommendations());
    _tab = tab;
    final kept = _feeds[_feedKey(tab)];
    final feed = _feed = kept ?? _create(tab);
    if (feed.items.isEmpty && !feed.loading) unawaited(feed.reload());
    _prefetch();
    _notify(structural: true);
  }

  DramaFeed _create(CatalogCategory tab) {
    final catalog = _catalog!;
    final board = catalog.boards
        .where((board) => rankingTab(board).id == tab.id)
        .firstOrNull;
    final ranks = _rankings[tab.id] = <String, int>{};
    final feedKey = _feedKey(tab);
    final feed = _feeds[feedKey] = tab.id == recommendTab.id
        ? DramaFeed(
            cumulative: true,
            load: (page, force) =>
                _saved(catalog.recommendations(more: page > 1, force: force)),
          )
        : board != null
        ? DramaFeed(
            load: (page, force) =>
                _saved(_ranking(catalog, board, ranks, page, force)),
          )
        : DramaFeed(
            cached: () => catalog.cached(
              CatalogCategory(feedKey, tab.name, local: tab.local),
            ),
            load: (page, force) => _saved(
              catalog.fetch(
                CatalogCategory(feedKey, tab.name, local: tab.local),
                page: page,
                lane: _lane(tab),
                force: force,
              ),
            ),
          );
    unawaited(feed.reload());
    feed.addListener(() => _feedChanged(feed));
    return feed;
  }

  String _lane(CatalogCategory tab) {
    if (tab.id == _tab.id) return '';
    final tabs = this.tabs;
    final index = tabs.indexWhere((item) => item.id == tab.id);
    final current = tabs.indexWhere((item) => item.id == _tab.id);
    return index < current ? 'behind' : 'ahead';
  }

  void _feedChanged(DramaFeed changed) {
    if (identical(changed, _feed)) _prefetch();
    _notify();
  }

  void _prefetch() {
    final feed = _feed;
    if (feed == null ||
        feed.loading ||
        feed.loadingMore ||
        feed.items.isEmpty ||
        feed.error.isNotEmpty) {
      return;
    }
    final tabs = this.tabs;
    final index = tabs.indexWhere((tab) => tab.id == _tab.id);
    if (index < 0) return;
    for (final neighbor in [index - 2, index - 1, index + 1, index + 2]) {
      if (neighbor < 0 || neighbor >= tabs.length) continue;
      final tab = tabs[neighbor];
      // 本地分类（local:）数据来自已拉取条目的本地过滤，其
      // 请求映射回空分类，与「全部」第一页完全重复；预取它
      // 只会多发一次相同请求。用户真滑到该 tab 时再创建加载。
      if (tab.local) continue;
      if (_feeds.containsKey(_feedKey(tab))) continue;
      _create(tab);
    }
  }

  Future<CatalogPage> _ranking(
    SourceCatalog catalog,
    RankingBoard board,
    Map<String, int> ranks,
    int page,
    bool force,
  ) async {
    final result = await catalog.ranking(board, page: page, force: force);
    // 发现页榜单 feed 只收剧集行；角色行无剧可播不进
    // （角色榜 tab 已在 tabs 排除，这里再兜底过滤）。
    final dramas = <Drama>[];
    for (final item in result.items) {
      final drama = item.drama;
      if (drama == null) continue;
      ranks[drama.id] = item.rank;
      dramas.add(drama);
    }
    return CatalogPage(
      dramas,
      hasMore: result.hasMore,
      warning: result.warning,
      page: result.page,
    );
  }

  Future<CatalogPage> _saved(Future<CatalogPage> request) async {
    final page = await request;
    unawaited(store.refreshDramas(page.items).catchError((Object _) {}));
    return page;
  }

  /// 继续观看预取：大卡片（当前站源最近观看）排队首，
  /// 继续观看横滑带其余按最近顺序 FIFO 入队（并发 2、
  /// 不丢弃，见 DetailPrefetchQueue），点开时详情+选集
  /// 已落盘可秒开。名单签名不变不重复排队；缓存还新
  /// 时服务层跳过实际拉取。手机/PC/TV 共用本 feed，
  /// 三形态同一名单、同一播放面。
  void _prefetchContinue() {
    // 继续观看预取是预加载的一种：用户关了「预加载接
    // 下来 5 集」就不在后台打站源拉详情（305 自查 F3）。
    // 签名不落盘，重新打开开关时 _storeChanged 会再排。
    if (_disposed || store.locked) return;
    if (!store.playbackPreferences.preload) {
      _prefetchSignature = '';
      return;
    }
    final history = store.history.take(12).toList();
    if (history.isEmpty) return;
    final resume = history
        .where((entry) => entry.drama.source == store.source)
        .firstOrNull;
    final entries = [
      ?resume,
      for (final entry in history)
        if (entry.drama.id != resume?.drama.id) entry,
    ];
    final signature =
        '${store.profile.id}|${entries.map((e) => e.drama.id).join(',')}';
    if (signature == _prefetchSignature) return;
    _prefetchSignature = signature;
    DetailCacheService.forStore(store, repository).prefetchContinue(entries);
  }

  void _storeChanged() {
    final beforeSource = _catalog?.source.id;
    _open();
    _prefetchContinue();
    final nextSignature = _captureStoreSignature();
    if (_catalog?.source.id != beforeSource ||
        nextSignature != _storeSignature) {
      _storeSignature = nextSignature;
      _notify(structural: true);
    }
  }

  void _metadataChanged() {
    final drama = repository.catalogUpdates.latest;
    if (drama == null || drama.source != source?.id) return;
    _catalog?.remember([drama]);
    for (final feed in _feeds.values) {
      feed.update(drama);
    }
    unawaited(store.refreshDrama(drama).catchError((Object _) {}));
  }

  void _dropFeeds() {
    for (final feed in _feeds.values) {
      feed.dispose();
    }
    _feeds.clear();
    _filterSelection.clear();
    _rankings.clear();
    _feed = null;
  }

  void _notify({bool structural = false}) {
    if (_disposed) return;
    notifyListeners();
    if (structural) _structure.emit();
  }

  @override
  void dispose() {
    _disposed = true;
    store.removeListener(_storeChanged);
    repository.catalogUpdates.removeListener(_metadataChanged);
    _dropFeeds();
    _structure.dispose();
    unawaited(repository.cancelCatalog());
    unawaited(repository.cancelRecommendations());
    super.dispose();
  }
}
