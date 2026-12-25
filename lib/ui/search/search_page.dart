import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../aggregate_search.dart';
import '../../catalog_sort.dart';
import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../drama_feed.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../ranking_models.dart';
import '../../source_catalog.dart';
import '../app_scope.dart';
import '../detail/detail_page.dart';
import '../shell/app_shell.dart';
import '../theme/motion.dart';
import '../widgets/cover_image.dart';
import '../widgets/drama_grid.dart';
import '../widgets/drama_tile.dart';
import '../widgets/explicit_zone_focus.dart';
import '../widgets/follow_button.dart';
import '../widgets/focus_ring.dart';
import '../widgets/letter_keyboard.dart';
import '../widgets/motion/motion_widgets.dart';
import '../widgets/search_field.dart';
import '../widgets/source_switch_sheet.dart';
import '../widgets/status_view.dart';

/// 当前站源的热搜榜：只认站源自己声明的热搜榜单（榜名含「热搜」
/// 或榜单 id 含 hot_search/hotsearch），优先「全部」组。
/// 没有热搜榜的站源返回空，搜索空态就不显示热搜区，不造假词。
RankingBoard? pickHotSearchBoard(List<RankingBoard> boards, String source) {
  final candidates = [
    for (final board in boards)
      if (board.source == source &&
          (board.name.contains('热搜') ||
              board.id.contains('hot_search') ||
              board.id.contains('hotsearch')))
        board,
  ];
  if (candidates.isEmpty) return null;
  for (final board in candidates) {
    if (board.group == 'all') return board;
  }
  return candidates.first;
}

/// 热搜词：榜单条目标题去重限量，空标题不进空态。
List<String> hotSearchWords(RankingPage page, {int limit = 10}) {
  final words = <String>[];
  final seen = <String>{};
  for (final item in page.items) {
    // 热搜词只取剧集行标题；角色行不冒充热搜词。
    final title = item.drama?.title.trim() ?? '';
    if (title.isEmpty || !seen.add(title)) continue;
    words.add(title);
    if (words.length >= limit) break;
  }
  return words;
}

class SearchPage extends StatefulWidget {
  const SearchPage({
    super.key,
    required this.store,
    required this.source,
    this.query = '',
  });
  final LocalStore store;
  final SourceSite source;
  final String query;

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  late final _controller = TextEditingController(text: widget.query);
  final _focus = FocusNode();

  /// 显式焦点段表（TV/pad）：左字母键盘（键位表）↔ 右列
  /// 输入框 → 模式胶囊 → 正文区（联想/最近+热搜列表/
  /// 聚合行列/本站网格/状态钮）。区内逐格、边缘走段表
  /// 出口（键盘右边缘进正文、正文左边缘回键盘记忆格、
  /// 网格首行上回模式胶囊），不再几何跨区。手机/PC 不接。
  final _pool = FocusNodePool();
  bool _pageHadFocus = false;
  FocusNode? _lastFocusNode;
  String? _lastZoneKey;
  int _lastKeyIndex = 5;
  final _suggestScroll = ScrollController();
  final _recentScroll = ScrollController();

  /// 空态热搜独立控制器：与最近区共用会在 FadeSwitcher
  /// 过渡期（手机/PC）双挂同一 controller 双 client。
  final _emptyHotScroll = ScrollController();
  final _aggScroll = ScrollController();

  /// 聚合 TV 分组展开态（归一化标题键为键，首组默认展开；
  /// 流式到达新变体使组显示标题换拼写时展开态不丢）：
  /// 自写组头行进段表，不用 ExpansionTile 的不可登记焦点。
  final _aggExpanded = <String>{};
  bool _aggExpandInit = false;

  /// 提交后等结果到达落正文入口（网格首格/组头/状态钮）：
  /// 结果异步到达时 autofocus 不抢已有键盘焦点，不登记
  /// 就会停在确定键上进不了正文。模式胶囊切模式提交不
  /// 登记，焦点留胶囊可切回；等待期改词/移回模式/输入框
  /// 取消登记，不抢焦。
  bool _pendingBodyFocus = false;
  bool _pendingBodyFocusScheduled = false;

  /// pad 聚合网格列数（builder 写入，段表判定用）与
  /// 网格/站源栏当前稳定键序（builder 写入，段表按稳定
  /// id 反查下标导航）：流式结果插入/重排时焦点节点绑
  /// 剧（站源+剧 id）/站源 id，不绑下标，下标平移不串焦。
  int _aggGridColumns = 1;
  List<String> _aggGridIds = const [];
  List<String> _aggRailIds = const [''];
  String? _aggGridMemoryKey;

  void _focusChanged() {
    final primary = FocusManager.instance.primaryFocus;
    final nodeContext = primary?.context;
    if (primary == null || primary is FocusScopeNode || nodeContext == null) {
      return;
    }
    var inside = false;
    nodeContext.visitAncestorElements((element) {
      if (element == context) {
        inside = true;
        return false;
      }
      return true;
    });
    if (!inside) return;
    _pageHadFocus = true;
    _lastFocusNode = primary;
    final key = _pool.keyOf(primary);
    if (key != null) _lastZoneKey = key;
    // pad 网格记忆格按剧稳定键记：流式插入后站源栏右键
    // 回原剧，不回原下标的新剧。
    if (key != null && key.startsWith('aggGrid|')) {
      _aggGridMemoryKey = key.substring('aggGrid|'.length);
    }
  }

  /// 页脚重试钮 TV 六键链：网格末行下键落重试钮，
  /// 上键/ error 消失回原末行格（见 FeedFooter）。
  final _footerRetryFocus = FocusNode(debugLabel: 'search-footer-retry');
  final _gridFocusHandle = DramaGridFocusHandle();
  int _footerReturnIndex = 0;

  bool _footerDown(DramaFeed feed, int index) {
    if (feed.error.isEmpty || feed.loadingMore) return false;
    _footerReturnIndex = index;
    if (focusNodeAttached(_footerRetryFocus)) {
      revealFocus(_footerRetryFocus);
    } else {
      ensureFocus(
        _footerRetryFocus,
        scrollIntoView: () => _gridFocusHandle.scrollGrid(1),
        fallback: () => _gridFocusHandle.focusIndex(index),
      );
    }
    return true;
  }

  late AppRepository _repository;
  late SourceCatalog _catalog;
  DramaFeed? _results;
  String _submitted = '';
  List<String> _suggestions = const [];

  /// 空态热搜词（当前源热搜榜真数据）；无榜/失败/空榜时保持空，
  /// 空态区整段隐藏。空词联想接口实证不返热搜（红果空词 500），
  /// 不拿它凑数。
  List<String> _hotWords = const [];
  Timer? _debounce;
  int _suggestion = 0;
  final _shownSuggestions = <Object>{};
  bool _ready = false;

  /// 聚合搜索（全部站源）/ 本站搜索。多站源时默认聚合（FongMi
  /// 聚搜），单站源退化为本站。
  bool _aggregate = false;
  AggregateProgress? _aggProgress;
  // 聚合结果按站源筛选（左栏）：''=全部，每组只露最佳一份。
  String _aggSource = '';
  StreamSubscription<AggregateProgress>? _aggSub;

  bool get _canAggregate =>
      widget.store.sources.where((site) => site.pagedSearch).length > 1;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_focusChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_ready) return;
    _ready = true;
    _repository = AppScope.of(context).repository;
    _catalog = SourceCatalog(_repository, widget.source);
    // 记住上次聚合/本站选择；从未选过才多站源默认聚合。
    _aggregate = _canAggregate && (widget.store.searchAggregate ?? true);
    // 带词进来也要备热搜：无结果空态下可直接点热搜换词。
    unawaited(_loadHotWords());
    if (widget.query.trim().isNotEmpty) _submit(widget.query);
  }

  Future<void> _loadHotWords() async {
    try {
      final boards = await _repository.rankingBoards();
      final board = pickHotSearchBoard(boards, widget.source.id);
      if (board == null) return;
      final words = hotSearchWords(await _repository.rankings(board));
      if (mounted && words.isNotEmpty) {
        setState(() => _hotWords = words);
      }
    } catch (_) {
      // 热搜加载失败就保持干净空态，不报错、不占位。
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _suggestion++;
    unawaited(_repository.cancelSuggestions());
    _results?.dispose();
    unawaited(_aggSub?.cancel());
    FocusManager.instance.removeListener(_focusChanged);
    _pool.dispose();
    _suggestScroll.dispose();
    _recentScroll.dispose();
    _emptyHotScroll.dispose();
    _aggScroll.dispose();
    _controller.dispose();
    _focus.dispose();
    _footerRetryFocus.dispose();
    super.dispose();
  }

  /// 删除/清空正聚焦控件后的显式还焦：被删节点仍是
  /// primaryFocus（只是已脱离焦点树），rescueZoneFocus
  /// 只救掉回 scope 的悬空、会误判焦点还在而放行，焦点
  /// 就停在已消失的删除钮上。故这里认脱离/被删键/scope
  /// 三种悬空，下一帧落目标；用户已自行移到别的真实
  /// 节点则不抢。
  void _refocusAfterRemoval(
    FocusNode target, {
    Set<String> removed = const {},
  }) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || pageRouteCovered(context)) return;
      final primary = FocusManager.instance.primaryFocus;
      final key = _pool.keyOf(primary);
      final stranded =
          primary == null ||
          primary is FocusScopeNode ||
          !focusNodeAttached(primary) ||
          (key != null && removed.contains(key));
      if (!stranded) return;
      if (focusNodeAttached(target) && target.canRequestFocus) {
        target.requestFocus();
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _forget(String query, [int? index]) {
    unawaited(HapticFeedback.selectionClick());
    // 删的正是聚焦行：不等落盘完成，按预测剩余列表立即
    // 还焦（同下标词节点删后自动改绑下一词，末词落上一
    // 词，无剩余落热搜首词/输入框）。落盘慢/写链排队时
    // 焦点不悬在将删行上；落盘后下面的还焦再兜一遍，
    // 焦点已在目标词上时不抢。焦点在别处（触摸点删）
    // 不动焦点。
    if (index != null && _isRemote(context)) {
      final primaryKey = _pool.keyOf(FocusManager.instance.primaryFocus);
      if (primaryKey == 'recent|$index' ||
          primaryKey == 'recentDel|$index') {
        final remaining = [
          for (final entry in widget.store.recentSearches)
            if (entry != query) entry,
        ];
        final target = remaining.isNotEmpty
            ? 'recent|${index.clamp(0, remaining.length - 1)}'
            : _hotWords.isNotEmpty
            ? 'hot|0'
            : null;
        _refocusAfterRemoval(
          target == null ? _focus : _pool.node(target),
          removed: {'recent|$index', 'recentDel|$index'},
        );
      }
    }
    unawaited(
      widget.store.forgetSearch(query).then((_) {
        if (!mounted || index == null || !_isRemote(context)) return;
        // 删除正聚焦的最近词：落同下标下一词（末词删后
        // 落上一词）/热搜首词/输入框，不悬空。
        final recent = widget.store.recentSearches;
        final target = recent.isNotEmpty
            ? 'recent|${index.clamp(0, recent.length - 1)}'
            : _hotWords.isNotEmpty
            ? 'hot|0'
            : null;
        _refocusAfterRemoval(
          target == null ? _focus : _pool.node(target),
          removed: {'recent|$index', 'recentDel|$index'},
        );
      }).catchError((Object _) {}),
    );
  }

  void _clearRecent() {
    // 同 _forget：清空钮正聚焦时不等落盘立即落热搜首词/
    // 输入框，落盘后还焦兜底。
    if (_isRemote(context) &&
        _pool.keyOf(FocusManager.instance.primaryFocus) == 'clear') {
      _refocusAfterRemoval(
        _hotWords.isNotEmpty ? _pool.node('hot|0') : _focus,
        removed: const {'clear'},
      );
    }
    unawaited(
      widget.store.clearRecentSearches().then((_) {
        if (!mounted || !_isRemote(context)) return;
        _refocusAfterRemoval(
          _hotWords.isNotEmpty ? _pool.node('hot|0') : _focus,
          removed: const {'clear'},
        );
      }).catchError((Object _) {}),
    );
  }

  void _submit(String text) {
    final query = text.trim();
    if (query.isEmpty) return;
    // 键盘确定/联想/最近/热搜/重试/带词进来提交：结果
    // 到达落正文入口；模式胶囊切模式提交留焦胶囊。
    final primaryKey = _pool.keyOf(FocusManager.instance.primaryFocus);
    _pendingBodyFocus =
        _isRemote(context) && !(primaryKey?.startsWith('mode|') ?? false);
    _controller.text = query;
    _focus.unfocus();
    _debounce?.cancel();
    _suggestion++;
    unawaited(
      widget.store
          .rememberSearch(query, source: widget.source.id)
          .catchError((Object _) {}),
    );
    _results?.dispose();
    _results = null;
    unawaited(_aggSub?.cancel());
    _aggSub = null;
    _aggProgress = null;
    _aggSource = '';
    _aggExpanded.clear();
    _aggExpandInit = false;
    _aggGridMemoryKey = null;
    _aggGridIds = const [];
    _aggRailIds = const [''];
    // 上一轮聚合的稳定键节点整批释放，节点池不随搜索
    // 轮次累积；提交时焦点在键盘/模式胶囊，不在聚合行。
    _pool.pruneWhere(
      (key) =>
          key.startsWith('aggHeader|') ||
          key.startsWith('aggRow|') ||
          key.startsWith('aggFollow|') ||
          key.startsWith('aggGrid|') ||
          key.startsWith('rail|'),
    );
    if (_aggregate && _canAggregate) {
      _aggSub = AggregateSearch(_repository, widget.store).search(query).listen(
        (progress) {
          if (mounted) setState(() => _aggProgress = progress);
        },
      );
      setState(() {
        _submitted = query;
        _suggestions = const [];
      });
      return;
    }
    final results = _results = DramaFeed(
      load: (page, _) => _catalog.search(query, page: page),
    )..addListener(() => setState(() {}));
    unawaited(results.reload());
    setState(() {
      _submitted = query;
      _suggestions = const [];
    });
  }

  void _changed(String text) {
    // 等待结果期间改词：取消提交落焦，焦点留键盘/输入框。
    _pendingBodyFocus = false;
    _debounce?.cancel();
    final query = text.trim();
    final generation = ++_suggestion;
    if (!widget.source.searchSuggestions || query.isEmpty) {
      setState(() => _suggestions = const []);
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 250), () async {
      try {
        final items = await _repository.suggestions(widget.source.id, query);
        if (mounted && generation == _suggestion) {
          setState(() => _suggestions = items);
        }
      } catch (_) {}
    });
  }

  void _open(Drama drama, {bool autoplay = false}) => openPage<void>(
    context,
    (_) => DetailPage(store: widget.store, drama: drama, autoplay: autoplay),
  );

  /// 版式认 tvLayout；内置字母键盘只真 TV（_keyboardPanel
  /// 认 television），PC 搜索框真键盘打字、autofocus。
  bool get _tvLayout => AppScope.tvLayoutOf(context);

  /// TV 页边距：overscan 只真 TV，PC 用 16（315 收窄）。
  double get _inset =>
      AppScope.pcTvLayoutOf(context) ? pcContentInset : televisionInset;

  List<DramaContextAction> _contextActions(Drama drama) =>
      dramaContextActions(
        context,
        widget.store,
        drama,
        onDetail: () => _open(drama),
        onPlay: () => _open(drama, autoplay: true),
      );

  bool get _keyboardPanel =>
      AppScope.of(context).television && widget.store.televisionKeyboard;

  bool get _suggesting =>
      _suggestions.isNotEmpty && _controller.text.trim() != _submitted;

  bool get _aggShowing =>
      _aggregate &&
      _submitted.isNotEmpty &&
      _controller.text.trim() == _submitted;

  /// 模式胶囊当前是否渲染（联想态不渲染，其余正文态渲染）。
  bool get _modeChipsShown => _canAggregate && !_suggesting;

  String get _modeKey => 'mode|${_aggregate ? 0 : 1}';

  /// 聚合剧稳定键：站源+剧 id。流式分组重排/插入时
  /// 焦点节点、widget key、记忆格都认它，不认下标。
  static String _aggDramaKey(Drama drama) => '${drama.source}|${drama.id}';

  /// 聚合组稳定键：归一化标题（分组键本身，变体到达
  /// 使显示标题换拼写也不变）。
  static String _aggGroupKey(AggregateGroup group) =>
      AggregateSearch.titleKey(group.title);

  /// 聚合 TV 扁平条目：(是否组头, 组下标, 版本下标)。
  /// 下标只作当帧渲染/导航定位，焦点身份走 [_aggEntryKey]。
  List<(bool, int, int)> get _aggEntries {
    final progress = _aggProgress;
    if (progress == null) return const [];
    final entries = <(bool, int, int)>[];
    for (final (groupIndex, group) in progress.groups.indexed) {
      if (group.variants.length == 1) {
        entries.add((false, groupIndex, 0));
      } else {
        entries.add((true, groupIndex, -1));
        if (_aggExpanded.contains(_aggGroupKey(group))) {
          for (var v = 0; v < group.variants.length; v++) {
            entries.add((false, groupIndex, v));
          }
        }
      }
    }
    return entries;
  }

  /// 扁平条目的段表稳定键（组头认组、行/追剧钮认剧）。
  String _aggEntryKey(
    (bool, int, int) entry, {
    bool followCol = false,
  }) {
    final groups = _aggProgress!.groups;
    final group = groups[entry.$2];
    if (entry.$1) return 'aggHeader|${_aggGroupKey(group)}';
    final drama = group.variants[entry.$3];
    return '${followCol ? 'aggFollow' : 'aggRow'}|${_aggDramaKey(drama)}';
  }

  /// pad 聚合数据：站源栏序（按结果数）、当前筛选站源、
  /// 网格条目。builder 与段表入口共用同一份推导，
  /// 入口键与渲染键不分叉。
  ({
    List<String> sources,
    Map<String, int> counts,
    String selected,
    List<(Drama, String)> items,
  })
  _aggGridData(AggregateProgress progress) {
    final counts = <String, int>{};
    for (final group in progress.groups) {
      for (final drama in group.variants) {
        counts[drama.source] = (counts[drama.source] ?? 0) + 1;
      }
    }
    final sources = counts.keys.toList()
      ..sort((a, b) => counts[b]!.compareTo(counts[a]!));
    final selected = sources.contains(_aggSource) ? _aggSource : '';
    final items = <(Drama, String)>[
      if (selected.isEmpty)
        for (final group in progress.groups)
          (
            group.first,
            group.variants.length > 1
                ? tr('{0} 个站源可看', [group.variants.length])
                : SourceSite.byId(group.first.source).name,
          )
      else
        for (final group in progress.groups)
          for (final drama in group.variants)
            if (drama.source == selected)
              (
                drama,
                [
                  if (drama.episodeLabel.isNotEmpty) drama.episodeLabel,
                  if (drama.category.isNotEmpty) drama.category,
                ].join(' · '),
              ),
    ];
    return (
      sources: sources,
      counts: counts,
      selected: selected,
      items: items,
    );
  }

  /// pad 网格稳定键解析到当帧条目：原剧仍在网格认原剧；
  /// 「全部」模式组首变体被流式到达的更优变体顶替、原剧
  /// 不再露面时，落同组新首变体（同一部剧），不跳回顶部
  /// 第一格。查不到返回 null。
  String? _aggResolveGridKey(String stable) {
    if (_aggGridIds.contains(stable)) return stable;
    final progress = _aggProgress;
    if (progress == null) return null;
    String? groupKey;
    for (final group in progress.groups) {
      if (group.variants.any((drama) => _aggDramaKey(drama) == stable)) {
        groupKey = _aggGroupKey(group);
        break;
      }
    }
    if (groupKey == null) return null;
    for (final item in _aggGridData(progress).items) {
      if (AggregateSearch.titleKey(item.$1.title) == groupKey) {
        return _aggDramaKey(item.$1);
      }
    }
    return null;
  }

  /// 正文区入口键；null 表示正文无落点（加载中/纯空态），
  /// 'grid' 表示本站网格首格（走网格把手落焦）。
  String? get _bodyEntryKey {
    if (_suggesting) return 'suggest|0';
    if (_aggShowing) {
      final progress = _aggProgress;
      if (progress == null ||
          (progress.groups.isEmpty && !progress.finished)) {
        return null;
      }
      if (progress.groups.isEmpty) return 'status';
      if (_tvLayout) {
        final entries = _aggEntries;
        if (entries.isEmpty) return null;
        return _aggEntryKey(entries.first);
      }
      final items = _aggGridData(progress).items;
      return items.isEmpty
          ? null
          : 'aggGrid|${_aggDramaKey(items.first.$1)}';
    }
    final results = _results;
    if (results == null) {
      if (widget.store.recentSearches.isNotEmpty) return 'clear';
      if (_hotWords.isNotEmpty) return 'hot|0';
      return null;
    }
    if (results.items.isEmpty) {
      return results.loading ? null : 'status';
    }
    return 'grid';
  }

  bool _goKey(String? key, FocusNode? current) {
    if (key == null) return false;
    if (key == 'grid') return _gridFocusHandle.focusIndex(0);
    if (key == 'field') {
      revealFocus(_focus);
      return true;
    }
    // 懒列表目标先滚向估算位置再重试落焦。
    final parts = key.split('|');
    final index = int.tryParse(parts.last) ?? 0;
    void Function()? scroll;
    switch (parts.first) {
      case 'suggest':
        scroll = () => _jump(_suggestScroll, index * 56);
      case 'recent' || 'recentDel' || 'clear':
        scroll = () => _jump(_recentScroll, index * 56);
      case 'hot':
        // 空态热搜与最近区热搜是两个列表/控制器，按当前
        // 正文状态选（无结果空态走空态热搜控制器）。
        final emptyHot =
            _results != null && _results!.items.isEmpty && !_aggShowing;
        scroll = () => _jump(
          emptyHot ? _emptyHotScroll : _recentScroll,
          index * 56,
        );
      case 'aggRow' || 'aggFollow' || 'aggHeader':
        // 稳定键反查当帧下标估算滚动位置；查不到（条目
        // 已消失）不滚，zoneFocus 落不成回当前格。
        final entries = _aggEntries;
        var at = -1;
        for (var i = 0; i < entries.length; i++) {
          if (_aggEntryKey(entries[i], followCol: parts.first == 'aggFollow') ==
              key) {
            at = i;
            break;
          }
        }
        if (at >= 0) scroll = () => _jump(_aggScroll, at * 76);
    }
    return zoneFocus(
      _pool.node(key),
      scrollIntoView: scroll,
      fallback: current == null ? null : () => revealFocus(current),
    );
  }

  /// 提交落焦兑现：正文入口就绪（结果/组/空态状态钮）
  /// 后下一帧落焦；等待期焦点已移回模式胶囊/输入框或
  /// 改了词则取消，不抢。入口未就绪（加载中）继续等
  /// 下一次 build。
  void _schedulePendingBodyFocus() {
    if (!_pendingBodyFocus || _pendingBodyFocusScheduled) return;
    if (_controller.text.trim() != _submitted) {
      _pendingBodyFocus = false;
      return;
    }
    final entry = _bodyEntryKey;
    if (entry == null) return;
    _pendingBodyFocusScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pendingBodyFocusScheduled = false;
      if (!mounted || !_pendingBodyFocus || pageRouteCovered(context)) {
        return;
      }
      final primary = FocusManager.instance.primaryFocus;
      final primaryKey = _pool.keyOf(primary);
      if (primary == _focus ||
          (primaryKey?.startsWith('mode|') ?? false) ||
          _controller.text.trim() != _submitted) {
        _pendingBodyFocus = false;
        return;
      }
      final ready = _bodyEntryKey;
      if (ready == null) return;
      _pendingBodyFocus = false;
      _goKey(ready, null);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _jump(ScrollController controller, double offset) {
    if (!controller.hasClients) return;
    controller.jumpTo(
      offset.clamp(
        controller.position.minScrollExtent,
        controller.position.maxScrollExtent,
      ),
    );
  }

  /// 正文左边缘出口：TV 键盘面板回记忆格；pad 回侧栏；
  /// TV 无键盘停住（返回走返回键）。
  void _exitLeft() {
    if (_keyboardPanel) {
      _goKey('key|$_lastKeyIndex', null);
    } else if (AppScope.formFactorOf(context) == FormFactor.pad) {
      AppShellState.of(context)?.focusSideHome();
    }
  }

  /// 正文首行上键落点：模式选中胶囊 → 输入框。
  String get _aboveBodyKey => _modeChipsShown ? _modeKey : 'field';

  /// 遥控形态（TV/pad）：空态落点只给遥控形态，手机/PC 不动。
  bool _isRemote(BuildContext context) {
    final form = AppScope.formFactorOf(context);
    // PC 全套照 TV：方向键段表生效，输入框光标键让行。
    return AppScope.tvLayoutOf(context) || form == FormFactor.pad;
  }

  /// 正文切换：TV/pad 不用 FadeSwitcher——AnimatedSwitcher
  /// 过渡期新旧子树同挂，池节点（hot|/mode| 等）与
  /// _recentScroll 双挂会 detach 悬空/双 client assert，
  /// 清空提交词回最近区焦点悬空；遥控形态直接换子树，
  /// 手机/PC 保留淡入过渡。
  Widget _bodySwitcher(BuildContext context, Widget child) =>
      _isRemote(context) ? child : FadeSwitcher(child: child);

  /// TV/pad 显式段表方向键（见 _pool 注释）。本站网格与
  /// 卡内追剧钮的内层显式链先接，边缘冒泡到这里走段表
  /// 出口；输入框光标左右让行。手机/PC 不接。
  KeyEventResult _remoteKey(KeyEvent event) {
    if (event is KeyUpEvent || !_isRemote(context)) {
      return KeyEventResult.ignored;
    }
    final direction = arrowDirectionOf(event);
    if (direction == null || textFieldKeepsKey(event.logicalKey)) {
      return KeyEventResult.ignored;
    }
    if (pageRouteCovered(context)) return KeyEventResult.ignored;
    var current = zoneCurrentNode(
      (node) =>
        _pool.keyOf(node) != null || node == _focus || node == _footerRetryFocus,
    );
    // pad 聚合卡追剧钮节点在卡内自建：认上次段表落点
    // （卡格）处理钮下/右，钮上/左已由卡内链回卡。
    String? followGridKey;
    if (current == null) {
      final primary = FocusManager.instance.primaryFocus;
      if (primary?.debugLabel == 'poster-follow' &&
          (_lastZoneKey?.startsWith('aggGrid|') ?? false)) {
        followGridKey = _lastZoneKey;
        current = _pool.node(followGridKey!);
      } else if (primary == null || primary is FocusScopeNode) {
        _goKey(_keyboardPanel ? 'key|0' : 'field', null);
        return KeyEventResult.handled;
      } else {
        return KeyEventResult.ignored;
      }
    }
    final key =
        followGridKey ??
        (current == _focus
            ? 'field'
            : current == _footerRetryFocus
            ? 'footer'
            : _pool.keyOf(current)!);
    final parts = key.split('|');
    final zone = parts.first;
    final index = int.tryParse(parts.last) ?? 0;
    void go(String? target) => _goKey(target, current);
    final recentCount = widget.store.recentSearches.length;

    switch (zone) {
      case 'key':
        final target = letterKeyboardTarget(index, direction);
        if (target != null && target >= 0) {
          _lastKeyIndex = target;
          go('key|$target');
        } else if (target == -1) {
          _lastKeyIndex = index;
          // 右边缘进正文入口；正文无落点（加载）进模式/输入框。
          go(_bodyEntryKey ?? (_modeChipsShown ? _modeKey : 'field'));
        }
        // 左边缘/上下边缘停住。
      case 'field':
        if (direction == TraversalDirection.left) {
          _exitLeft();
        } else if (direction == TraversalDirection.down) {
          go(_modeChipsShown ? _modeKey : _bodyEntryKey);
        }
      case 'mode':
        if (direction == TraversalDirection.left) {
          index > 0 ? go('mode|${index - 1}') : _exitLeft();
        } else if (direction == TraversalDirection.right) {
          if (index == 0) go('mode|1');
        } else if (direction == TraversalDirection.up) {
          go('field');
        } else {
          go(_bodyEntryKey);
        }
      case 'suggest':
        if (direction == TraversalDirection.up) {
          index > 0 ? go('suggest|${index - 1}') : go('field');
        } else if (direction == TraversalDirection.down) {
          if (index + 1 < _suggestions.length) go('suggest|${index + 1}');
        } else if (direction == TraversalDirection.left) {
          _exitLeft();
        }
      case 'clear':
        if (direction == TraversalDirection.down) {
          go(recentCount > 0 ? 'recent|0' : (_hotWords.isNotEmpty ? 'hot|0' : null));
        } else if (direction == TraversalDirection.up) {
          go(_aboveBodyKey);
        } else if (direction == TraversalDirection.left) {
          _exitLeft();
        }
      case 'recent' || 'recentDel':
        final delete = zone == 'recentDel';
        if (direction == TraversalDirection.left) {
          delete ? go('recent|$index') : _exitLeft();
        } else if (direction == TraversalDirection.right) {
          if (!delete) go('recentDel|$index');
        } else if (direction == TraversalDirection.up) {
          if (index > 0) {
            go('${delete ? 'recentDel' : 'recent'}|${index - 1}');
          } else {
            go('clear');
          }
        } else {
          if (index + 1 < recentCount) {
            go('${delete ? 'recentDel' : 'recent'}|${index + 1}');
          } else if (_hotWords.isNotEmpty) {
            go('hot|0');
          }
        }
      case 'hot':
        if (direction == TraversalDirection.up) {
          if (index > 0) {
            go('hot|${index - 1}');
          } else if (_results != null) {
            // 无结果空态热搜上回重试钮。
            go('status');
          } else if (recentCount > 0) {
            go('recent|${recentCount - 1}');
          } else {
            go(_aboveBodyKey);
          }
        } else if (direction == TraversalDirection.down) {
          if (index + 1 < _hotWords.length) go('hot|${index + 1}');
        } else if (direction == TraversalDirection.left) {
          _exitLeft();
        }
      case 'status':
        if (direction == TraversalDirection.up) {
          go(_aboveBodyKey);
        } else if (direction == TraversalDirection.down) {
          if (_hotWords.isNotEmpty && !_aggShowing) go('hot|0');
        } else if (direction == TraversalDirection.left) {
          _exitLeft();
        }
      case 'aggHeader' || 'aggRow' || 'aggFollow':
        // 稳定键反查当帧下标导航：流式插入/重排后当前
        // 焦点仍在本剧，上下落当帧相邻条目，不按旧下标串剧。
        final entries = _aggEntries;
        final follow = zone == 'aggFollow';
        var at = -1;
        for (var i = 0; i < entries.length; i++) {
          if (_aggEntryKey(entries[i], followCol: follow) == key) {
            at = i;
            break;
          }
        }
        if (at < 0) break;
        if (direction == TraversalDirection.left) {
          follow ? go(_aggEntryKey(entries[at])) : _exitLeft();
        } else if (direction == TraversalDirection.right) {
          if (zone == 'aggRow') {
            go(_aggEntryKey(entries[at], followCol: true));
          }
        } else if (direction == TraversalDirection.up) {
          at > 0
              ? go(_aggEntryKey(entries[at - 1], followCol: follow))
              : go(_aboveBodyKey);
        } else {
          if (at + 1 < entries.length) {
            go(_aggEntryKey(entries[at + 1], followCol: follow));
          }
        }
      case 'rail':
        // 站源栏键认站源 id（''=全部）：流式计数变化使
        // 栏序重排时焦点留原站源，上下按当帧序走。
        final railId = key.substring('rail|'.length);
        final at = _aggRailIds.indexOf(railId);
        if (at < 0) break;
        if (direction == TraversalDirection.up) {
          at > 0 ? go('rail|${_aggRailIds[at - 1]}') : go(_aboveBodyKey);
        } else if (direction == TraversalDirection.down) {
          if (at + 1 < _aggRailIds.length) {
            go('rail|${_aggRailIds[at + 1]}');
          }
        } else if (direction == TraversalDirection.right) {
          if (_aggGridIds.isNotEmpty) {
            final memory = _aggGridMemoryKey;
            final resolved = memory == null
                ? null
                : _aggResolveGridKey(memory);
            go('aggGrid|${resolved ?? _aggGridIds.first}');
          }
        } else {
          _exitLeft();
        }
      case 'aggGrid':
        // 网格键认剧稳定键：反查当帧下标算行列，目标格
        // 再换回该剧稳定键落焦，插入/重排不串焦。
        final columns = _aggGridColumns < 1 ? 1 : _aggGridColumns;
        final stable = key.substring('aggGrid|'.length);
        final at = _aggGridIds.indexOf(stable);
        if (at < 0) break;
        _aggGridMemoryKey = stable;
        void goCell(int target) {
          if (target >= 0 && target < _aggGridIds.length) {
            go('aggGrid|${_aggGridIds[target]}');
          }
        }

        if (direction == TraversalDirection.left) {
          at % columns == 0 ? go('rail|$_aggSource') : goCell(at - 1);
        } else if (direction == TraversalDirection.right) {
          goCell(at + 1);
        } else if (direction == TraversalDirection.up) {
          at >= columns ? goCell(at - columns) : go(_aboveBodyKey);
        } else {
          // 卡下键先由卡内链进追剧钮，冒泡到这里的是钮下键
          // 或无钮卡：同列下一行。
          goCell(at + columns);
        }
      case 'footer':
        if (direction == TraversalDirection.up) {
          _gridFocusHandle.focusIndex(_footerReturnIndex);
        } else if (direction == TraversalDirection.left) {
          _exitLeft();
        }
    }
    return KeyEventResult.handled;
  }

  Widget _remoteWrap(BuildContext context, Widget child) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onKeyEvent: (_, event) => _remoteKey(event),
    child: child,
  );


  @override
  Widget build(BuildContext context) {
    if (_isRemote(context)) {
      _schedulePendingBodyFocus();
      rescueZoneFocus(
        context,
        pageHadFocus: _pageHadFocus,
        target: () {
          if (focusNodeAttached(_lastFocusNode)) return _lastFocusNode;
          // pad 网格原剧被同组更优变体顶替消失：还焦落
          // 同组新首变体，不跳正文入口（顶部）。
          final zoneKey = _lastZoneKey;
          if (zoneKey != null && zoneKey.startsWith('aggGrid|')) {
            final resolved = _aggResolveGridKey(
              zoneKey.substring('aggGrid|'.length),
            );
            if (resolved != null) return _pool.node('aggGrid|$resolved');
          }
          final entry = _bodyEntryKey;
          if (entry != null && entry != 'grid') return _pool.node(entry);
          return _keyboardPanel ? _pool.node('key|0') : _focus;
        },
        deferred: true,
      );
    }
    final field = SearchField(
      hint: _aggregate && _canAggregate
          ? tr('聚合搜索全部站源')
          : tr('在 {0} 中搜索', [widget.source.name]),
      controller: _controller,
      focusNode: _focus,
      autofocus:
          widget.query.isEmpty &&
          !(AppScope.of(context).television && widget.store.televisionKeyboard),
      onChanged: _changed,
      onSubmitted: _submit,
      letterKeyboard: widget.store.televisionKeyboard,
      matches: widget.source.searchSuggestions
          ? (query) => _repository.suggestions(widget.source.id, query)
          : null,
    );
    if (_tvLayout) {
      // TV 横版参考 FongMi：左字母键盘、右输入框与联想/历史/
      // 结果，遥控方向键在键盘与结果间移动，输入即联想、确定
      // 搜索。关掉「搜索用字母键盘」时退回整宽输入框+系统输入法。
      // PC 同版式但无内置键盘：整宽输入框真键盘打字。
      final keyboard =
          AppScope.of(context).television && widget.store.televisionKeyboard;
      final content = Column(
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(
              keyboard ? 0 : _inset,
              27,
              _inset,
              0,
            ),
            child: field,
          ),
          Expanded(child: _bodySwitcher(context, _body(context))),
        ],
      );
      return _remoteWrap(
        context,
        Scaffold(
          body: keyboard
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        televisionInset,
                        27,
                        20,
                        27,
                      ),
                      child: SizedBox(
                        width: 360,
                        child: ListenableBuilder(
                          listenable: _controller,
                          builder: (context, _) => LetterKeyboardPanel(
                            text: _controller.text,
                            autofocus: widget.query.isEmpty,
                            focusNodes: [
                              for (var i = 0; i < 39; i++)
                                _pool.node('key|$i'),
                            ],
                            onChanged: (text) {
                              _controller.text = text;
                              _changed(text);
                            },
                            onSubmit: _submit,
                          ),
                        ),
                      ),
                    ),
                    Expanded(child: content),
                  ],
                )
              : content,
        ),
      );
    }
    return _remoteWrap(
      context,
      Scaffold(
        appBar: AppBar(
          titleSpacing: 0,
          title: Padding(
            padding: const EdgeInsets.only(right: 16),
            child: field,
          ),
        ),
        body: SafeArea(
          top: false,
          bottom: false,
          child: _bodySwitcher(context, _body(context)),
        ),
      ),
    );
  }

  Widget _modeChips(BuildContext context) {
    if (!_canAggregate) return const SizedBox.shrink();
    final television = _tvLayout;
    return Padding(
      padding: EdgeInsets.fromLTRB(television ? _inset : 16, 8, 16, 0),
      child: Row(
        children: [
          for (final (aggregate, label) in [
            (true, tr('聚合搜索')),
            (false, tr('本站搜索')),
          ])
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: FocusRing(
                radius: 999,
                child: ChoiceChip(
                  label: Text(label),
                  focusNode: _pool.node('mode|${aggregate ? 0 : 1}'),
                  selected: _aggregate == aggregate,
                  onSelected: (_) {
                    if (_aggregate == aggregate) return;
                    setState(() => _aggregate = aggregate);
                    // 记住这次选择，下次进搜索直接是这个模式。
                    unawaited(
                      widget.store
                          .setSearchAggregate(aggregate)
                          .catchError((Object _) {}),
                    );
                    if (_submitted.isNotEmpty) _submit(_submitted);
                  },
                ),
              ),
            ),
          if (_aggregate && _aggProgress != null)
            Expanded(
              child: Text(
                _aggProgress!.finished
                    ? tr('已搜 {0} 个站源，找到 {1} 部', [
                        _aggProgress!.total,
                        _aggProgress!.variantCount,
                      ])
                    : tr('搜索中 {0}/{1} 个站源', [
                        _aggProgress!.done,
                        _aggProgress!.total,
                      ]),
                style: Theme.of(context).textTheme.bodySmall,
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
      ),
    );
  }

  Widget _aggregateBody(BuildContext context) {
    final progress = _aggProgress;
    final television = _tvLayout;
    if (progress == null || (progress.groups.isEmpty && !progress.finished)) {
      return StatusView.loading(
        key: ValueKey('agg-loading'),
        title: tr('正在搜索'),
      );
    }
    if (progress.groups.isEmpty) {
      return _emptyWithHot(
        context,
        StatusView(
          key: ValueKey('agg-empty'),
          title: tr('没有找到「{0}」', [_submitted]),
          message: progress.failed > 0
              ? tr('{0} 个站源搜索失败，换个关键词试试', [progress.failed])
              : tr('换个关键词试试'),
          icon: Icons.search_off_rounded,
          // 无热搜时空态必须有落点：提交已 unfocus 输入框，
          // 无 action 时焦点悬空在 scope、四方向全死（P1）。
          // 有热搜时落点归首个热搜词，不双 autofocus 抢焦。
          action: _isRemote(context) ? tr('重试') : null,
          autofocus: _isRemote(context) && _hotWords.isEmpty,
          actionFocusNode: _pool.node('status'),
          onAction: () => _submit(_submitted),
        ),
      );
    }
    if (television) {
      // 首组默认展开（只初始化一次，流式到达新组不抢展开态）。
      if (!_aggExpandInit && progress.groups.isNotEmpty) {
        _aggExpandInit = true;
        _aggExpanded.add(_aggGroupKey(progress.groups.first));
      }
      final entries = _aggEntries;
      // 随 store 重建：行尾追剧胶囊切换后标签即时更新，
      // 行 element 复用、焦点不丢。组头自写行进段表
      // （ExpansionTile 焦点不可登记、折叠子行丢焦），
      // OK 展开/收起，子行逐条走段表。
      return ListenableBuilder(
        listenable: widget.store,
        builder: (context, _) => ListView.builder(
          key: ValueKey(('agg', _submitted)),
          controller: _aggScroll,
          padding: EdgeInsets.fromLTRB(_inset, 8, _inset, 24),
          itemCount: entries.length,
          // keyed 行流式换位按稳定键找新下标迁移 element，
          // 不按下标复用（焦点节点同认稳定键，双保险）。
          findChildIndexCallback: (key) {
            if (key is! ValueKey<String>) return null;
            for (var i = 0; i < entries.length; i++) {
              if (_aggEntryKey(entries[i]) == key.value) return i;
            }
            return null;
          },
          itemBuilder: (context, index) {
            final (isHeader, groupIndex, variantIndex) = entries[index];
            final group = progress.groups[groupIndex];
            if (isHeader) {
              final expanded = _aggExpanded.contains(_aggGroupKey(group));
              return FocusRing(
                // widget key 与焦点节点同认组稳定键：流式
                // 插入新组时 element/焦点随组走，不留原下标。
                key: ValueKey(_aggEntryKey(entries[index])),
                radius: 12,
                child: ListTile(
                  focusNode: _pool.node(_aggEntryKey(entries[index])),
                  autofocus: index == 0,
                  leading: SizedBox(
                    width: 44,
                    height: 60,
                    child: DramaCover(
                      drama: group.first,
                      radius: 8,
                      details: false,
                    ),
                  ),
                  title: Text(
                    group.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    tr('{0} 个站源可看', [group.variants.length]),
                  ),
                  trailing: Icon(
                    expanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                  ),
                  onTap: () => setState(() {
                    expanded
                        ? _aggExpanded.remove(_aggGroupKey(group))
                        : _aggExpanded.add(_aggGroupKey(group));
                  }),
                ),
              );
            }
            final drama = group.variants[variantIndex];
            final tile = AggregateDramaTile(
              // key/行节点/追剧节点同认剧稳定键（站源+剧
              // id）：流式插入/重排焦点随剧走，不串到
              // 占住原下标的新剧。
              key: ValueKey(_aggEntryKey(entries[index])),
              drama: drama,
              // 首条结果给落点；已有键盘/输入框焦点时
              // autofocus 不抢，与本站网格口径一致。
              autofocus: index == 0,
              rowFocusNode: _pool.node(_aggEntryKey(entries[index])),
              followFocusNode: _pool.node(
                _aggEntryKey(entries[index], followCol: true),
              ),
              followed: widget.store.isFavorite(drama.id),
              onFollow: () => quickFollow(context, widget.store, drama),
              onTap: () => _open(drama),
            );
            // PC 右键菜单（聚合行同卡片口径）。
            return AppScope.pcTvLayoutOf(context)
                ? GestureDetector(
                    behavior: HitTestBehavior.deferToChild,
                    onSecondaryTapDown: (details) => showDramaContextMenu(
                      context,
                      details.globalPosition,
                      _contextActions(drama),
                    ),
                    child: tile,
                  )
                : tile;
          },
        ),
      );
    }
    // 手机/平板/窗口：左站源栏筛选 + 右海报墙。全部时每组只露
    // 最佳一份（副标题标站源数），选站源看该源全部结果，
    // 不像参考视频那样同剧重复铺满墙。
    final data = _aggGridData(progress);
    final sources = data.sources;
    final counts = data.counts;
    final selected = data.selected;
    final items = data.items;
    // 段表当帧稳定键序（导航反查下标用，见字段注释）。
    _aggRailIds = ['', ...sources];
    _aggGridIds = [for (final item in items) _aggDramaKey(item.$1)];
    final theme = Theme.of(context);
    Widget railItem(String id, String label, int count) {
      final active = selected == id;
      return Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: FocusRing(
          radius: 12,
          child: Semantics(
          button: true,
          selected: active,
          label: label,
          child: Material(
            color: active
                ? theme.colorScheme.primaryContainer
                : Colors.transparent,
            borderRadius: BorderRadius.circular(12),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              // 栏节点认站源 id：流式计数重排焦点留原站源。
              focusNode: _pool.node('rail|$id'),
              onTap: () => setState(() => _aggSource = id),
              child: ConstrainedBox(
                // 单行站源名也要够单手点按高度。
                constraints: const BoxConstraints(minHeight: 44),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 9,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          label,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontWeight: active
                                ? FontWeight.w600
                                : FontWeight.w600,
                            color: active
                                ? theme.colorScheme.onPrimaryContainer
                                : theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      Text(
                        '$count',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          ),
        ),
      );
    }

    return Row(
      key: ValueKey(('agg', _submitted)),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          width: 104,
          child: ListView(
            padding: EdgeInsets.fromLTRB(
              8,
              8,
              4,
              24 + MediaQuery.paddingOf(context).bottom,
            ),
            children: [
              railItem('', tr('全部'), progress.groups.length),
              for (final id in sources)
                railItem(id, SourceSite.byId(id).name, counts[id]!),
            ],
          ),
        ),
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final columns = constraints.maxWidth < 340
                  ? 2
                  : constraints.maxWidth < 560
                  ? 3
                  // PC 超宽屏不把海报拉成巨幅：列数随宽增长封顶卡宽。
                  : (constraints.maxWidth / 170).floor().clamp(3, 12);
              final tileWidth =
                  (constraints.maxWidth - 20 - (columns - 1) * 10) / columns;
              _aggGridColumns = columns;
              return ListenableBuilder(
                listenable: widget.store,
                builder: (context, _) => GridView.builder(
                  key: ValueKey(('agg-grid', selected)),
                  // body 底部不避虚拟键：末行留出安全区不被遮。
                  padding: EdgeInsets.fromLTRB(
                    8,
                    8,
                    12,
                    24 + MediaQuery.paddingOf(context).bottom,
                  ),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: columns,
                    crossAxisSpacing: 10,
                    mainAxisSpacing: 18,
                    mainAxisExtent: DramaTile.extentFor(context, tileWidth),
                  ),
                  itemCount: items.length,
                  findChildIndexCallback: (key) {
                    if (key is! ValueKey<String>) return null;
                    final index = items.indexWhere(
                      (item) => _aggDramaKey(item.$1) == key.value,
                    );
                    return index < 0 ? null : index;
                  },
                  itemBuilder: (context, index) {
                    final (drama, subtitle) = items[index];
                    return DramaTile(
                      key: ValueKey(_aggDramaKey(drama)),
                      // 网格节点认剧稳定键：流式插入/重排
                      // 焦点随剧走，不串原下标新剧。
                      focusNode: _pool.node(
                        'aggGrid|${_aggDramaKey(drama)}',
                      ),
                      // pad 遥控重试/提交后结果首格落点；
                      // 手机/PC 不 autofocus，界面不动。
                      autofocus: _isRemote(context) && index == 0,
                      drama: drama,
                      subtitle: subtitle,
                      showScore: drama.score.isNotEmpty,
                      watched: widget.store.watched(drama.id) != null,
                      followed: widget.store.isFavorite(drama.id),
                      onFollow: () => quickFollow(context, widget.store, drama),
                      onTap: () => _open(drama),
                      onMore: () => quickFollow(context, widget.store, drama),
                      contextActions: _contextActions(drama),
                    );
                  },
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _suggestionTitle(BuildContext context, String item) {
    final ranges = suggestionHighlightRanges(item, _controller.text);
    if (ranges.isEmpty) return Text(item);
    final highlight = TextStyle(
      color: Theme.of(context).colorScheme.primary,
      fontWeight: FontWeight.w800,
    );
    final spans = <TextSpan>[];
    var cursor = 0;
    for (final (start, end) in ranges) {
      if (start > cursor)
        spans.add(TextSpan(text: item.substring(cursor, start)));
      spans.add(TextSpan(text: item.substring(start, end), style: highlight));
      cursor = end;
    }
    if (cursor < item.length) spans.add(TextSpan(text: item.substring(cursor)));
    return Text.rich(TextSpan(children: spans));
  }

  Widget _body(BuildContext context) {
    if (_aggregate &&
        _submitted.isNotEmpty &&
        _controller.text.trim() == _submitted) {
      return Column(
        children: [
          _modeChips(context),
          Expanded(child: _aggregateBody(context)),
        ],
      );
    }
    final television = _tvLayout;
    if (_suggestions.isNotEmpty && _controller.text.trim() != _submitted) {
      return ListView(
        key: const ValueKey('suggest'),
        controller: _suggestScroll,
        padding: television
            ? EdgeInsets.fromLTRB(_inset, 8, _inset, 27)
            : EdgeInsets.fromLTRB(
                0,
                8,
                0,
                8 + MediaQuery.paddingOf(context).bottom,
              ),
        children: [
          for (final (index, item) in _suggestions.indexed)
            EnterOnce(
              key: ValueKey(index),
              id: item,
              played: _shownSuggestions,
              index: index,
              child: FocusRing(
                radius: 12,
                child: ListTile(
                  focusNode: _pool.node('suggest|$index'),
                  leading: const Icon(Icons.search_rounded),
                  title: _suggestionTitle(context, item),
                  onTap: () => _submit(item),
                ),
              ),
            ),
        ],
      );
    }
    final results = _results;
    if (results == null) {
      return KeyedSubtree(
        key: const ValueKey('recent'),
        child: _recent(context),
      );
    }
    // 本站结果页（加载/空/错/结果）保留模式胶囊，可切回聚合搜索。
    Widget withChips(Widget child) => Column(
      children: [
        _modeChips(context),
        Expanded(child: child),
      ],
    );
    if (results.items.isEmpty) {
      if (results.loading) {
        return withChips(
          StatusView.loading(key: ValueKey('loading'), title: tr('正在搜索')),
        );
      }
      if (results.error.isNotEmpty) {
        return withChips(
          StatusView(
            key: const ValueKey('error'),
            title: tr('搜索失败'),
            message: results.error,
            icon: Icons.cloud_off_rounded,
            action: tr('重试'),
            onAction: () => results.reload(),
            // TV 带词进来搜索失败时焦点原本悬空（只有 scope），
            // 落到重试键才有可见落点；已有键盘/输入框焦点时
            // autofocus 不抢。pad 遥控形态同口径。
            autofocus: _isRemote(context),
            actionFocusNode: _pool.node('status'),
          ),
        );
      }
      return withChips(
        _emptyWithHot(
          context,
          StatusView(
            key: const ValueKey('empty'),
            title: tr('没有找到「{0}」', [_submitted]),
            message: tr('换个关键词试试'),
            icon: Icons.search_off_rounded,
            // 无热搜时空态落点同聚合空态（P1）：重试钮
            // autofocus，上键回模式胶囊/搜索框换词。
            action: _isRemote(context) ? tr('重试') : null,
            autofocus: _isRemote(context) && _hotWords.isEmpty,
            actionFocusNode: _pool.node('status'),
            onAction: () => results.reload(),
          ),
        ),
      );
    }
    final inset = television
        ? _inset
        : AppScope.formFactorOf(context) == FormFactor.phone
        ? 16.0
        : 24.0;
    return withChips(
      ListenableBuilder(
        key: ValueKey(('results', _submitted)),
        listenable: widget.store,
        builder: (context, _) => AutoLoadMore(
          feed: results,
          child: CustomScrollView(
            slivers: [
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                  inset,
                  television ? 16 : 8,
                  inset,
                  0,
                ),
                sliver: DramaSliverGrid(
                  items: results.items,
                  watchedOf: (drama) => widget.store.watched(drama.id) != null,
                  followedOf: (drama) => widget.store.isFavorite(drama.id),
                  autofocus: _isRemote(context),
                  // 首行上键回模式选中胶囊（无胶囊回搜索框），
                  // 首列左键回键盘记忆格/侧栏，不跳搜索框串区。
                  onUpEdge: () => _goKey(_aboveBodyKey, null),
                  onLeftEdge: _exitLeft,
                  onDownEdge: (index) => _footerDown(results, index),
                  focusHandle: _gridFocusHandle,
                  onOpen: _open,
                  onMore: (drama) => quickFollow(context, widget.store, drama),
                  contextActionsOf: _contextActions,
                ),
              ),
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                  inset,
                  8,
                  inset,
                  television ? 27 : 16 + MediaQuery.paddingOf(context).bottom,
                ),
                sliver: SliverToBoxAdapter(
                  child: FeedFooter(
                    feed: results,
                    retryFocusNode: _footerRetryFocus,
                    onRetryUp: () =>
                        _gridFocusHandle.focusIndex(_footerReturnIndex),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _recent(BuildContext context) => ListenableBuilder(
    listenable: widget.store,
    builder: (context, _) {
      final recent = widget.store.recentSearches;
      return _bodySwitcher(context, _recentContent(context, recent));
    },
  );

  /// 热搜区：真有热搜词才渲染，点击直接搜索。遥控形态
  /// 纵向列表逐条进段表（胶囊墙行列随宽变化、方向不可
  /// 预测）；手机/PC 胶囊墙不变。
  Widget _hotSection(BuildContext context, {bool inList = false}) {
    final theme = Theme.of(context);
    final title = Text(
      tr('热搜'),
      style: theme.textTheme.titleLarge?.copyWith(
        fontWeight: FontWeight.w800,
      ),
    );
    if (_isRemote(context)) {
      final rows = [
        for (final (index, word) in _hotWords.indexed)
          FocusRing(
            radius: 12,
            child: ListTile(
              focusNode: _pool.node('hot|$index'),
              // 空态热搜首词是落点（状态钮 autofocus 只在
              // 无热搜时开，见空态注释）；最近区热搜不抢
              // 键盘入口焦。已有焦点时 autofocus 不抢。
              autofocus: !inList && index == 0,
              leading: const Icon(Icons.trending_up_rounded),
              title: Text(word, maxLines: 1, overflow: TextOverflow.ellipsis),
              onTap: () => _submit(word),
            ),
          ),
      ];
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          title,
          const SizedBox(height: 8),
          if (inList)
            ...rows
          else
            SizedBox(
              height: 224,
              child: ListView(controller: _emptyHotScroll, children: rows),
            ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        title,
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final word in _hotWords)
              FocusRing(
                radius: 8,
                child: ActionChip(
                  avatar: const Icon(Icons.trending_up_rounded, size: 16),
                  label: Text(word),
                  onPressed: () => _submit(word),
                ),
              ),
          ],
        ),
      ],
    );
  }

  /// 无结果空态下挂热搜词（有才挂），换个词不用退回上一页。
  Widget _emptyWithHot(BuildContext context, Widget status) {
    if (_hotWords.isEmpty) return status;
    final television = _tvLayout;
    return Column(
      children: [
        Expanded(child: status),
        Padding(
          padding: television
              ? EdgeInsets.fromLTRB(_inset, 0, _inset, 27)
              : EdgeInsets.fromLTRB(
                  16,
                  0,
                  16,
                  24 + MediaQuery.paddingOf(context).bottom,
                ),
          child: _hotSection(context),
        ),
      ],
    );
  }

  Widget _recentContent(BuildContext context, List<String> recent) {
    if (recent.isEmpty && _hotWords.isEmpty) {
      return Column(
        children: [
          _modeChips(context),
          Expanded(
            child: StatusView(
              key: const ValueKey('empty'),
              title: _aggregate
                  ? tr('聚合搜索全部站源')
                  : tr('在 {0} 中搜索', [widget.source.name]),
              message: tr('输入剧名或关键词'),
              icon: Icons.search_rounded,
            ),
          ),
        ],
      );
    }
    final theme = Theme.of(context);
    if (_isRemote(context)) {
      // 遥控形态：最近词纵向列表（词行 + 行尾删除钮两列），
      // 清空钮在首行，热搜列表接其后，全部进段表逐条走。
      final television = _tvLayout;
      return Column(
        children: [
          _modeChips(context),
          Expanded(
            child: ListView(
              key: const ValueKey('recent'),
              controller: _recentScroll,
              padding: television
                  ? EdgeInsets.fromLTRB(_inset, 8, _inset, 27)
                  : const EdgeInsets.fromLTRB(16, 8, 16, 24),
              children: [
                if (recent.isNotEmpty) ...[
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          tr('最近搜索'),
                          style: theme.textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                      FocusRing(
                        radius: 999,
                        child: TextButton(
                          focusNode: _pool.node('clear'),
                          onPressed: _clearRecent,
                          child: Text(tr('清空')),
                        ),
                      ),
                    ],
                  ),
                  for (final (index, query) in recent.indexed)
                    FocusRing(
                      radius: 12,
                      child: ListTile(
                        focusNode: _pool.node('recent|$index'),
                        leading: const Icon(Icons.history_rounded),
                        title: Text(
                          query,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: FocusRing(
                          radius: 999,
                          child: IconButton(
                            tooltip: tr('删除「{0}」', [query]),
                            focusNode: _pool.node('recentDel|$index'),
                            icon: const Icon(Icons.close_rounded),
                            onPressed: () => _forget(query, index),
                          ),
                        ),
                        onTap: () => _submit(query),
                        onLongPress: () => _forget(query, index),
                      ),
                    ),
                ],
                if (_hotWords.isNotEmpty) ...[
                  if (recent.isNotEmpty) const SizedBox(height: 24),
                  _hotSection(context, inList: true),
                ],
              ],
            ),
          ),
        ],
      );
    }
    return ListView(
      key: const ValueKey('recent'),
      padding: _tvLayout
          ? EdgeInsets.fromLTRB(_inset, 8, _inset, 27)
          : EdgeInsets.fromLTRB(
              16,
              8,
              16,
              24 + MediaQuery.paddingOf(context).bottom,
            ),
      children: [
        _modeChips(context),
        if (recent.isNotEmpty) ...[
          Row(
            children: [
              Expanded(
                child: Text(
                  tr('最近搜索'),
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              FocusRing(
                radius: 999,
                child: TextButton(
                  onPressed: _clearRecent,
                  child: Text(tr('清空')),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          AnimatedSize(
            duration: Motion.of(context, Motion.medium),
            curve: Motion.enter,
            alignment: Alignment.topLeft,
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final (index, query) in recent.indexed)
                  _RecentChip(
                    query: query,
                    onTap: () => _submit(query),
                    onForget: () => _forget(query, index),
                  ),
              ],
            ),
          ),
        ],
        if (_hotWords.isNotEmpty) ...[
          if (recent.isNotEmpty) const SizedBox(height: 24),
          _hotSection(context),
        ],
      ],
    );
  }
}

/// 最近搜索词胶囊：点词搜索，点右侧 × 删除该词（不用再靠
/// 长按/右键猜）；长按/右键删除保留。× 是独立可聚焦钮，
/// TV 遥控方向键能落上去确认删除。
class _RecentChip extends StatelessWidget {
  const _RecentChip({
    required this.query,
    required this.onTap,
    required this.onForget,
  });
  final String query;
  final VoidCallback onTap;
  final VoidCallback onForget;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return GestureDetector(
      onLongPress: onForget,
      onSecondaryTap: onForget,
      child: Material(
        color: colors.surfaceContainerLow,
        shape: StadiumBorder(side: BorderSide(color: colors.outlineVariant)),
        clipBehavior: Clip.antiAlias,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            FocusRing(
              radius: 999,
              child: InkWell(
                onTap: onTap,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 6,
                    children: [
                      const Icon(Icons.history_rounded, size: 16),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 220),
                        child: Text(
                          query,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            FocusRing(
              radius: 999,
              child: IconButton(
                tooltip: tr('删除「{0}」', [query]),
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                padding: EdgeInsets.zero,
                iconSize: 16,
                onPressed: onForget,
                icon: const Icon(Icons.close_rounded),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
