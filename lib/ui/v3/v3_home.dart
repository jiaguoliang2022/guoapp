import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../drama_feed.dart';
import '../../explore_feed.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../detail/detail_page.dart';
import '../explore/explore_page.dart';
import '../explore/source_actions.dart';
import '../shell/app_shell.dart';
import '../widgets/cover_image.dart';
import '../widgets/status_view.dart';
import '../xiaozhi/xiaozhi_panel.dart';
import 'v3_tokens.dart';

/// V3 首页（合并方案：第二套骨架 + 第一套质感）。
///
/// 品牌头 + 搜索框 → 分类入口 → 内嵌圆角 Hero 卡轮播 → 继续观看竖版海报卡 →
/// 为你推荐 → 热门剧 → 漫剧 / 真人剧等分类板块 → 追剧速递。
/// 封面是竖版低清图，Hero 用卡片而非全屏沉浸，避免裁切糊脸。
class V3Home extends StatefulWidget {
  const V3Home({
    super.key,
    required this.store,
    this.onOpenMine,
    this.onOpenHistory,
  });
  final LocalStore store;

  /// 点头像进「我的」；为空时不显示头像钮。
  final VoidCallback? onOpenMine;

  /// 继续观看「查看全部」进历史页；为空时不显示入口。
  final VoidCallback? onOpenHistory;

  @override
  State<V3Home> createState() => V3HomeState();
}

class V3HomeState extends State<V3Home> {
  late final ExploreFeed _explore = ExploreFeed(
    AppScope.of(context).repository,
    widget.store,
  );
  final _scroll = ScrollController();
  final _pager = PageController();
  CatalogCategory? _rankTab;
  DramaFeed? _rankFeed;

  /// 分类板块的 feed 与待加载队列：首屏后分批串行加载，不抢首屏请求。
  final _sectionFeeds = <String, DramaFeed>{};
  final _sectionQueue = <CatalogCategory>[];
  String? _sectionSourceId;
  bool _sectionPumping = false;
  int _sectionEpoch = 0;
  Timer? _heroTimer;
  int _heroIndex = 0;
  int _heroCount = 0;
  int _recommendOffset = 0;
  DateTime _heroHoldUntil = DateTime.fromMillisecondsSinceEpoch(0);

  static const _heroInterval = Duration(milliseconds: 5500);

  @override
  void initState() {
    super.initState();
    _heroTimer = Timer.periodic(_heroInterval, (_) => _advanceHero());
  }

  @override
  void dispose() {
    _sectionEpoch++;
    _sectionQueue.clear();
    _heroTimer?.cancel();
    _pager.dispose();
    _scroll.dispose();
    _explore.dispose();
    super.dispose();
  }

  /// 底栏重复点「首页」：回到顶部。
  void reselect() {
    if (_scroll.hasClients) {
      _scroll.animateTo(0, duration: V3.long, curve: V3.ease);
    }
  }

  /// 返回键回到首页时刷新。
  void refresh() => _refreshAll();

  Future<void> _refreshAll() async {
    for (final feed in _sectionFeeds.values) {
      if (!feed.loading) unawaited(feed.reload(force: true));
    }
    await _explore.refresh();
  }

  void _advanceHero() {
    if (!mounted || _heroCount <= 1 || !_pager.hasClients) return;
    if (DateTime.now().isBefore(_heroHoldUntil)) return;
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return;
    final next = (_heroIndex + 1) % _heroCount;
    _pager.animateToPage(next, duration: V3.long, curve: V3.ease);
  }

  void _open(Drama drama, {bool autoplay = false}) {
    openPage(
      context,
      (_) => DetailPage(store: widget.store, drama: drama, autoplay: autoplay),
    );
  }

  /// 「全部」入口：玻璃面板网格展示全部分类（含推荐），点选直达发现页。
  Future<void> _showAllCategories(
    List<CatalogCategory> tabs,
    String? currentId,
  ) async {
    final form = AppScope.formFactorOf(context);
    final sheet = _AllCategoriesSheet(
      tabs: tabs,
      currentId: currentId,
      form: form,
    );
    final picked = form == FormFactor.phone || form == FormFactor.pad
        ? await showModalBottomSheet<CatalogCategory>(
            context: context,
            isScrollControlled: true,
            backgroundColor: Colors.transparent,
            builder: (_) => sheet,
          )
        : await showDialog<CatalogCategory>(
            context: context,
            builder: (_) => Dialog(
              backgroundColor: Colors.transparent,
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: 880,
                  maxHeight: 720,
                ),
                child: sheet,
              ),
            ),
          );
    if (picked == null || !mounted) return;
    openPage(
      context,
      (_) => ExplorePage(store: widget.store, initialTabId: picked.id),
    );
  }

  void _ensureRank(ExploreFeed explore) {
    final rank = explore.tabs.where((tab) => tab.id.startsWith('app:rank:'));
    final tab = rank.firstOrNull;
    if (tab == null) {
      _rankTab = null;
      _rankFeed = null;
      return;
    }
    if (_rankTab?.id != tab.id) {
      _rankTab = tab;
      _rankFeed = explore.feedOf(tab);
    }
  }

  /// 首页分类入口：全部 + 榜单 + 题材（推荐已在首页呈现，不重复）。
  List<CatalogCategory> get _categoryTabs =>
      _explore.tabs.where((tab) => tab.id != recommendTab.id).toList();

  /// 分类板块：热门（无榜单时）→ 漫剧 → 真人剧 → AI 剧等大分类，
  /// 只显示站源实际存在的；大分类不足时用靠前的题材分类补齐到 3 个。
  List<_HomeSection> _homeSections({required bool hasRank}) {
    final tabs = _explore.tabs;
    final used = <String>{recommendTab.id, CatalogCategory.all.id};
    if (_rankTab != null) used.add(_rankTab!.id);
    String norm(String name) => name.replaceAll(' ', '');
    CatalogCategory? pick(bool Function(CatalogCategory tab) test) {
      for (final tab in tabs) {
        if (used.contains(tab.id) || tab.id.startsWith('app:rank:')) continue;
        if (test(tab)) {
          used.add(tab.id);
          return tab;
        }
      }
      return null;
    }

    final sections = <_HomeSection>[];
    if (!hasRank) {
      final hot = pick(
        (tab) => tab.name.contains('热门') || tab.name.contains('热播'),
      );
      if (hot != null) sections.add(_HomeSection(hot, tr('热门剧')));
    }
    for (final name in const ['漫剧', '真人剧', 'AI剧', 'AI漫剧', 'AI短剧', '短剧']) {
      if (sections.length >= 4) break;
      final tab = pick((tab) => norm(tab.name) == name);
      if (tab != null) sections.add(_HomeSection(tab, tab.name));
    }
    while (sections.length < 3) {
      final tab = pick((_) => true);
      if (tab == null) break;
      sections.add(_HomeSection(tab, _categoryLabel(tab)));
    }
    return sections;
  }

  /// 板块懒加载：首屏渲染后延迟启动，逐个串行拉取（等上一个结束
  /// 或超时 5 秒再下一个），避免多个分类请求同时挤占首屏带宽。
  /// 失败/为空的板块在 build 里直接不渲染，不报错。
  void _scheduleSections(String sourceId, List<_HomeSection> sections) {
    if (_sectionSourceId != sourceId) {
      _sectionSourceId = sourceId;
      _sectionEpoch++;
      _sectionFeeds.clear();
      _sectionQueue.clear();
    }
    for (final section in sections) {
      final tab = section.tab;
      if (_sectionFeeds.containsKey(tab.id)) continue;
      if (_sectionQueue.any((queued) => queued.id == tab.id)) continue;
      _sectionQueue.add(tab);
    }
    if (_sectionQueue.isNotEmpty && !_sectionPumping) {
      unawaited(_pumpSections(_sectionEpoch));
    }
  }

  Future<void> _pumpSections(int epoch) async {
    _sectionPumping = true;
    try {
      await Future<void>.delayed(const Duration(milliseconds: 600));
      while (mounted && epoch == _sectionEpoch && _sectionQueue.isNotEmpty) {
        final tab = _sectionQueue.removeAt(0);
        if (_sectionFeeds.containsKey(tab.id)) continue;
        final feed = _explore.feedOf(tab);
        _sectionFeeds[tab.id] = feed;
        var waited = Duration.zero;
        while (mounted &&
            epoch == _sectionEpoch &&
            feed.loading &&
            waited < const Duration(seconds: 5)) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          waited += const Duration(milliseconds: 200);
        }
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    } finally {
      _sectionPumping = false;
      if (mounted && _sectionQueue.isNotEmpty) {
        unawaited(_pumpSections(_sectionEpoch));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final form = AppScope.formFactorOf(context);
    final inset = V3.pageInset(form);
    final cardWidth = switch (form) {
      FormFactor.phone => 124.0,
      FormFactor.pad => 148.0,
      FormFactor.television => 208.0,
      FormFactor.window => 168.0,
    };
    return ListenableBuilder(
      listenable: Listenable.merge([_explore, widget.store]),
      builder: (context, _) {
        final source = _explore.source;
        if (source == null) {
          return Scaffold(
            backgroundColor: V3.bgPrimary,
            body: StatusView(
              title: tr('还没有站源'),
              message: tr('先添加一个站源模块，再回来发现好剧'),
              icon: Icons.extension_outlined,
            ),
          );
        }
        _ensureRank(_explore);
        final recommendTab = _explore.tabs.contains(recommendTabConst)
            ? recommendTabConst
            : _explore.tabs.firstOrNull;
        final feed = recommendTab == null
            ? null
            : _explore.feedOf(recommendTab);
        final hero = (feed?.items ?? const <Drama>[])
            .where((drama) => drama.cover.isNotEmpty)
            .take(ExploreFeed.featuredCount)
            .toList();
        _heroCount = hero.length;
        if (_heroIndex >= hero.length) _heroIndex = 0;
        final heroIds = hero.map((drama) => drama.id).toSet();
        final recommendAll = (feed?.items ?? const <Drama>[])
            .where((drama) => !heroIds.contains(drama.id))
            .toList();
        final recommend = _rotated(
          recommendAll,
          _recommendOffset,
        ).take(12).toList();
        final history = widget.store.history.take(10).toList();
        final favorites = widget.store.favorites.take(12).toList();
        final rankItems = (_rankFeed?.items ?? const <Drama>[])
            .take(12)
            .toList();
        final sections = _homeSections(hasRank: _rankTab != null);
        _scheduleSections(source.id, sections);

        return Scaffold(
          backgroundColor: V3.bgPrimary,
          body: RefreshIndicator(
            color: V3.accentSolid,
            backgroundColor: V3.bgSecondary,
            onRefresh: _refreshAll,
            child: CustomScrollView(
              controller: _scroll,
              physics: const AlwaysScrollableScrollPhysics(),
              slivers: [
                if (form != FormFactor.television)
                  SliverToBoxAdapter(
                    child: _Header(
                      inset: inset,
                      onSearch: () => openSearch(context, widget.store, source),
                      onOpenMine: widget.onOpenMine,
                      onXiaozhi: () =>
                          showXiaozhiPanel(context, store: widget.store),
                    ),
                  ),
                if (_categoryTabs.isNotEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(inset, 16, 0, 0),
                      child: _CategoryRow(
                        tabs: _categoryTabs,
                        inset: inset,
                        onShowAll: () =>
                            _showAllCategories(_explore.tabs, recommendTab?.id),
                        onTap: (tab) => openPage(
                          context,
                          (_) => ExplorePage(
                            store: widget.store,
                            initialTabId: tab.id,
                          ),
                        ),
                      ),
                    ),
                  ),
                SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                      inset,
                      form == FormFactor.television ? 14 : 16,
                      inset,
                      0,
                    ),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: switch (form) {
                          FormFactor.television => 400,
                          FormFactor.window => 440,
                          _ => double.infinity,
                        },
                      ),
                      child: _HeroCard(
                        form: form,
                        items: hero,
                        pager: _pager,
                        index: _heroIndex,
                        onPageChanged: (i) => setState(() => _heroIndex = i),
                        onUserDrag: () => _heroHoldUntil = DateTime.now().add(
                          const Duration(seconds: 9),
                        ),
                        onPlay: (drama) => _open(drama, autoplay: true),
                        onDetail: _open,
                      ),
                    ),
                  ),
                ),
                if (history.isNotEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(inset, 26, 0, 0),
                      child: _ContinueRail(
                        entries: history,
                        width: cardWidth,
                        inset: inset,
                        onOpenAll: widget.onOpenHistory,
                        onResume: (entry) => _open(entry.drama, autoplay: true),
                      ),
                    ),
                  ),
                if (recommend.isNotEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(inset, 26, 0, 0),
                      child: _Rail(
                        title: tr('为你推荐'),
                        actionLabel: tr('换一换'),
                        actionIcon: Icons.refresh_rounded,
                        onAction: recommendAll.length > recommend.length
                            ? () => setState(
                                () => _recommendOffset =
                                    (_recommendOffset + 6) %
                                    recommendAll.length,
                              )
                            : null,
                        items: recommend,
                        width: cardWidth,
                        inset: inset,
                        onOpen: _open,
                      ),
                    ),
                  ),
                if (rankItems.isNotEmpty && _rankTab != null)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(inset, 26, 0, 0),
                      child: _Rail(
                        title: tr('热门剧'),
                        onTitleTap: () => openPage(
                          context,
                          (_) => ExplorePage(
                            store: widget.store,
                            initialTabId: _rankTab!.id,
                          ),
                        ),
                        items: rankItems,
                        width: cardWidth,
                        inset: inset,
                        rankOf: (drama) => _explore.rankIn(_rankTab!, drama),
                        onOpen: _open,
                      ),
                    ),
                  ),
                for (final section in sections)
                  if ((_sectionFeeds[section.tab.id]?.items ?? const <Drama>[])
                      .isNotEmpty)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(inset, 26, 0, 0),
                        child: _Rail(
                          title: section.title,
                          onTitleTap: () => openPage(
                            context,
                            (_) => ExplorePage(
                              store: widget.store,
                              initialTabId: section.tab.id,
                            ),
                          ),
                          items: _unique(_sectionFeeds[section.tab.id]!.items)
                              .take(12)
                              .toList(),
                          width: cardWidth,
                          inset: inset,
                          onOpen: _open,
                        ),
                      ),
                    ),
                if (favorites.isNotEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(inset, 26, 0, 0),
                      child: _Rail(
                        title: tr('追剧速递'),
                        actionLabel: tr('全部'),
                        onAction: () => openPage(
                          context,
                          (_) => ExplorePage(store: widget.store),
                        ),
                        items: favorites,
                        width: cardWidth,
                        inset: inset,
                        onOpen: _open,
                      ),
                    ),
                  ),
                SliverToBoxAdapter(
                  child: SizedBox(
                    height: form == FormFactor.television ? 40 : 118,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  List<Drama> _unique(List<Drama> items) {
    final seen = <String>{};
    return [
      for (final drama in items)
        if (seen.add(drama.id)) drama,
    ];
  }

  List<Drama> _rotated(List<Drama> items, int offset) {
    if (items.isEmpty || offset % items.length == 0) return items;
    final at = offset % items.length;
    return [...items.sublist(at), ...items.sublist(0, at)];
  }
}

/// 首页分类板块：一个分类 tab + 板块标题。
class _HomeSection {
  const _HomeSection(this.tab, this.title);
  final CatalogCategory tab;
  final String title;
}

/// 推荐 tab 常量别名，避免与局部变量重名。
const recommendTabConst = recommendTab;

/// 分类名本地化：「全部」走语言表，其余为站源原名。
String _categoryLabel(CatalogCategory tab) =>
    tab.id == CatalogCategory.all.id ? tr(tab.name) : tab.name;

/// 分类入口行：全部/榜单/题材 chips 横滑，点击进发现页对应分类；
/// 行尾固定「全部」按钮打开全部分类面板（分类可达上百个，横滑露不全）。
class _CategoryRow extends StatelessWidget {
  const _CategoryRow({
    required this.tabs,
    required this.inset,
    required this.onTap,
    required this.onShowAll,
  });
  final List<CatalogCategory> tabs;
  final double inset;
  final void Function(CatalogCategory tab) onTap;
  final VoidCallback onShowAll;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 38,
    child: Row(
      children: [
        Expanded(
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: tabs.length,
            separatorBuilder: (_, _) => const SizedBox(width: 9),
            itemBuilder: (context, i) {
              final tab = tabs[i];
              return _Pressable(
                onTap: () => onTap(tab),
                focusRadius: 999,
                child: V3Glass(
                  radius: 999,
                  color: Colors.white.withValues(alpha: 0.07),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Center(
                      child: Text(
                        _categoryLabel(tab),
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: V3.textPrimary,
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        const SizedBox(width: 9),
        Padding(
          padding: EdgeInsets.only(right: inset),
          child: _Pressable(
            onTap: onShowAll,
            focusRadius: 999,
            child: V3Glass(
              radius: 999,
              color: V3.accentSolid.withValues(alpha: 0.22),
              borderColor: V3.accentSolid.withValues(alpha: 0.45),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.grid_view_rounded,
                      size: 16,
                      color: V3.textPrimary,
                    ),
                    const SizedBox(width: 5),
                    Text(
                      tr('全部'),
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                        color: V3.textPrimary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    ),
  );
}

/// 全部分类面板：V3 玻璃底部面板（TV/窗口居中 Dialog），网格展示全量分类，
/// 当前分类渐变高亮，点任意分类关面板并返回该分类。
class _AllCategoriesSheet extends StatelessWidget {
  const _AllCategoriesSheet({
    required this.tabs,
    required this.currentId,
    required this.form,
  });
  final List<CatalogCategory> tabs;
  final String? currentId;
  final FormFactor form;

  @override
  Widget build(BuildContext context) {
    final television = form == FormFactor.television;
    final columns = switch (form) {
      FormFactor.phone => 4,
      FormFactor.pad => 6,
      FormFactor.television => 6,
      FormFactor.window => 6,
    };
    final inset = V3.pageInset(form);
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.8,
          ),
          child: V3Glass(
            radius: 24,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (form == FormFactor.phone || form == FormFactor.pad)
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      margin: const EdgeInsets.only(top: 10),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.28),
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                  ),
                Padding(
                  padding: EdgeInsets.fromLTRB(inset, 16, inset, 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          tr('全部分类 · {0} 个', [tabs.length]),
                          style: TextStyle(
                            fontSize: television ? 24 : 20,
                            fontWeight: FontWeight.w800,
                            color: V3.textPrimary,
                          ),
                        ),
                      ),
                      _Pressable(
                        onTap: () => Navigator.of(context).pop(),
                        focusRadius: 999,
                        child: V3Glass(
                          radius: 999,
                          color: Colors.white.withValues(alpha: 0.08),
                          child: const SizedBox(
                            width: 36,
                            height: 36,
                            child: Icon(
                              Icons.close_rounded,
                              size: 19,
                              color: V3.textPrimary,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Flexible(
                  child: GridView.builder(
                    padding: EdgeInsets.fromLTRB(inset, 12, inset, 20),
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: columns,
                      mainAxisSpacing: 10,
                      crossAxisSpacing: 10,
                      mainAxisExtent: television ? 54 : 46,
                    ),
                    itemCount: tabs.length,
                    itemBuilder: (context, i) {
                      final tab = tabs[i];
                      final selected = tab.id == currentId;
                      final label = Text(
                        _categoryLabel(tab),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: television ? 15 : 13.5,
                          fontWeight: selected
                              ? FontWeight.w800
                              : FontWeight.w600,
                          color: V3.textPrimary,
                        ),
                      );
                      return _Pressable(
                        autofocus:
                            selected ||
                            (i == 0 && !tabs.any((t) => t.id == currentId)),
                        onTap: () => Navigator.of(context).pop(tab),
                        focusRadius: 14,
                        child: selected
                            ? DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: V3.accentGradient,
                                  borderRadius: BorderRadius.circular(14),
                                  boxShadow: [
                                    BoxShadow(
                                      color: V3.accentSolid.withValues(
                                        alpha: 0.42,
                                      ),
                                      blurRadius: 16,
                                      offset: const Offset(0, 6),
                                    ),
                                  ],
                                ),
                                child: Center(
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                    ),
                                    child: label,
                                  ),
                                ),
                              )
                            : V3Glass(
                                radius: 14,
                                color: Colors.white.withValues(alpha: 0.06),
                                child: Center(
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                    ),
                                    child: label,
                                  ),
                                ),
                              ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 品牌头 + 搜索框（第二套骨架）。
class _Header extends StatelessWidget {
  const _Header({
    required this.inset,
    required this.onSearch,
    this.onOpenMine,
    this.onXiaozhi,
  });
  final double inset;
  final VoidCallback onSearch;
  final VoidCallback? onOpenMine;
  final VoidCallback? onXiaozhi;

  @override
  Widget build(BuildContext context) => SafeArea(
    bottom: false,
    child: Padding(
      padding: EdgeInsets.fromLTRB(inset, 14, inset, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  ShaderMask(
                    shaderCallback: (rect) =>
                        V3.accentGradient.createShader(rect),
                    child: Text(
                      tr('糖果'),
                      style: const TextStyle(
                        fontSize: 34,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 3,
                        height: 1.1,
                        color: Colors.white,
                        fontFamilyFallback: ['Noto Serif SC'],
                      ),
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    tr('让生活多一点甜'),
                    style: TextStyle(
                      fontSize: 11,
                      letterSpacing: 2.5,
                      color: Colors.white.withValues(alpha: 0.62),
                    ),
                  ),
                ],
              ),
              const Spacer(),
              if (onOpenMine != null)
                _Pressable(
                  onTap: onOpenMine,
                  child: V3Glass(
                    radius: 999,
                    color: Colors.white.withValues(alpha: 0.08),
                    child: const SizedBox(
                      width: 42,
                      height: 42,
                      child: Icon(
                        Icons.person_rounded,
                        size: 21,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 16),
          _Pressable(
            onTap: onSearch,
            child: V3Glass(
              radius: V3.radiusPill,
              color: Colors.white.withValues(alpha: 0.06),
              child: SizedBox(
                height: 50,
                child: Row(
                  children: [
                    const SizedBox(width: 18),
                    Icon(
                      Icons.search_rounded,
                      size: 21,
                      color: Colors.white.withValues(alpha: 0.65),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        tr('搜索剧集、电影、人物或主题'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          color: Colors.white.withValues(alpha: 0.45),
                        ),
                      ),
                    ),
                    if (onXiaozhi != null)
                      GestureDetector(
                        onTap: onXiaozhi,
                        behavior: HitTestBehavior.opaque,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 12,
                          ),
                          child: Icon(
                            Icons.mic_rounded,
                            size: 21,
                            color: V3.accentSolid,
                          ),
                        ),
                      )
                    else
                      const SizedBox(width: 18),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

/// 内嵌圆角 Hero 卡轮播。
class _HeroCard extends StatelessWidget {
  const _HeroCard({
    required this.form,
    required this.items,
    required this.pager,
    required this.index,
    required this.onPageChanged,
    required this.onUserDrag,
    required this.onPlay,
    required this.onDetail,
  });
  final FormFactor form;
  final List<Drama> items;
  final PageController pager;
  final int index;
  final ValueChanged<int> onPageChanged;
  final VoidCallback onUserDrag;
  final void Function(Drama drama) onPlay;
  final void Function(Drama drama) onDetail;

  @override
  Widget build(BuildContext context) {
    // 封面是竖版图：手机用 4/3、平板 3/2 减少裁切；电视/窗口横屏
    // 用固定高度全宽，避免比例算出的宽度不够铺满。
    final card = ClipRRect(
      borderRadius: BorderRadius.circular(V3.radiusHero),
      child: items.isEmpty
          ? const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0xFF241B3D), V3.bgSecondary],
                ),
              ),
              child: Center(
                child: CircularProgressIndicator(color: V3.accentSolid),
              ),
            )
          : Stack(
              fit: StackFit.expand,
              children: [
                NotificationListener<ScrollStartNotification>(
                  onNotification: (notification) {
                    if (notification.dragDetails != null) onUserDrag();
                    return false;
                  },
                  child: PageView.builder(
                    controller: pager,
                    itemCount: items.length,
                    onPageChanged: onPageChanged,
                    itemBuilder: (context, i) => _HeroPage(
                      drama: items[i],
                      onPlay: () => onPlay(items[i]),
                      onDetail: () => onDetail(items[i]),
                    ),
                  ),
                ),
                if (items.length > 1)
                  Positioned(
                    left: 18,
                    bottom: 14,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (var i = 0; i < items.length; i++) ...[
                          AnimatedContainer(
                            duration: V3.medium,
                            curve: V3.ease,
                            width: i == index ? 22 : 7,
                            height: 3,
                            decoration: BoxDecoration(
                              gradient: i == index ? V3.accentGradient : null,
                              color: i == index
                                  ? null
                                  : Colors.white.withValues(alpha: 0.35),
                              borderRadius: BorderRadius.circular(999),
                            ),
                          ),
                          if (i != items.length - 1) const SizedBox(width: 5),
                        ],
                      ],
                    ),
                  ),
              ],
            ),
    );
    return switch (form) {
      FormFactor.phone => AspectRatio(aspectRatio: 4 / 3, child: card),
      FormFactor.pad => AspectRatio(aspectRatio: 3 / 2, child: card),
      FormFactor.television => SizedBox(height: 400, child: card),
      FormFactor.window => SizedBox(height: 440, child: card),
    };
  }
}

class _HeroPage extends StatelessWidget {
  const _HeroPage({
    required this.drama,
    required this.onPlay,
    required this.onDetail,
  });
  final Drama drama;
  final VoidCallback onPlay;
  final VoidCallback onDetail;

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      CoverImage(
        drama: drama,
        repository: AppScope.of(context).repository,
        placeholder: const ColoredBox(color: V3.bgSecondary),
        // 竖版封面裁进横卡时焦点上移，保住人脸不被切。
        alignment: const Alignment(0, -0.45),
        decodeWidth: 720,
      ),
      const DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0x00000000), Color(0xB3000000)],
            stops: [0.5, 1],
          ),
        ),
      ),
      Positioned.fill(
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onDetail,
            splashColor: Colors.transparent,
            highlightColor: Colors.white.withValues(alpha: 0.03),
          ),
        ),
      ),
      Positioned(
        left: 18,
        right: 18,
        bottom: 30,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    drama.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 27,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.4,
                      color: Colors.white,
                      shadows: [
                        Shadow(color: Color(0x80000000), blurRadius: 16),
                      ],
                    ),
                  ),
                  if (drama.description.isNotEmpty) ...[
                    const SizedBox(height: 5),
                    Text(
                      drama.description,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        color: Colors.white.withValues(alpha: 0.85),
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    children: [
                      for (final tag in _tags)
                        V3Glass(
                          radius: 999,
                          color: Colors.black.withValues(alpha: 0.32),
                          blur: 8,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 9,
                              vertical: 3,
                            ),
                            child: Text(
                              tag,
                              style: const TextStyle(
                                fontSize: 11,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            _GradientPill(
              icon: Icons.play_arrow_rounded,
              label: tr('立即观看'),
              onTap: onPlay,
            ),
          ],
        ),
      ),
    ],
  );

  List<String> get _tags => [
    if (drama.category.isNotEmpty) drama.category,
    ...drama.tags.where((tag) => tag != drama.category).take(2),
    if (drama.episodes > 0) tr('共 {0} 集', [drama.episodes]),
  ].take(3).toList();
}

/// 继续观看：与下方海报带一致的竖版海报卡横滑，
/// 卡下剧名 + 已观看至第N集，封面保留集数角标与底部进度条。
class _ContinueRail extends StatelessWidget {
  const _ContinueRail({
    required this.entries,
    required this.width,
    required this.inset,
    required this.onResume,
    this.onOpenAll,
  });
  final List<WatchEntry> entries;
  final double width;
  final double inset;
  final void Function(WatchEntry entry) onResume;
  final VoidCallback? onOpenAll;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _RailHeader(
        title: tr('继续观看'),
        actionLabel: tr('查看全部'),
        onAction: onOpenAll,
        inset: inset,
      ),
      const SizedBox(height: 14),
      SizedBox(
        height: width * 1.5 + 52,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: EdgeInsets.only(right: inset),
          itemCount: entries.length,
          separatorBuilder: (_, _) => const SizedBox(width: 14),
          itemBuilder: (context, i) => _ContinueCard(
            entry: entries[i],
            width: width,
            onTap: () => onResume(entries[i]),
          ),
        ),
      ),
    ],
  );
}

class _ContinueCard extends StatelessWidget {
  const _ContinueCard({
    required this.entry,
    required this.width,
    required this.onTap,
  });
  final WatchEntry entry;
  final double width;
  final VoidCallback onTap;

  double get _progress {
    final byTime = entry.duration > 0 ? entry.position / entry.duration : 0.0;
    final byEpisode = entry.drama.episodes > 0
        ? entry.episode / entry.drama.episodes
        : 0.0;
    return math.max(byTime, byEpisode).clamp(0.0, 1.0).toDouble();
  }

  @override
  Widget build(BuildContext context) => SizedBox(
    width: width,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _Pressable(
          onTap: onTap,
          child: SizedBox(
            width: width,
            height: width * 1.5,
            child: Stack(
              fit: StackFit.expand,
              children: [
                DramaCover(
                  drama: entry.drama,
                  radius: V3.radiusPoster,
                  details: false,
                  exploreBlur: true,
                ),
                Positioned(
                  right: 8,
                  top: 8,
                  child: V3Glass(
                    radius: 999,
                    color: Colors.black.withValues(alpha: 0.42),
                    blur: 8,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      child: Text(
                        tr('第 {0} 集', [entry.episode]),
                        style: const TextStyle(
                          fontSize: 11,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  height: 36,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Colors.transparent,
                          Colors.black.withValues(alpha: 0.55),
                        ],
                      ),
                      borderRadius: const BorderRadius.vertical(
                        bottom: Radius.circular(V3.radiusPoster),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  left: 8,
                  right: 8,
                  bottom: 8,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: LinearProgressIndicator(
                      value: _progress,
                      minHeight: 3.5,
                      backgroundColor: Colors.white.withValues(alpha: 0.25),
                      valueColor: const AlwaysStoppedAnimation(V3.accentSolid),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          entry.drama.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            height: 1.25,
            color: V3.textPrimary,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          tr('已观看至第 {0} 集', [entry.episode]),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 12, color: V3.textTertiary),
        ),
      ],
    ),
  );
}

class _RailHeader extends StatelessWidget {
  const _RailHeader({
    required this.title,
    required this.inset,
    this.actionLabel,
    this.actionIcon,
    this.onAction,
    this.onTitleTap,
  });
  final String title;
  final double inset;
  final String? actionLabel;
  final IconData? actionIcon;
  final VoidCallback? onAction;

  /// 分类板块：标题带 > 箭头，点标题进发现页对应分类。
  final VoidCallback? onTitleTap;

  @override
  Widget build(BuildContext context) {
    final titleText = Text(
      title,
      style: const TextStyle(
        fontSize: 19,
        fontWeight: FontWeight.w700,
        letterSpacing: -0.3,
        color: V3.textPrimary,
      ),
    );
    return Padding(
      padding: EdgeInsets.only(right: inset),
      child: Row(
        children: [
          if (onTitleTap != null)
            _Pressable(
              onTap: onTitleTap,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    titleText,
                    const SizedBox(width: 2),
                    const Icon(
                      Icons.chevron_right_rounded,
                      size: 20,
                      color: V3.textTertiary,
                    ),
                  ],
                ),
              ),
            )
          else
            titleText,
          const Spacer(),
          if (onAction != null && actionLabel != null)
            _Pressable(
              onTap: onAction,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(actionLabel!, style: V3.caption(context)),
                    const SizedBox(width: 2),
                    Icon(
                      actionIcon ?? Icons.chevron_right_rounded,
                      size: 16,
                      color: V3.textTertiary,
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 海报横滑带；榜单带名次角标，卡片点击进详情。
class _Rail extends StatelessWidget {
  const _Rail({
    required this.title,
    required this.items,
    required this.width,
    required this.inset,
    required this.onOpen,
    this.actionLabel,
    this.actionIcon,
    this.onAction,
    this.onTitleTap,
    this.rankOf,
  });
  final String title;
  final List<Drama> items;
  final double width;
  final double inset;
  final void Function(Drama drama) onOpen;
  final String? actionLabel;
  final IconData? actionIcon;
  final VoidCallback? onAction;
  final VoidCallback? onTitleTap;
  final int? Function(Drama drama)? rankOf;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _RailHeader(
        title: title,
        inset: inset,
        actionLabel: actionLabel,
        actionIcon: actionIcon,
        onAction: onAction,
        onTitleTap: onTitleTap,
      ),
      const SizedBox(height: 14),
      SizedBox(
        height: width * 1.5 + 52,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: EdgeInsets.only(right: inset),
          itemCount: items.length,
          separatorBuilder: (_, _) => const SizedBox(width: 14),
          itemBuilder: (context, i) => _PosterCard(
            drama: items[i],
            width: width,
            rank: rankOf?.call(items[i]),
            onTap: () => onOpen(items[i]),
          ),
        ),
      ),
    ],
  );
}

class _PosterCard extends StatelessWidget {
  const _PosterCard({
    required this.drama,
    required this.width,
    required this.onTap,
    this.rank,
  });
  final Drama drama;
  final double width;
  final VoidCallback onTap;
  final int? rank;

  String get _sub {
    final meta = [
      if (drama.category.isNotEmpty) drama.category,
      if (drama.episodes > 0) tr('共 {0} 集', [drama.episodes]),
    ].join(' · ');
    return meta.isNotEmpty ? meta : drama.description;
  }

  @override
  Widget build(BuildContext context) => SizedBox(
    width: width,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _Pressable(
          onTap: onTap,
          child: SizedBox(
            width: width,
            height: width * 1.5,
            child: Stack(
              fit: StackFit.expand,
              children: [
                DramaCover(
                  drama: drama,
                  radius: V3.radiusPoster,
                  details: false,
                  exploreBlur: true,
                ),
                if (rank case final rank?)
                  Positioned(
                    left: 8,
                    top: 8,
                    child: V3Glass(
                      radius: 9,
                      color: Colors.black.withValues(alpha: 0.42),
                      blur: 8,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        child: Text(
                          '$rank',
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w800,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  ),
                if (drama.score.isNotEmpty)
                  Positioned(
                    right: 8,
                    bottom: 8,
                    child: V3Glass(
                      radius: 999,
                      color: Colors.black.withValues(alpha: 0.42),
                      blur: 8,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 3,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.star_rounded,
                              size: 12,
                              color: V3.rating,
                            ),
                            const SizedBox(width: 3),
                            Text(
                              drama.score,
                              style: const TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: Colors.white,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          drama.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            height: 1.25,
            color: V3.textPrimary,
          ),
        ),
        if (_sub.isNotEmpty) ...[
          const SizedBox(height: 2),
          Text(
            _sub,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12, color: V3.textTertiary),
          ),
        ],
      ],
    ),
  );
}

class _GradientPill extends StatelessWidget {
  const _GradientPill({
    required this.icon,
    required this.label,
    required this.onTap,
  });
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => _Pressable(
    onTap: onTap,
    child: DecoratedBox(
      decoration: BoxDecoration(
        gradient: V3.accentGradient,
        borderRadius: BorderRadius.circular(V3.radiusPill),
        boxShadow: [
          BoxShadow(
            color: V3.accentSolid.withValues(alpha: 0.42),
            blurRadius: 18,
            offset: const Offset(0, 7),
          ),
        ],
      ),
      child: SizedBox(
        height: 44,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 22),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 20, color: Colors.white),
              const SizedBox(width: 6),
              Text(
                label,
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  color: Colors.white,
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

/// 按压缩放（规范 1.5：手机按压缩放 0.97，150ms）；
/// 电视/键盘焦点：放大 1.05 + 紫色描边光晕，确认键触发。
class _Pressable extends StatefulWidget {
  const _Pressable({
    required this.child,
    this.onTap,
    this.focusRadius = 18,
    this.autofocus = false,
  });
  final Widget child;
  final VoidCallback? onTap;
  final double focusRadius;
  final bool autofocus;

  @override
  State<_Pressable> createState() => _PressableState();
}

class _PressableState extends State<_Pressable> {
  bool _down = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) => Focus(
    autofocus: widget.autofocus,
    onFocusChange: (focused) {
      setState(() => _focused = focused);
      if (focused) {
        Scrollable.ensureVisible(
          context,
          alignment: 0.5,
          duration: V3.medium,
          curve: V3.ease,
        );
      }
    },
    onKeyEvent: (_, event) {
      if (event is KeyUpEvent) return KeyEventResult.ignored;
      final key = event.logicalKey;
      if (key == LogicalKeyboardKey.enter ||
          key == LogicalKeyboardKey.select ||
          key == LogicalKeyboardKey.space ||
          key == LogicalKeyboardKey.numpadEnter) {
        widget.onTap?.call();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    },
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onTap,
      onTapDown: (_) => setState(() => _down = true),
      onTapUp: (_) => setState(() => _down = false),
      onTapCancel: () => setState(() => _down = false),
      child: AnimatedScale(
        scale: _down ? 0.97 : (_focused ? 1.05 : 1),
        duration: V3.short,
        curve: V3.ease,
        child: AnimatedContainer(
          duration: V3.short,
          curve: V3.ease,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(widget.focusRadius),
            border: _focused
                ? Border.all(color: V3.accentSolid, width: 2)
                : null,
            boxShadow: _focused
                ? [
                    BoxShadow(
                      color: V3.accentSolid.withValues(alpha: 0.45),
                      blurRadius: 22,
                      offset: const Offset(0, 8),
                    ),
                  ]
                : null,
          ),
          child: widget.child,
        ),
      ),
    ),
  );
}
