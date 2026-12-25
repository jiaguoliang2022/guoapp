import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../follow_notifications.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../ranking_models.dart';
import '../../reserve/reservation_book.dart';
import '../app_scope.dart';
import '../detail/detail_page.dart';
import '../search/search_page.dart';
import '../shell/app_shell.dart';
import '../theme/motion.dart';
import '../v3/v3_tokens.dart';
import '../widgets/cover_image.dart';
import '../widgets/drama_grid.dart';
import '../widgets/drama_tile.dart';
import '../widgets/explicit_zone_focus.dart';
import '../widgets/focus_ring.dart';
import '../widgets/follow_button.dart';
import '../widgets/status_view.dart';
import '../widgets/tab_swipe.dart';

/// 排行榜：两级分组胶囊（内容组 全部/真人/漫剧/AI × 榜单
/// 推荐/热播/臻果/预约/新剧/热搜/追更/必看/收藏，站源真实
/// 声明的才显示）+ 口径行（榜单说明与接口更新文案）+ 名次行
/// （封面集数角标、指标原文）。只拉当前榜，切换才加载，不再
/// 一次并行拉全部榜单。当前站源没有真实榜单时入口直接隐藏
/// （见 source_features.dart），不拿目录热度冒充排行榜。
///
/// TV 形态照糖葫芦 Haw 版式自写（无 LICENSE 不搬代码）：标题
/// 站源名+榜单、右列表/栅格切换+刷新；内容组与榜单合并成
/// 单行横滚胶囊（全部组裸榜名、其他组「组名·榜名」前缀，
/// 一榜不丢）红选中、落焦即选中；说明一行；默认 6 列海报
/// 栅格（按宽度算列数）TOP 角标+集数徽标+标题下真实指标
/// 原文（评分/收藏字段有才显示，不造数字），可切回名次行
/// 列表。手机/PC/pad 保持两行胶囊+名次行不变。
class RankingsPage extends StatefulWidget {
  const RankingsPage({super.key, required this.store, this.initialBoardId});
  final LocalStore store;

  /// 指定打开时落的榜（如首页热门剧标题点进落热播榜）；
  /// 只在首次加载该站源时应用一次，之后切榜/刷新不回跳。
  final String? initialBoardId;

  @override
  State<RankingsPage> createState() => _RankingsPageState();
}

class _RankingsPageState extends State<RankingsPage> {
  bool _started = false;
  bool _loading = true;

  /// 切源弃旧（同日历页口径）：已加载的源与代次。源变了
  /// 就清掉旧榜胶囊/榜单页、在途请求结果按代次弃掉，
  /// 按新源重拉，不把旧源榜单串到新源页面上。
  String? _loadedSource;
  int _generation = 0;
  bool _busy = false;
  String? _error;

  List<RankingGroup> _groups = const [];
  int _groupIndex = 0;
  String? _boardId;

  /// initialBoardId 已应用的站源：刷新/切组后不再回跳，
  /// 切到别的站源也不拿旧源的指定榜套新源。
  String? _initialAppliedSource;
  final _pages = <String, RankingPage>{};
  final _boardErrors = <String, String>{};
  final _loadingBoards = <String>{};

  /// 预约在途剧 id：busy 只拦重复动作、不禁用预约钮——
  /// 禁用正聚焦的钮会让焦点掉回 scope、四方向全死（P1）。
  final _reserving = <String>{};

  // 内容分页（照发现页范式）：手机/平板 PageView 只滑第二级
  // 榜单，第一级内容组点选；TV/PC 不分页，遥控焦点不落入
  // 离屏页。每榜独立滚动控制器，触底加载互不串扰。
  PageController? _pager;

  /// 程序化切页（点胶囊/切组跳页）的目标守卫：非空期间
  /// onPageChanged 的途经/到达回调一律忽略、不改选中，
  /// 且回调本身不清守卫——清守卫只由发起方按代次显式
  /// 释放（animate 完成、jump 后一帧、手指接管作废），
  /// 不依赖 onPageChanged 是否同步触发的隐式时序。
  int? _pagerTarget;
  int _pagerTargetGeneration = 0;
  bool _pagerDragging = false;
  List<RankingBoard> _pagerBoards = const [];
  String? _pagerGroupKey;
  bool _pagerJumpPending = false;
  int _pagerDesiredIndex = 0;
  String? _pendingTopResetId;
  final _boardScrolls = <String, ScrollController>{};

  /// 显式焦点段表（TV/pad）：顶栏[返回,刷新] → 内容组胶囊
  /// → 榜单胶囊 → 榜单行[行,行尾钮] / 状态重试钮。方向键
  /// 只按段表走：组/榜胶囊上下落选中项（记忆）、首行上回
  /// 选中榜胶囊、行尾钮同列上下、边缘停住（pad 左边缘回
  /// 侧栏），不再几何跨区。节点池预建屏外行节点，先滚再落。
  final _pool = FocusNodePool();
  bool _pageHadFocus = false;
  FocusNode? _lastFocusNode;

  /// 上次落点的段表键与行下标（行/行尾才记下标）：整批
  /// 快照刷新重排后焦点节点绑剧稳定 id 随剧走；原剧消失
  /// 时还焦按稳定键解析、查不到落原下标相邻剧，不跳顶部。
  String? _lastZoneKey;
  int _lastRowIndex = 0;

  /// TV 视图：true 海报栅格（默认，糖葫芦口径）/ false 名次
  /// 行列表，顶栏钮真实切换并记住选择。只影响 TV 形态。
  bool _tvGrid = true;

  /// TV 栅格几何（build 时按宽度算出写入）：段表逐格与屏外
  /// 先滚估算共用，列数随窗口宽度变、不用写死 6。
  int _tvCols = 6;
  double _tvRowPitch = 326;

  /// TV 名次行行高（列表视图滚动估算与行内尺寸同源）。
  static const _tvListRowHeight = 132.0;

  /// pad 首键停靠节点（同日历页口径）：pad 进页不
  /// autofocus 控件，焦点停 scope 时首键走几何遍历落
  /// 返回钮、段表收不到键；wrapper 节点 autofocus 停靠
  /// （无环不可见），首键落选中组/榜胶囊，无胶囊落
  /// 返回钮。TV 有返回钮/重试钮 autofocus，不停靠。
  final _entryFocus = FocusNode(debugLabel: 'rank|entry');

  bool get _remote {
    final form = AppScope.formFactorOf(context);
    // PC 全套照 TV：方向键段表同样生效（键盘模式）。
    return AppScope.tvLayoutOf(context) || form == FormFactor.pad;
  }

  void _focusChanged() {
    final primary = FocusManager.instance.primaryFocus;
    // 停靠节点不算页面落点（悬空自救落回它会键死）。
    if (primary == _entryFocus) return;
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
    if (inside) {
      _pageHadFocus = true;
      _lastFocusNode = primary;
      final key = _pool.keyOf(primary);
      if (key != null) {
        _lastZoneKey = key;
        final rowIndex = _rowIndexOfKey(key);
        if (rowIndex >= 0) _lastRowIndex = rowIndex;
      }
    }
  }

  AppRepository get _repository => AppScope.of(context).repository;

  RankingGroup? get _group => _groups.isEmpty
      ? null
      : _groups[_groupIndex.clamp(0, _groups.length - 1)];

  RankingBoard? get _board {
    final group = _group;
    if (group == null || group.boards.isEmpty) return null;
    for (final board in group.boards) {
      if (board.id == _boardId) return board;
    }
    return group.boards.first;
  }

  @override
  void initState() {
    super.initState();
    _tvGrid = widget.store.preferences.getBool('rankingTvGrid') ?? true;
    widget.store.addListener(_storeChanged);
    FocusManager.instance.addListener(_focusChanged);
  }

  void _storeChanged() {
    if (!_started || !mounted) return;
    if (widget.store.source == _loadedSource) return;
    // store 通知可能落在 build 期，延到 microtask 再
    // setState/发请求；连续通知只认最后一次源。
    scheduleMicrotask(() {
      if (!mounted || widget.store.source == _loadedSource) return;
      _generation++;
      _busy = false;
      // 切源弃旧：旧源行稳定键节点整批释放，池不累积。
      if (_remote) {
        _pool.pruneWhere(
          (key) =>
              key.startsWith('rank|row|') || key.startsWith('rank|trailing|'),
        );
      }
      _invalidatePagerTarget();
      _pagerDragging = false;
      _pagerGroupKey = null;
      _pagerJumpPending = false;
      _pendingTopResetId = null;
      setState(() {
        _groups = const [];
        _groupIndex = 0;
        _boardId = null;
        _pages.clear();
        _boardErrors.clear();
        _loadingBoards.clear();
        _loading = true;
        _error = null;
      });
      unawaited(_load(force: true));
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    unawaited(_load());
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_focusChanged);
    _entryFocus.dispose();
    _pool.dispose();
    widget.store.removeListener(_storeChanged);
    _generation++;
    _pager?.dispose();
    for (final scroll in _boardScrolls.values) {
      scroll.dispose();
    }
    super.dispose();
  }

  /// 每榜一个滚动控制器：触底只给本榜翻页，滑走再回来
  /// 位置由切榜回顶统一收敛（见 _resetNonCurrentBoards）。
  ScrollController _boardScroll(RankingBoard board) {
    return _boardScrolls.putIfAbsent(board.id, () {
      final scroll = ScrollController();
      scroll.addListener(() {
        if (!scroll.hasClients) return;
        if (scroll.position.pixels < scroll.position.maxScrollExtent - 600) {
          return;
        }
        // 刷新后榜单对象可能换批，按 id 取当前声明再翻页。
        var current = board;
        for (final group in _groups) {
          for (final item in group.boards) {
            if (item.id == board.id) current = item;
          }
        }
        unawaited(_loadBoard(current, more: true));
      });
      return scroll;
    });
  }

  Future<void> _load({bool force = false}) async {
    // 防重入：连点刷新不叠发请求。刷新时有旧榜单就保留展示，
    // 只显示刷新指示，失败弹提示，绝不整屏盖掉旧数据。
    if (_busy && widget.store.source == _loadedSource) return;
    _busy = true;
    final generation = _generation;
    final source = widget.store.source;
    final switched = _loadedSource != null && _loadedSource != source;
    _loadedSource = source;
    bool alive() =>
        mounted && generation == _generation && widget.store.source == source;
    final hadBoards = _groups.isNotEmpty;
    setState(() {
      _loading = !hadBoards;
      _error = null;
    });
    try {
      final boards = (await _repository.rankingBoards())
          .where((board) => board.source == source)
          .toList();
      if (!mounted || !alive()) return;
      final groups = groupRankingBoards(boards);
      if (groups.isEmpty && _groups.isNotEmpty) {
        // 空成功不覆盖旧榜单胶囊（与日历同口径）。
        setState(() => _loading = false);
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(tr('刷新失败，显示上次榜单'))));
        return;
      }
      setState(() {
        _groups = groups;
        _groupIndex = _groupIndex.clamp(
          0,
          groups.isEmpty ? 0 : groups.length - 1,
        );
        // 指定初始榜（如首页热门剧→热播榜）：首次加载本源
        // 时落到该榜所在组；找不到（站源改声明）保持默认。
        final initialId = widget.initialBoardId;
        if (initialId != null && _initialAppliedSource != source) {
          _initialAppliedSource = source;
          for (var i = 0; i < groups.length; i++) {
            if (groups[i].boards.any((board) => board.id == initialId)) {
              _groupIndex = i;
              _boardId = initialId;
              break;
            }
          }
        }
        _loading = false;
      });
      final board = _board;
      if (switched) _pendingTopResetId = board?.id;
      if (board != null) {
        await _loadBoard(board, force: force);
      }
    } catch (error) {
      if (!mounted || !alive()) return;
      if (_groups.isNotEmpty) {
        // 刷新失败保留旧榜单与胶囊，只提示。
        setState(() => _loading = false);
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(tr('刷新失败，显示上次榜单'))));
      } else {
        setState(() {
          _loading = false;
          _error = '$error';
        });
      }
    } finally {
      // 旧代次（已切源）收尾不能清掉新一轮的 busy。
      if (generation == _generation) {
        _busy = false;
        if (mounted) setState(() {});
      }
    }
  }

  Future<void> _loadBoard(
    RankingBoard board, {
    bool more = false,
    bool force = false,
  }) async {
    final current = _pages[board.id];
    if (more && (current == null || !current.hasMore)) return;
    if (!_loadingBoards.add(board.id)) return;
    final generation = _generation;
    bool alive() =>
        mounted &&
        generation == _generation &&
        board.source == widget.store.source;
    if (mounted) setState(() {});
    try {
      final page = await _repository.rankings(
        board,
        page: more ? (current?.page ?? 1) + 1 : 1,
        force: force,
      );
      if (!mounted || !alive()) return;
      final keptEmpty =
          page.items.isEmpty && current != null && current.items.isNotEmpty;
      setState(() {
        _boardErrors.remove(board.id);
        _pages[board.id] = mergeRankingPage(current, page, more: more);
      });
      // 整批换批后本榜已消失剧的稳定键节点释放（正聚焦
      // 的消失剧节点先 unfocus，还焦由 build 自救按
      // _lastZoneKey 解析落相邻剧）；其余榜节点不动。
      if (_remote) {
        final valid = <String>{
          for (final stable in _stableKeys(_pages[board.id]!.items)) ...[
            _rowKey(board.id, stable),
            _rowKey(board.id, stable, trailing: true),
          ],
        };
        _pool.pruneWhere(
          (key) =>
              (key.startsWith('rank|row|${board.id}|') ||
                  key.startsWith('rank|trailing|${board.id}|')) &&
              !valid.contains(key),
        );
      }
      if (keptEmpty && !more) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(tr('刷新失败，显示上次榜单'))));
      }
    } catch (error) {
      if (mounted && alive() && !more) {
        // 记下单榜错误：无缓存时正文区显示失败+重试，不伪装
        // 空榜单；已有内容时保留内容，只弹提示。
        setState(() => _boardErrors[board.id] = '$error');
        if (current != null) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(tr('刷新失败，显示上次榜单'))));
        }
      }
    } finally {
      // 切源后旧榜收尾不能摘掉新源同 id 榜的加载标记。
      if (generation == _generation) {
        _loadingBoards.remove(board.id);
        if (mounted) setState(() {});
      }
    }
  }

  void _selectGroup(int index) {
    if (index < 0 || index >= _groups.length || index == _groupIndex) {
      return;
    }
    final current = _board;
    final currentName = current == null
        ? null
        : rankingBoardDisplayName(current, _pages[current.id]);
    setState(() {
      _groupIndex = index;
      // 切内容组尽量停在同名榜单（如各组热播榜），没有则第一榜。
      // 同名判定用显示名（接口原文优先），与胶囊所见一致。
      final boards = _groups[index].boards;
      _boardId = boards
          .where(
            (board) =>
                rankingBoardDisplayName(board, _pages[board.id]) == currentName,
          )
          .firstOrNull
          ?.id;
    });
    final board = _board;
    if (board != null) {
      // 切组即切榜：新榜回顶，分页器由 _afterBuild 按组
      // 标识变化直接跳页，不跨组逐页滑。
      _pendingTopResetId = board.id;
      if (!_pages.containsKey(board.id)) {
        unawaited(_loadBoard(board));
      }
    }
  }

  /// 落程序化切页守卫并返回本次代次：必须先于 jump/animate
  /// 调用，途经页回调才不会被误认成用户滑切。代次用于
  /// 释放时认领，旧一轮的迟到释放不清新一轮守卫。
  int _guardPagerTarget(int index) {
    _pagerTarget = index;
    return ++_pagerTargetGeneration;
  }

  /// 按代次释放守卫：只有仍是当前代次才清；已被手指接管
  /// 或新一轮切页取代时，迟到的释放直接作废。
  void _releasePagerTarget(int generation) {
    if (generation == _pagerTargetGeneration) _pagerTarget = null;
  }

  /// 作废当前守卫（手指接管）：递增代次使在途 animate 的
  /// 完成释放失效，之后滑到哪榜算哪榜。
  void _invalidatePagerTarget() {
    _pagerTarget = null;
    _pagerTargetGeneration++;
  }

  /// 程序化滑到 [index]：远距离先跳到邻页再滑入，守卫在
  /// animate 完成时由发起方释放，不等 onPageChanged 认领。
  void _animatePagerTo(PageController pager, int index, int from) {
    final generation = _guardPagerTarget(index);
    if ((index - from).abs() > 1) {
      pager.jumpToPage(index > from ? index - 1 : index + 1);
    }
    unawaited(
      pager
          .animateToPage(
            index,
            duration: Motion.of(context, Motion.long),
            curve: Motion.standard,
          )
          .whenComplete(() => _releasePagerTarget(generation)),
    );
  }

  /// 点第二级胶囊切榜：先落选中态再 animateToPage，途经榜
  /// 不改选中（_pagerTarget 守卫）；距离远时先跳到目标邻页
  /// 再滑入，与发现页 _follow 同口径。重选当前榜回顶。
  void _selectBoardIndex(int index, List<RankingBoard> boards) {
    if (index < 0 || index >= boards.length) return;
    final board = boards[index];
    if (board.id == _board?.id) {
      final scroll = _boardScrolls[board.id];
      if (scroll != null && scroll.hasClients && scroll.offset > 0) {
        unawaited(
          scroll.animateTo(
            0,
            duration: Motion.of(context, Motion.long),
            curve: Motion.enter,
          ),
        );
      }
      return;
    }
    setState(() => _boardId = board.id);
    _pendingTopResetId = board.id;
    if (!_pages.containsKey(board.id) && !_boardErrors.containsKey(board.id)) {
      unawaited(_loadBoard(board));
    }
    final pager = _pager;
    if (pager == null || !pager.hasClients || _pagerDragging) return;
    final page = pager.page;
    if (page == null || (page - index).abs() < .01) return;
    _animatePagerTo(pager, index, page.round());
  }

  bool _swipes(FormFactor form) =>
      form == FormFactor.phone || form == FormFactor.pad;

  PageController _pagerFor(int index) =>
      _pager ??= PageController(initialPage: math.max(index, 0));

  /// 手指滑切榜：页码落定即切榜（胶囊同步滚入由胶囊行负责），
  /// 新榜未加载则由 build 后 _afterBuild 补拉；animateToPage
  /// 途经页被 _pagerTarget 挡住，不闪切、不误拉途经榜。
  void _pageChanged(int index) {
    // 程序化切页期间的回调（途经页与到达页）只忽略、不清
    // 守卫：守卫由发起方释放（见 _guardPagerTarget），
    // 到达回调先于 animate 落定触发时也不会提前放行，
    // 让 _afterBuild 误判切页已结束又重复发起 animate。
    if (_pagerTarget != null) return;
    final boards = _pagerBoards;
    if (index < 0 || index >= boards.length) return;
    final board = boards[index];
    if (board.id == _board?.id) return;
    setState(() => _boardId = board.id);
    _pendingTopResetId = board.id;
  }

  bool _pageScrolled(ScrollNotification notification) {
    if (notification.depth != 0 ||
        notification.metrics.axis != Axis.horizontal) {
      return false;
    }
    if (notification is ScrollStartNotification &&
        notification.dragDetails != null) {
      // 手指接管：作废在途 animate 的目标守卫，滑到哪榜算哪榜。
      _pagerDragging = true;
      _invalidatePagerTarget();
    } else if (notification is ScrollEndNotification) {
      _pagerDragging = false;
      // 分页落定后统一回顶收敛：非当前榜重置，下次滑入
      // 从榜首看；当前榜若还有待回顶标记一并处理。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _resetNonCurrentBoards();
        _consumeTopReset(clearIfDetached: true);
      });
    }
    return false;
  }

  void _resetNonCurrentBoards() {
    final currentId = _board?.id;
    for (final entry in _boardScrolls.entries) {
      if (entry.key == currentId) continue;
      final scroll = entry.value;
      if (scroll.hasClients && scroll.offset != 0) scroll.jumpTo(0);
    }
  }

  void _consumeTopReset({bool clearIfDetached = false}) {
    final id = _pendingTopResetId;
    if (id == null || id != _board?.id) return;
    final scroll = _boardScrolls[id];
    if (scroll == null || !scroll.hasClients) {
      // 分页已落定还没建出列表：之后建出时偏移本就为 0，
      // 标记清掉免得日后滚动被迟到的回顶 yank。
      if (clearIfDetached) _pendingTopResetId = null;
      return;
    }
    if (scroll.offset != 0) scroll.jumpTo(0);
    _pendingTopResetId = null;
  }

  /// build 后收敛（读最新期望值，旧帧回调不抢方向）：
  /// 分页器同步到选中榜（组/榜单表变化直接跳页、榜数变化
  /// 不越界）、当前榜未加载补拉、落定状态下非当前榜回顶。
  void _afterBuild() {
    if (!mounted) return;
    final board = _board;
    if (board != null &&
        !_pages.containsKey(board.id) &&
        !_loadingBoards.contains(board.id) &&
        !_boardErrors.containsKey(board.id)) {
      unawaited(_loadBoard(board));
    }
    _consumeTopReset();
    final pager = _pager;
    if (pager == null || !pager.hasClients || _pagerDragging) return;
    final count = _pagerBoards.length;
    final index = _pagerDesiredIndex;
    if (count == 0 || index < 0 || index >= count) return;
    if (_pagerJumpPending) {
      // 切组/榜单表换批：整组内容已替换，直接跳到选中榜，
      // 不在新组里逐页滑过途经榜。
      _pagerJumpPending = false;
      // jump 前先落守卫，jump 后不靠 onPageChanged 同步
      // 认领清守卫（已在目标页时 jump 不触发回调、回调
      // 时序也非契约）：守卫留到下一帧由发起方按代次
      // 释放，本帧内迟到的到达回调仍被挡住，下一帧后
      // 必然清掉、不会卡住后续手指滑切。期间手指接管或
      // 新一轮切页会递增代次，这次释放自动作废。
      final generation = _guardPagerTarget(index);
      try {
        pager.jumpToPage(index);
      } finally {
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => _releasePagerTarget(generation),
        );
      }
      _resetNonCurrentBoards();
      _consumeTopReset();
      return;
    }
    final page = pager.page;
    if (page == null) return;
    if ((page - index).abs() < .01) {
      if (_pagerTarget == null) _resetNonCurrentBoards();
      return;
    }
    if (_pagerTarget == index) return;
    _animatePagerTo(pager, index, page.round().clamp(0, count - 1));
  }

  void _open(Drama drama, {bool autoplay = false}) => openPage(
    context,
    (_) => DetailPage(store: widget.store, drama: drama, autoplay: autoplay),
  );

  /// 角色行点击：角色不是剧集、无详情页，走角色名相关
  /// 搜索（行内「相关搜索」标注明示，不冒充角色主页）。
  void _openCharacter(RankingCharacter character, RankingBoard board) =>
      openPage(
        context,
        (_) => SearchPage(
          store: widget.store,
          source: SourceSite.byId(board.source),
          query: character.name,
        ),
      );

  /// PC 右键菜单动作（预约榜不摆播放/详情假入口，
  /// 预约走行内预约钮；角色行无剧集动作；其余详情/
  /// 播放/追剧/下载）。
  List<DramaContextAction> _contextActions(
    RankingItem item, {
    required bool upcoming,
  }) {
    final drama = item.drama;
    if (upcoming || drama == null) return const [];
    return dramaContextActions(
      context,
      widget.store,
      drama,
      onDetail: () => _open(drama),
      onPlay: () => _open(drama, autoplay: true),
    );
  }

  ReservationBook get _book => ReservationBook(
    widget.store.preferences,
    profileId: widget.store.profile.id,
  );

  /// 预约榜行：未上线剧不进详情报错，直接走本机预约+追剧提醒，
  /// 与新剧日历/预约页同一套账本。
  Future<void> _reserve(
    Drama drama,
    int index,
    String boardId,
    String stable,
  ) async {
    final store = widget.store;
    if (store.isIncognito(drama.source)) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('无痕模式下不保存预约，关闭无痕后再预约'))));
      return;
    }
    if (_book.isReserved(drama.id)) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr('已预约「{0}」，上线后会提醒你', [drama.title]))),
      );
      return;
    }
    // 在途连按 OK/连点只认第一下；钮不禁用，焦点保在钮上。
    if (!_reserving.add(drama.id)) return;
    try {
      await _book.reserve(
        drama,
        expectedDate: DateTime.tryParse(drama.onlineDate),
      );
      await FollowNotifier.syncReservations(store, requestPermission: true);
      if (!store.isFavorite(drama.id)) {
        await store.toggleFavorite(drama).catchError((Object _) {});
      }
    } finally {
      _reserving.remove(drama.id);
    }
    if (!mounted) return;
    setState(() {});
    // 预约还焦不跳页首：权限弹窗/账本写入后焦点若悬空，
    // 落回发起时榜的本行预约钮（已预约保持可聚焦），不回
    // 返回钮；boardId 发起时捕获，等待期切榜不串到新榜行。
    rescueZoneFocus(
      context,
      pageHadFocus: _pageHadFocus,
      target: () {
        // 等待期切榜不串到新榜行；同榜按稳定键落原剧
        // 预约钮，原剧已被刷新换掉落原下标相邻剧。
        if (_board?.id != boardId) {
          return _pool.node(_rowKey(boardId, stable, trailing: true));
        }
        final items = _currentItems;
        if (items.isEmpty) return null;
        final keys = _stableKeys(items);
        var at = keys.indexOf(stable);
        if (at < 0) at = index.clamp(0, items.length - 1);
        return _focusRowKey(_rowKey(boardId, keys[at], trailing: true), at);
      },
    );
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(tr('已预约「{0}」，上线后会提醒你', [drama.title]))),
    );
  }

  int get _boardIndex {
    final group = _group;
    final board = _board;
    if (group == null || board == null) return 0;
    final index = group.boards.indexWhere((b) => b.id == board.id);
    return index < 0 ? 0 : index;
  }

  // 版式认 tvLayout：PC A 方案单行胶囊+海报栅格同 TV。
  bool get _tv => AppScope.tvLayoutOf(context);

  /// 当前站源显示名（标题用）：byId 未装载时 name 回退 id，
  /// 那种情况返回空让标题回退「排行榜」。
  String get _sourceName {
    final site = SourceSite.byId(widget.store.source);
    return site.name == site.id ? '' : site.name.trim();
  }

  /// TV 单行胶囊的扁平榜单表：全部组（无全部组时第一组）
  /// 裸榜名在前，其他组按声明顺序以「组名·榜名」并入同一
  /// 行（如漫剧·热播榜），两级声明一榜不丢、不合并同名榜
  /// （全部·热播与真人·热播是站源声明的两个榜）。legacy
  /// 兼容榜已在 groupRankingBoards 里隐藏，不进单行。
  List<({int groupIndex, RankingBoard board, String label})> get _flatBoards {
    if (_groups.isEmpty) return const [];
    var primary = _groups.indexWhere(
      (g) => g.id == 'all' || g.name.trim() == '全部',
    );
    if (primary < 0) primary = 0;
    final order = [
      primary,
      for (var i = 0; i < _groups.length; i++)
        if (i != primary) i,
    ];
    return [
      for (final gi in order)
        for (final board in _groups[gi].boards)
          (
            groupIndex: gi,
            board: board,
            label: gi == primary
                ? rankingBoardDisplayName(board, _pages[board.id])
                : '${rankingGroupDisplayName(_groups[gi], _pages)}·'
                      '${rankingBoardDisplayName(board, _pages[board.id])}',
          ),
    ];
  }

  /// 当前榜在 TV 单行胶囊里的下标（选中记忆/还焦落点）。
  int get _flatIndex {
    final board = _board;
    if (board == null) return 0;
    final index = _flatBoards.indexWhere(
      (entry) => entry.groupIndex == _groupIndex && entry.board.id == board.id,
    );
    return index < 0 ? 0 : index;
  }

  /// 榜胶囊段表下标：TV 扁平表下标，pad 组内下标。
  int get _chipIndex => _tv ? _flatIndex : _boardIndex;

  /// TV 落焦/点选单行胶囊：组与榜一起切（选中态仍是
  /// _groupIndex+_boardId，手机/pad 两行口径共用同一状态，
  /// 首页热门剧 initialBoardId 落热播榜不受影响）。
  void _selectFlat(int index) {
    final flat = _flatBoards;
    if (index < 0 || index >= flat.length) return;
    final entry = flat[index];
    if (entry.groupIndex == _groupIndex && entry.board.id == _board?.id) {
      final scroll = _boardScrolls[entry.board.id];
      if (scroll != null && scroll.hasClients && scroll.offset > 0) {
        unawaited(
          scroll.animateTo(
            0,
            duration: Motion.of(context, Motion.long),
            curve: Motion.enter,
          ),
        );
      }
      return;
    }
    setState(() {
      _groupIndex = entry.groupIndex;
      _boardId = entry.board.id;
    });
    _pendingTopResetId = entry.board.id;
    if (!_pages.containsKey(entry.board.id) &&
        !_boardErrors.containsKey(entry.board.id)) {
      unawaited(_loadBoard(entry.board));
    }
  }

  /// TV 列表/栅格真实切换：两种视图共用同一榜数据与滚动
  /// 控制器，切换回顶、焦点留切换钮（不禁用不拆节点）。
  void _toggleTvView() {
    setState(() => _tvGrid = !_tvGrid);
    unawaited(widget.store.preferences.setBool('rankingTvGrid', _tvGrid));
    final board = _board;
    final scroll = board == null ? null : _boardScrolls[board.id];
    if (scroll != null && scroll.hasClients && scroll.offset != 0) {
      scroll.jumpTo(0);
    }
  }

  /// 状态钮键带榜 id：pad 分页邻榜状态页并存不共用节点。
  String get _retryKey => 'rank|retry|${_board?.id ?? 'page'}';

  int get _itemCount {
    final board = _board;
    if (board == null) return 0;
    return _pages[board.id]?.items.length ?? 0;
  }

  /// 行稳定键：站源+剧 id（同聚合搜索口径）。整批快照
  /// 刷新重排时焦点节点、widget key 都认它不认下标，
  /// 焦点随剧走、不串到占住原下标的新剧；同榜同剧重复
  /// 出现时第二起加出现序号防节点共用。
  static String _stableOf(RankingItem item) {
    final drama = item.drama;
    if (drama != null) return '${drama.source}|${drama.id}';
    final character = item.character;
    // 角色行认角色 id（缺失认名字），与剧集键不撞。
    return 'character|${character?.id.isNotEmpty == true ? character!.id : character?.name ?? item.rank}';
  }

  static List<String> _stableKeys(List<RankingItem> items) {
    final seen = <String, int>{};
    return [
      for (final item in items)
        () {
          final stable = _stableOf(item);
          final count = (seen[stable] ?? 0) + 1;
          seen[stable] = count;
          return count > 1 ? '$stable#$count' : stable;
        }(),
    ];
  }

  static String _rowKey(
    String boardId,
    String stable, {
    bool trailing = false,
  }) => 'rank|${trailing ? 'trailing' : 'row'}|$boardId|$stable';

  List<RankingItem> get _currentItems {
    final board = _board;
    if (board == null) return const [];
    return _pages[board.id]?.items ?? const [];
  }

  /// 段表行键在当前榜的当帧下标；非行键/不在当前榜 -1。
  int _rowIndexOfKey(String key) {
    final board = _board;
    if (board == null) return -1;
    final keys = _stableKeys(_currentItems);
    for (var i = 0; i < keys.length; i++) {
      if (_rowKey(board.id, keys[i]) == key ||
          _rowKey(board.id, keys[i], trailing: true) == key) {
        return i;
      }
    }
    return -1;
  }

  /// 还焦解析：上次行/行尾落点在当前榜的 (键, 当帧下标)。
  /// 原剧仍在落原剧（同列）；原剧消失落原下标相邻剧
  /// （同列），不跳顶部首行；当前榜无行返回 null。
  (String, int)? _resolveLastRow() {
    final last = _lastZoneKey;
    if (last == null) return null;
    final trailing = last.startsWith('rank|trailing|');
    if (!trailing && !last.startsWith('rank|row|')) return null;
    final board = _board;
    final items = _currentItems;
    if (board == null || items.isEmpty) return null;
    final rest = last.substring(
      trailing ? 'rank|trailing|'.length : 'rank|row|'.length,
    );
    final sep = rest.indexOf('|');
    final stable = sep < 0 ? rest : rest.substring(sep + 1);
    final keys = _stableKeys(items);
    var at = keys.indexOf(stable);
    if (at < 0) at = _lastRowIndex.clamp(0, items.length - 1);
    return (_rowKey(board.id, keys[at], trailing: trailing), at);
  }

  /// 还焦落行：已构建直接给节点；重排后原剧被懒列表
  /// 拆到屏外时先滚再落（_go 估算），不放弃跳顶部。
  FocusNode? _focusRowKey(String key, int index) {
    final node = _pool.node(key);
    if (focusNodeAttached(node)) return node;
    _go(key, null, listIndex: index);
    return null;
  }

  /// 段表落焦：屏外行先按行高估算滚向目标再重试落焦，
  /// 落不成回当前格，不吞键装死。
  void _go(String key, FocusNode? current, {int? listIndex}) {
    zoneFocus(
      _pool.node(key),
      scrollIntoView: listIndex == null
          ? null
          : () {
              final board = _board;
              final scroll = board == null ? null : _boardScrolls[board.id];
              if (scroll == null || !scroll.hasClients) return;
              // TV 栅格按行距估算（列数 build 时算出），TV
              // 列表按名次行高，pad 沿用原行高。
              final offset = _tv
                  ? _tvGrid
                        ? (listIndex ~/ _tvCols) * _tvRowPitch
                        : listIndex * _tvListRowHeight
                  : listIndex * 124.0;
              final target = offset.clamp(
                scroll.position.minScrollExtent,
                scroll.position.maxScrollExtent,
              );
              scroll.jumpTo(target);
            },
      fallback: current == null ? null : () => revealFocus(current),
    );
  }

  /// 顶栏下键落点：TV 单行选中榜胶囊；pad 内容组选中
  /// 胶囊 → 榜单选中胶囊 → 状态重试钮；都没有停住。
  String? get _belowHeaderKey {
    if (!_tv && _groups.length > 1) return 'rank|group|$_groupIndex';
    if (_board != null) return 'rank|board|$_chipIndex';
    if (focusNodeAttached(_pool.existing(_retryKey))) return _retryKey;
    return null;
  }

  /// 榜单胶囊下键落点：首行 → 状态重试钮 → 停住（空榜）。
  String? get _listEntryKey {
    final items = _currentItems;
    if (items.isNotEmpty) {
      return _rowKey(_board!.id, _stableKeys(items).first);
    }
    if (focusNodeAttached(_pool.existing(_retryKey))) return _retryKey;
    return null;
  }

  void _exitLeft() {
    // pad 侧栏常驻：左边缘回侧栏；TV 本页整屏覆盖壳层，
    // 左边缘停住，返回走返回钮/返回键，不串被盖住的侧栏。
    if (AppScope.formFactorOf(context) == FormFactor.pad) {
      AppShellState.of(context)?.focusSideHome();
    }
  }

  /// TV/pad 显式段表方向键（见 _pool 注释）。手机/PC 不接；
  /// 弹窗/详情盖住时让位；焦点悬空/停靠时第一下落选中
  /// 组/榜胶囊（与日历 pad 同口径），无胶囊落返回钮。
  KeyEventResult _onRemoteKey(KeyEvent event) {
    if (event is KeyUpEvent || !_remote) return KeyEventResult.ignored;
    final direction = arrowDirectionOf(event);
    if (direction == null || textFieldKeepsKey(event.logicalKey)) {
      return KeyEventResult.ignored;
    }
    if (pageRouteCovered(context)) return KeyEventResult.ignored;
    final current = zoneCurrentNode((node) => _pool.keyOf(node) != null);
    if (current == null) {
      final primary = FocusManager.instance.primaryFocus;
      if (primary == null ||
          primary is FocusScopeNode ||
          primary == _entryFocus) {
        _go(_belowHeaderKey ?? 'rank|back', null);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    final key = _pool.keyOf(current)!;
    final parts = key.split('|');
    final zone = parts[1];
    final index = int.tryParse(parts.last) ?? 0;
    void go(String? target, {int? listIndex}) {
      if (target != null) _go(target, current, listIndex: listIndex);
    }

    final tv = _tv;
    switch (zone) {
      case 'back':
        if (direction == TraversalDirection.right) {
          go(tv ? 'rank|view' : 'rank|refresh');
        }
        if (direction == TraversalDirection.down) go(_belowHeaderKey);
      case 'view':
        // TV 顶栏中钮：左返回、右刷新、下选中榜胶囊。
        if (direction == TraversalDirection.left) go('rank|back');
        if (direction == TraversalDirection.right) go('rank|refresh');
        if (direction == TraversalDirection.down) go(_belowHeaderKey);
      case 'refresh':
        if (direction == TraversalDirection.left) {
          go(tv ? 'rank|view' : 'rank|back');
        }
        if (direction == TraversalDirection.down) go(_belowHeaderKey);
      case 'group':
        if (direction == TraversalDirection.left) {
          index > 0 ? go('rank|group|${index - 1}') : _exitLeft();
        } else if (direction == TraversalDirection.right) {
          if (index + 1 < _groups.length) go('rank|group|${index + 1}');
        } else if (direction == TraversalDirection.up) {
          go('rank|back');
        } else {
          go('rank|board|$_chipIndex');
        }
      case 'board':
        // TV 单行扁平表 / pad 组内表，左右逐胶囊落焦即
        // 选中，选中胶囊由 CapsuleScrollRow 滚入可见
        // （先滚再落焦的可见性由选中滚入保证）。
        final count = tv ? _flatBoards.length : (_group?.boards.length ?? 0);
        if (direction == TraversalDirection.left) {
          index > 0 ? go('rank|board|${index - 1}') : _exitLeft();
        } else if (direction == TraversalDirection.right) {
          if (index + 1 < count) go('rank|board|${index + 1}');
        } else if (direction == TraversalDirection.up) {
          go(
            !tv && _groups.length > 1 ? 'rank|group|$_groupIndex' : 'rank|back',
          );
        } else {
          go(_listEntryKey, listIndex: _itemCount > 0 ? 0 : null);
        }
      case 'row' || 'trailing':
        // 稳定键反查当帧下标导航：整批刷新重排后当前焦点
        // 仍在本剧，方向落当帧相邻格，不按旧下标串剧。
        final trailing = zone == 'trailing';
        final board = _board;
        final items = _currentItems;
        if (board == null || items.isEmpty) break;
        final keys = _stableKeys(items);
        final rest = key.substring(
          trailing ? 'rank|trailing|'.length : 'rank|row|'.length,
        );
        final sep = rest.indexOf('|');
        final stable = sep < 0 ? rest : rest.substring(sep + 1);
        final at = keys.indexOf(stable);
        if (at < 0) break;
        void goCell(int target, {bool trailingCol = false}) {
          if (target >= 0 && target < items.length) {
            go(
              _rowKey(board.id, keys[target], trailing: trailingCol),
              listIndex: target,
            );
          }
        }

        if (tv && _tvGrid) {
          // TV 栅格段表：卡左右逐格（行边缘停住不绕行）、
          // 上下逐行、首行上回选中榜胶囊；卡下键进追剧/
          // 预约钮（294 快速追剧口径，钮仅聚焦显形，预约
          // 钮常显）；钮上/左回本卡、右到下一格卡、下到
          // 同列下一行卡，末行/末格边缘停住。屏外格先滚
          // 再落焦（_go 按行距估算）。
          final cols = _tvCols;
          if (trailing) {
            switch (direction) {
              case TraversalDirection.up:
              case TraversalDirection.left:
                goCell(at);
              case TraversalDirection.right:
                goCell(at + 1);
              case TraversalDirection.down:
                goCell(at + cols);
            }
          } else {
            switch (direction) {
              case TraversalDirection.left:
                if (at % cols > 0) goCell(at - 1);
              case TraversalDirection.right:
                if (at % cols < cols - 1) goCell(at + 1);
              case TraversalDirection.up:
                if (at - cols >= 0) {
                  goCell(at - cols);
                } else {
                  go('rank|board|$_chipIndex');
                }
              case TraversalDirection.down:
                goCell(at, trailingCol: true);
            }
          }
          return KeyEventResult.handled;
        }
        if (direction == TraversalDirection.left) {
          trailing ? goCell(at) : _exitLeft();
        } else if (direction == TraversalDirection.right) {
          if (!trailing) goCell(at, trailingCol: true);
        } else if (direction == TraversalDirection.up) {
          if (at > 0) {
            goCell(at - 1, trailingCol: trailing);
          } else {
            go('rank|board|$_chipIndex');
          }
        } else {
          goCell(at + 1, trailingCol: trailing);
        }
      case 'retry':
        if (direction == TraversalDirection.up) {
          go(_board != null ? 'rank|board|$_chipIndex' : 'rank|back');
        } else if (direction == TraversalDirection.left) {
          _exitLeft();
        }
    }
    return KeyEventResult.handled;
  }

  Widget _remoteWrap(Widget child) {
    final pad = AppScope.formFactorOf(context) == FormFactor.pad;
    return Focus(
      focusNode: _entryFocus,
      canRequestFocus: pad,
      autofocus: pad,
      skipTraversal: true,
      onKeyEvent: (_, event) => _onRemoteKey(event),
      child: child,
    );
  }

  @override
  Widget build(BuildContext context) {
    // PC 照 TV 版式边距 16（315），真 TV 40 不动。
    final inset = AppScope.pcTvLayoutOf(context)
        ? pcContentInset
        : V3.pageInset(
            _tv ? FormFactor.television : AppScope.formFactorOf(context),
          );
    // 异步换批/预约/弹窗返回后焦点悬空自救：落回上次落点，
    // 上次落点已被换批拆掉则落返回钮入口，不跳页首乱跑。
    if (_remote) {
      rescueZoneFocus(
        context,
        pageHadFocus: _pageHadFocus,
        target: () {
          if (focusNodeAttached(_lastFocusNode)) return _lastFocusNode;
          // 原剧消失/重排到屏外：按稳定键解析落原剧，
          // 消失落相邻剧，不跳顶部首行/胶囊。
          final resolved = _resolveLastRow();
          if (resolved != null) return _focusRowKey(resolved.$1, resolved.$2);
          return _pool.node(_listEntryKey ?? _belowHeaderKey ?? 'rank|back');
        },
        deferred: true,
      );
    }
    return _remoteWrap(
      Scaffold(
        backgroundColor: V3.bgPrimary,
        body: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(inset, 10, inset, 0),
                child: Row(
                  children: [
                    _CircleButton(
                      icon: Icons.arrow_back_rounded,
                      tooltip: tr('返回'),
                      focusNode: _pool.node('rank|back'),
                      // TV 从左栏进来要有初始焦点，否则遥控第一下无落点。
                      autofocus: AppScope.tvLayoutOf(context),
                      onTap: () => Navigator.of(context).maybePop(),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Text(
                        // TV 标题照糖葫芦：站源名+榜单（如红果
                        // 榜单）；站源名拿不到（未装载/为空）回
                        // 退「排行榜」，不拿 id 冒充站源名。
                        _tv && _sourceName.isNotEmpty
                            ? tr('{0}榜单', [_sourceName])
                            : tr('排行榜'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: V3.textPrimary,
                          fontSize: V3.fontRailTitle,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    if (_tv) ...[
                      // 列表/栅格真实切换钮（图标示当前可切去
                      // 的视图同糖葫芦顶栏列表钮口径：栅格态
                      // 显示列表图标）。
                      _CircleButton(
                        icon: _tvGrid
                            ? Icons.view_list_rounded
                            : Icons.grid_view_rounded,
                        tooltip: _tvGrid ? tr('列表视图') : tr('栅格视图'),
                        focusNode: _pool.node('rank|view'),
                        onTap: _toggleTvView,
                      ),
                      const SizedBox(width: 12),
                    ],
                    _CircleButton(
                      icon: Icons.refresh_rounded,
                      tooltip: tr('刷新'),
                      focusNode: _pool.node('rank|refresh'),
                      // busy 不禁用：禁用正聚焦的刷新钮会掉焦；
                      // 在途连按只拦动作、弱化配色（同预约钮口径）。
                      dimmed: _busy,
                      onTap: () {
                        if (!_busy) unawaited(_load(force: true));
                      },
                    ),
                  ],
                ),
              ),
              if (_busy && _groups.isNotEmpty)
                const LinearProgressIndicator(minHeight: 2),
              Expanded(child: _body(inset)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _body(double inset) {
    if (_loading) return StatusView.loading();
    if (_error case final error?) {
      return StatusView(
        title: tr('榜单加载失败'),
        message: error,
        icon: Icons.leaderboard_outlined,
        action: tr('重试'),
        autofocus: AppScope.tvLayoutOf(context),
        actionFocusNode: _pool.node(_retryKey),
        onAction: () => unawaited(_load(force: true)),
      );
    }
    return _rankingBody(inset);
  }

  /// 口径行：接口 sub_title 原文优先（缺失回退 manifest
  /// 说明）；stale/warning
  /// 单独一行提示，不与口径混排。
  Widget _basisLine(RankingBoard board, RankingPage? page, double inset) {
    // 口径取接口 sub_title 原文且只显原文，不拼接 manifest
    // 自述；接口缺失才回退 manifest description。
    final basis = rankingBasisText(board, page);
    final warning = page == null
        ? ''
        : page.warning.isNotEmpty
        ? page.warning
        : page.stale
        ? tr('榜单刷新失败，显示上次取得的榜单')
        : '';
    if (basis.isEmpty && warning.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: EdgeInsets.fromLTRB(inset, 2, inset, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (basis.isNotEmpty)
            Text(
              basis,
              // TV 说明一行（糖葫芦口径），不重复拼接；
              // stale/warning 仍单独一行提示不混排。
              maxLines: _tv ? 1 : 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: V3.textTertiary,
                fontSize: V3.fontCardSub,
              ),
            ),
          if (warning.isNotEmpty) ...[
            const SizedBox(height: 4),
            Row(
              children: [
                const Icon(
                  Icons.info_outline_rounded,
                  size: 14,
                  color: V3.warning,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    warning,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: V3.warning,
                      fontSize: V3.fontCardSub,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _rankingBody(double inset) {
    final group = _group;
    final board = _board;
    if (group == null || board == null) {
      return StatusView(
        title: tr('当前站源没有排行榜'),
        message: tr('换个有榜单的站源再看'),
        icon: Icons.leaderboard_outlined,
        // 遥控空态落点：刷新钮可达，上键回返回钮；手机/PC 不加钮。
        action: _remote ? tr('刷新') : null,
        actionFocusNode: _pool.node(_retryKey),
        onAction: () => unawaited(_load(force: true)),
      );
    }
    final page = _pages[board.id];
    final boardIndex = group.boards.indexWhere((b) => b.id == board.id);
    final showGroups = _groups.length > 1;
    final form = AppScope.formFactorOf(context);
    final paged = _swipes(form);
    // 分页期望值以最新 build 为准，build 后统一收敛
    // （同步页码/补拉当前榜/回顶），不在 build 里动控制器。
    _pagerBoards = group.boards;
    _pagerDesiredIndex = boardIndex < 0 ? 0 : boardIndex;
    final groupKey = '${group.id}|${group.boards.map((b) => b.id).join(',')}';
    if (groupKey != _pagerGroupKey) {
      _pagerGroupKey = groupKey;
      _pagerJumpPending = true;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _afterBuild());
    final List<({int groupIndex, RankingBoard board, String label})> flat = _tv
        ? _flatBoards
        : const [];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_tv)
          // TV 单行榜单胶囊横滚红选中（全部组裸名+其他组
          // 前缀，一榜不丢），落焦即选中、选中滚入可见。
          _BoardChipRow(
            inset: inset,
            labels: [for (final entry in flat) entry.label],
            selected: _flatIndex,
            redSelected: true,
            focusNodes: [
              for (var i = 0; i < flat.length; i++) _pool.node('rank|board|$i'),
            ],
            onTap: _selectFlat,
          )
        else ...[
          if (showGroups)
            _BoardChipRow(
              inset: inset,
              labels: [
                for (final g in _groups) rankingGroupDisplayName(g, _pages),
              ],
              selected: _groupIndex,
              strong: true,
              focusNodes: [
                for (var i = 0; i < _groups.length; i++)
                  _pool.node('rank|group|$i'),
              ],
              onTap: _selectGroup,
            ),
          _BoardChipRow(
            inset: inset,
            labels: [
              for (final b in group.boards)
                rankingBoardDisplayName(b, _pages[b.id]),
            ],
            selected: boardIndex < 0 ? 0 : boardIndex,
            focusNodes: [
              for (var i = 0; i < group.boards.length; i++)
                _pool.node('rank|board|$i'),
            ],
            onTap: (index) => _selectBoardIndex(index, group.boards),
          ),
        ],
        _basisLine(board, page, inset),
        Expanded(
          child: paged
              ? NotificationListener<ScrollNotification>(
                  onNotification: _pageScrolled,
                  child: PageViewEdgeGuard(
                    child: PageView.builder(
                      controller: _pagerFor(_pagerDesiredIndex),
                      allowImplicitScrolling: true,
                      itemCount: group.boards.length,
                      onPageChanged: _pageChanged,
                      // pad 遥控候选放宽一截先滚再找时，相邻
                      // 离屏榜的行会进候选集、右键串到邻榜；
                      // 非当前榜整页排除焦点（手机不排除，
                      // 触摸滑切与原遍历行为不变）。
                      itemBuilder: (context, index) => ExcludeFocus(
                        excluding:
                            form == FormFactor.pad &&
                            group.boards[index].id != board.id,
                        child: _boardPage(group.boards[index], inset),
                      ),
                    ),
                  ),
                )
              : _boardPage(board, inset),
        ),
      ],
    );
  }

  /// 单榜页：空/加载/错误也进分页器，左右滑不被状态页吞；
  /// 有内容时每榜独立滚动控制器 + 下拉刷新 + 触底翻页。
  Widget _boardPage(RankingBoard board, double inset) {
    final page = _pages[board.id];
    final items = page?.items ?? const <RankingItem>[];
    if (items.isEmpty) {
      if (_loadingBoards.contains(board.id) ||
          (!_pages.containsKey(board.id) &&
              !_boardErrors.containsKey(board.id))) {
        return StatusView.loading();
      }
      final error = _boardErrors[board.id];
      if (error != null) {
        return StatusView(
          title: tr('榜单加载失败'),
          message: error,
          icon: Icons.leaderboard_outlined,
          action: tr('重试'),
          autofocus: AppScope.tvLayoutOf(context),
          actionFocusNode: _pool.node('rank|retry|${board.id}'),
          onAction: () => unawaited(_loadBoard(board, force: true)),
        );
      }
      return StatusView(
        title: tr('这个榜单还没有内容'),
        icon: Icons.leaderboard_outlined,
        // 空榜遥控落点同无榜：刷新可达、上键回选中榜胶囊。
        action: _remote ? tr('刷新') : null,
        actionFocusNode: _pool.node('rank|retry|${board.id}'),
        onAction: () => unawaited(_loadBoard(board, force: true)),
      );
    }
    return RefreshIndicator(
      color: Colors.white,
      backgroundColor: V3.bgCard,
      onRefresh: () => _loadBoard(board, force: true),
      // 随 store 重建：行尾追剧胶囊切换后标签即时更新，
      // 行 element 复用、焦点不丢。
      child: ListenableBuilder(
        listenable: widget.store,
        builder: (context, _) {
          if (_tv && _tvGrid) return _tvGridView(board, items, inset);
          final keys = _stableKeys(items);
          return ListView.builder(
            controller: _boardScroll(board),
            physics: const AlwaysScrollableScrollPhysics(),
            padding: EdgeInsets.fromLTRB(inset, 6, inset, 32),
            itemCount: items.length,
            // keyed 行整批重排按稳定键找新下标迁移 element，
            // 不按下标复用（焦点节点同认稳定键，双保险）。
            findChildIndexCallback: (key) {
              if (key is! ValueKey<String>) return null;
              final at = keys.indexOf(key.value);
              return at < 0 ? null : at;
            },
            itemBuilder: (context, i) {
              final item = items[i];
              final character = item.character;
              if (character != null) {
                // 角色行：头像/名/星光/动态 + 相关搜索标注，
                // 点击走角色名搜索，不进详情、不摆追剧钮。
                return _CharacterRankRow(
                  key: ValueKey(keys[i]),
                  rowFocusNode: _pool.node(_rowKey(board.id, keys[i])),
                  trailingFocusNode: _pool.node(
                    _rowKey(board.id, keys[i], trailing: true),
                  ),
                  item: item,
                  television: AppScope.tvLayoutOf(context),
                  onTap: () => _openCharacter(character, board),
                );
              }
              final drama = item.drama;
              if (drama == null) return const SizedBox.shrink();
              final upcoming = item.isUpcoming || board.isSubscribe;
              final form = AppScope.formFactorOf(context);
              final remote =
                  form == FormFactor.pad || AppScope.tvLayoutOf(context);
              return _RankRow(
                // widget key/行节点/行尾节点同认剧稳定键：
                // 刷新重排焦点随剧走，不串原下标新剧。
                key: ValueKey(keys[i]),
                rowFocusNode: _pool.node(_rowKey(board.id, keys[i])),
                trailingFocusNode: _pool.node(
                  _rowKey(board.id, keys[i], trailing: true),
                ),
                item: item,
                repository: _repository,
                television: AppScope.tvLayoutOf(context),
                upcoming: upcoming,
                reserved: upcoming && _book.isReserved(drama.id),
                onTap: () => upcoming
                    ? unawaited(_reserve(drama, i, board.id, keys[i]))
                    : _open(drama),
                onReserve: upcoming
                    ? () => unawaited(_reserve(drama, i, board.id, keys[i]))
                    : null,
                // 非预约行 pad/TV 行尾快速追剧；预约行已有预约钮
                // 不重复，手机/PC 不加钮。
                followed: widget.store.isFavorite(drama.id),
                onFollow: upcoming || !remote
                    ? null
                    : () => quickFollow(context, widget.store, drama),
                contextActions: _contextActions(item, upcoming: upcoming),
              );
            },
          );
        },
      ),
    );
  }

  /// TV 海报栅格：列数按可用宽度算（目标卡宽约 195，
  /// 1280 宽落 6 列同糖葫芦，宽屏更多列、窄屏更少列，
  /// 不写死）。卡高=海报 3:4+标题两行+指标一行，行距
  /// 写入段表供屏外先滚估算。与列表共用滚动控制器，
  /// 触底翻页口径不变。
  Widget _tvGridView(
    RankingBoard board,
    List<RankingItem> items,
    double inset,
  ) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final avail = constraints.maxWidth - inset * 2;
        // PC 列数按内容宽断点；真 TV 保持目标卡宽口径。
        final cols = AppScope.pcTvLayoutOf(context)
            ? pcTvGridColumns(avail)
            : (avail / 195).round().clamp(3, 12);
        const spacing = 16.0;
        const runSpacing = 18.0;
        final cardWidth = (avail - (cols - 1) * spacing) / cols;
        // 海报 3:4 + 间距 8 + 标题两行 39 + 指标行 20。
        final extent = cardWidth * 4 / 3 + 67;
        _tvCols = cols;
        _tvRowPitch = extent + runSpacing;
        final keys = _stableKeys(items);
        return GridView.builder(
          controller: _boardScroll(board),
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.fromLTRB(inset, 6, inset, 32),
          // ignore: deprecated_member_use
          cacheExtent: 600,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cols,
            mainAxisSpacing: runSpacing,
            crossAxisSpacing: spacing,
            mainAxisExtent: extent,
          ),
          itemCount: items.length,
          // keyed 卡整批重排按稳定键迁移 element/焦点。
          findChildIndexCallback: (key) {
            if (key is! ValueKey<String>) return null;
            final at = keys.indexOf(key.value);
            return at < 0 ? null : at;
          },
          itemBuilder: (context, i) {
            final item = items[i];
            final character = item.character;
            if (character != null) {
              return _CharacterRankCard(
                key: ValueKey(keys[i]),
                cardFocusNode: _pool.node(_rowKey(board.id, keys[i])),
                trailingFocusNode: _pool.node(
                  _rowKey(board.id, keys[i], trailing: true),
                ),
                item: item,
                onTap: () => _openCharacter(character, board),
              );
            }
            final drama = item.drama;
            if (drama == null) return const SizedBox.shrink();
            final upcoming = item.isUpcoming || board.isSubscribe;
            return _RankCard(
              key: ValueKey(keys[i]),
              cardFocusNode: _pool.node(_rowKey(board.id, keys[i])),
              trailingFocusNode: _pool.node(
                _rowKey(board.id, keys[i], trailing: true),
              ),
              item: item,
              repository: _repository,
              upcoming: upcoming,
              reserved: upcoming && _book.isReserved(drama.id),
              onTap: () => upcoming
                  ? unawaited(_reserve(drama, i, board.id, keys[i]))
                  : _open(drama),
              onReserve: upcoming
                  ? () => unawaited(_reserve(drama, i, board.id, keys[i]))
                  : null,
              followed: widget.store.isFavorite(drama.id),
              onFollow: upcoming
                  ? null
                  : () => quickFollow(context, widget.store, drama),
              contextActions: _contextActions(item, upcoming: upcoming),
            );
          },
        );
      },
    );
  }
}

/// 横滑胶囊行（照发现页 CategoryTabs 范式）：单行可滚、
/// 选中自动滚入居中。用 CapsuleScrollRow 全量建出胶囊，
/// 不用懒加载 ListView——切组停同名远榜/切源换批时选中
/// 胶囊可能在屏外远处未建出，ensureVisible 拿不到
/// context 就滚不进去，选中态留在屏外看不见。
/// 标签集变化（切组/切源）经 revealToken 触发滚入校正。
class _BoardChipRow extends StatelessWidget {
  const _BoardChipRow({
    required this.inset,
    required this.labels,
    required this.selected,
    required this.onTap,
    this.strong = false,
    this.redSelected = false,
    this.focusNodes,
  });
  final double inset;
  final List<String> labels;
  final int selected;
  final bool strong;

  /// TV 单行榜单胶囊红选中（糖葫芦口径）；其余形态白胶囊。
  final bool redSelected;
  final ValueChanged<int> onTap;

  /// 段表登记的胶囊节点（与 labels 一一对应）；不传自带节点。
  final List<FocusNode>? focusNodes;

  @override
  Widget build(BuildContext context) {
    final television = AppScope.tvLayoutOf(context);
    final form = AppScope.formFactorOf(context);
    final remote = television || form == FormFactor.pad;
    return SizedBox(
      height: (television ? V3.chipRowHeightTv : V3.chipRowHeight) + 12,
      child: CapsuleScrollRow(
        selectedIndex: selected,
        revealToken: labels.join('|'),
        padding: EdgeInsets.fromLTRB(inset, 10, inset, 2),
        spacing: V3.chipGap,
        children: [
          for (final (i, label) in labels.indexed)
            FocusRing(
              radius: V3.radiusPill,
              child: _BoardChip(
                label: label,
                selected: i == selected,
                strong: strong,
                redSelected: redSelected,
                television: television,
                focusNode: focusNodes?[i],
                // 遥控焦点落胶囊即选中（同 TvTabRow 口径），
                // 焦点与选中不脱节；同值守卫防重复触发加载。
                onFocusSelect: remote && i != selected ? () => onTap(i) : null,
                onTap: () => onTap(i),
              ),
            ),
        ],
      ),
    );
  }
}

class _CircleButton extends StatelessWidget {
  const _CircleButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.autofocus = false,
    this.focusNode,
    this.dimmed = false,
  });
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool autofocus;
  final FocusNode? focusNode;

  /// busy 弱化但不禁用（禁用正聚焦钮会掉焦）。
  final bool dimmed;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: tooltip,
    // 白色细边焦点环（此前圆钮只有默认高亮、无细边）。
    child: FocusRing(
      radius: 999,
      child: Material(
        color: V3.circleButton,
        shape: const CircleBorder(side: BorderSide(color: V3.glassCardBorder)),
        child: InkWell(
          customBorder: const CircleBorder(),
          autofocus: autofocus,
          focusNode: focusNode,
          focusColor: Colors.transparent,
          onTap: onTap,
          child: SizedBox(
            width: V3.headerCircleSize,
            height: V3.headerCircleSize,
            child: Icon(
              icon,
              color: dimmed ? V3.textSecondary : V3.textPrimary,
              size: 18,
            ),
          ),
        ),
      ),
    ),
  );
}

class _BoardChip extends StatelessWidget {
  const _BoardChip({
    required this.label,
    required this.selected,
    required this.onTap,
    this.strong = false,
    this.redSelected = false,
    this.television = false,
    this.focusNode,
    this.onFocusSelect,
  });
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final FocusNode? focusNode;

  /// 选中红底白字（TV 单行）；默认白胶囊黑字不变。
  final bool redSelected;

  /// 遥控落焦即选中回调（已选中/非遥控时为 null）。
  final VoidCallback? onFocusSelect;

  /// 第一排内容组字重更强，与第二排榜单分层，选中态同款白胶囊。
  final bool strong;
  final bool television;

  static const _red = Color(0xFFE60023);

  @override
  Widget build(BuildContext context) => Material(
    color: selected ? (redSelected ? _red : V3.pillWhite) : V3.glassCard,
    borderRadius: BorderRadius.circular(V3.radiusPill),
    child: InkWell(
      borderRadius: BorderRadius.circular(V3.radiusPill),
      focusNode: focusNode,
      focusColor: Colors.transparent,
      onFocusChange: (focused) {
        if (focused) onFocusSelect?.call();
      },
      onTap: onTap,
      child: Container(
        height: television ? V3.chipHeightTv : V3.chipHeight,
        alignment: Alignment.center,
        padding: EdgeInsets.symmetric(
          horizontal: television ? V3.chipPaddingHTv : V3.chipPaddingH,
        ),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(V3.radiusPill),
          border: Border.all(
            color: selected
                ? (redSelected ? _red : V3.pillWhite)
                : V3.glassCardBorder,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected
                ? (redSelected ? Colors.white : V3.onPillWhite)
                : V3.textSecondary,
            fontSize: television ? V3.fontChipTv : V3.fontChip,
            fontWeight: strong ? FontWeight.w800 : FontWeight.w600,
          ),
        ),
      ),
    ),
  );
}

/// 指标文案：接口 metric 原文优先（如「评分9.6」「125万
/// 收藏」「5020万热度」）；原文缺失时 TV 才回退真实字段
/// score/heat/views，字段没有就不显示，绝不造数字。
/// 手机/pad 不加 score 回退，保持原口径。
String _rankingMetricText(RankingItem item, {required bool television}) {
  if (item.metric.isNotEmpty) return item.metric;
  final drama = item.drama;
  if (drama == null) return '';
  if (television && drama.score.isNotEmpty) return tr('评分{0}', [drama.score]);
  if (drama.heat.isNotEmpty) return tr('{0}热度', [drama.heat]);
  return drama.views;
}

/// 指标配色：TV 评分/收藏红（糖葫芦口径），预约橙、社交
/// 金、热度金；非 TV 沿用原配色。
Color _rankingMetricColor(RankingItem item, {required bool television}) {
  if (television &&
      (item.metricType == 'score' || item.metricType == 'collect')) {
    return const Color(0xFFFF4040);
  }
  return switch (item.metricType) {
    'score' => V3.rating,
    'expect' => V3.metricExpect,
    'share' || 'collect' || 'like' => V3.metricSocial,
    // 星光值金（官方 rec_text_item 橙金口径）。
    'starlight' => V3.rankGold,
    _ => V3.rating,
  };
}

class _RankRow extends StatefulWidget {
  const _RankRow({
    super.key,
    this.rowFocusNode,
    this.trailingFocusNode,
    required this.item,
    required this.repository,
    required this.onTap,
    this.television = false,
    this.upcoming = false,
    this.reserved = false,
    this.onReserve,
    this.followed,
    this.onFollow,
    this.contextActions = const [],
  });
  final RankingItem item;
  final List<DramaContextAction> contextActions;

  /// 段表登记节点（页面节点池持有，行重建/换批不丢落点）。
  final FocusNode? rowFocusNode;
  final FocusNode? trailingFocusNode;
  final AppRepository repository;
  final bool television;
  final VoidCallback onTap;
  final bool upcoming;
  final bool reserved;
  final VoidCallback? onReserve;

  /// 行尾快速追剧（非预约行 pad/TV）：右键进钮、OK 切换。
  final bool? followed;
  final VoidCallback? onFollow;

  @override
  State<_RankRow> createState() => _RankRowState();
}

class _RankRowState extends State<_RankRow> {
  // 外部段表节点由页面池持有不释放；未传时自建自释放。
  late final _ownRowFocus = FocusNode(debugLabel: 'rank-row');
  late final _ownTrailingFocus = FocusNode(debugLabel: 'rank-trailing');
  FocusNode get _rowFocus => widget.rowFocusNode ?? _ownRowFocus;
  FocusNode get _trailingFocus => widget.trailingFocusNode ?? _ownTrailingFocus;

  @override
  void dispose() {
    if (widget.rowFocusNode == null) _ownRowFocus.dispose();
    if (widget.trailingFocusNode == null) _ownTrailingFocus.dispose();
    super.dispose();
  }

  /// 行尾钮（追剧/预约）在整行矩形内，几何遍历会排除
  /// 内嵌候选、右键落不到——显式段表：行右键进钮、钮
  /// 左键回行；钮上下冒泡页面段表走同列。
  /// 已预约钮保持可聚焦（只拦重复动作），右键照常进钮、
  /// 左键回行，不让预约成功把焦点悬空（P1）。
  KeyEventResult _onKey(KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final trailingEnabled = widget.onFollow != null || widget.upcoming;
    if (!trailingEnabled) return KeyEventResult.ignored;
    final intended = intendedFocusNode();
    if (event.logicalKey == LogicalKeyboardKey.arrowRight &&
        (_rowFocus.hasPrimaryFocus || intended == _rowFocus)) {
      focusSync(_trailingFocus);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowLeft &&
        (_trailingFocus.hasPrimaryFocus || intended == _trailingFocus)) {
      focusSync(_rowFocus);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// 指标按口径着色，文案始终接口原文（TV 缺原文才回退
  /// 真实 score/heat/views 字段）。
  Color get _metricColor =>
      _rankingMetricColor(widget.item, television: widget.television);

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    // 本行只由剧集行构建（角色行走 _CharacterRankRow）。
    final drama = item.drama!;
    final metric = _rankingMetricText(item, television: widget.television);
    final rankColor = switch (item.rank) {
      1 => V3.rankGold,
      2 => V3.rankSilver,
      3 => V3.rankBronze,
      _ => V3.textTertiary,
    };
    // 集数角标只显可信集数（displayEpisodes 滤掉 1000 这类
    // 占位值），预约榜未上线无集数不显，宁缺勿假。
    final episodes = drama.episodeLabel;
    Widget row = Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => _onKey(event),
      child: FocusRing(
        radius: V3.radiusCard,
        child: InkWell(
          focusNode: _rowFocus,
          onTap: widget.onTap,
          // PC hover 提亮不抢键盘焦点。
          hoverColor: Colors.white.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(V3.radiusCard),
          focusColor: Colors.transparent,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Row(
              children: [
                SizedBox(
                  width: widget.television ? 64 : 52,
                  child: Text(
                    '${item.rank}',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: rankColor,
                      fontSize: item.rank <= 3
                          ? (widget.television ? 40 : 34)
                          : (widget.television ? 30 : 26),
                      fontWeight: FontWeight.w900,
                      fontStyle: FontStyle.italic,
                    ),
                  ),
                ),
                Stack(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(V3.radiusPoster),
                      child: SizedBox(
                        // TV 列表行收紧：海报 84x112+上下 10
                        // =132 行高（原 148 大空白），信息列
                        // 补简介行提高密度。
                        width: widget.television ? 84 : 76,
                        height: widget.television ? 112 : 104,
                        child: CoverImage(
                          drama: drama,
                          repository: widget.repository,
                          placeholder: const ColoredBox(color: V3.bgCard),
                        ),
                      ),
                    ),
                    if (episodes.isNotEmpty)
                      Positioned(
                        right: 6,
                        bottom: 6,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black54,
                            borderRadius: BorderRadius.circular(V3.radiusBadge),
                          ),
                          child: Text(
                            episodes,
                            style: const TextStyle(
                              fontSize: V3.fontBadge,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        drama.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: V3.textPrimary,
                          fontSize: widget.television ? 18 : V3.fontCardTitle,
                          fontWeight: FontWeight.w600,
                          height: 1.3,
                        ),
                      ),
                      if (drama.category.isNotEmpty ||
                          (widget.television && episodes.isNotEmpty)) ...[
                        const SizedBox(height: 6),
                        Text(
                          // TV 元信息行：分类·集数（真实字段，
                          // 缺哪项少哪项）；非 TV 只分类不变。
                          [
                            if (drama.category.isNotEmpty) drama.category,
                            if (widget.television && episodes.isNotEmpty)
                              episodes,
                          ].join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: V3.textTertiary,
                            fontSize: V3.fontCardSub,
                          ),
                        ),
                      ],
                      if (widget.television &&
                          drama.description.trim().isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Text(
                          drama.description.trim(),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: V3.textSecondary,
                            fontSize: V3.fontCardSub,
                            height: 1.35,
                          ),
                        ),
                      ],
                      if (metric.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Text(
                          metric,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: _metricColor,
                            fontSize: V3.fontCardSub,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (widget.upcoming) ...[
                  const SizedBox(width: 12),
                  // 已预约不禁用：禁用正聚焦的钮焦点掉回 scope
                  // 四方向全死（P1）。保持可聚焦、弱化配色，
                  // 再按走 _reserve 的已预约提示拦重复动作。
                  FocusRing(
                    radius: 999,
                    child: FilledButton.icon(
                      focusNode: _trailingFocus,
                      style: widget.reserved
                          ? FilledButton.styleFrom(
                              backgroundColor: V3.bgCard,
                              foregroundColor: V3.textSecondary,
                              side: const BorderSide(color: V3.glassCardBorder),
                            )
                          : null,
                      icon: Icon(
                        widget.reserved
                            ? Icons.event_available_rounded
                            : Icons.event_outlined,
                        size: 18,
                      ),
                      label: Text(widget.reserved ? tr('已预约') : tr('预约')),
                      onPressed: widget.onReserve,
                    ),
                  ),
                ] else if (widget.onFollow != null) ...[
                  const SizedBox(width: 12),
                  FollowCapsuleButton(
                    followed: widget.followed ?? false,
                    onPressed: widget.onFollow!,
                    focusNode: _trailingFocus,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
    return _contextMenuWrap(context, widget.contextActions, row);
  }
}

/// PC 右键菜单包装（仅 pcTvLayout 且有真实动作时）。
Widget _contextMenuWrap(
  BuildContext context,
  List<DramaContextAction> actions,
  Widget child,
) => AppScope.pcTvLayoutOf(context) && actions.isNotEmpty
    ? GestureDetector(
        behavior: HitTestBehavior.deferToChild,
        onSecondaryTapDown: (details) =>
            showDramaContextMenu(context, details.globalPosition, actions),
        child: child,
      )
    : child;

/// TV 栅格海报卡（照糖葫芦版式自写）：TOP1 红/TOP2 橙/
/// TOP3 蓝/#4… 角标、集数徽标（可信集数才显）、标题下
/// 真实指标原文（评分/收藏红，字段缺失不显不造）。
/// 卡 OK 进详情（预约榜走预约）；卡下键进追剧/预约钮
/// （段表在页面，294 快速追剧口径：追剧钮仅卡/钮聚焦
/// 显形，预约钮常显且已预约不禁用保焦）。
class _RankCard extends StatefulWidget {
  const _RankCard({
    super.key,
    required this.cardFocusNode,
    required this.trailingFocusNode,
    required this.item,
    required this.repository,
    required this.onTap,
    this.upcoming = false,
    this.reserved = false,
    this.onReserve,
    this.followed,
    this.onFollow,
    this.contextActions = const [],
  });
  final List<DramaContextAction> contextActions;
  final FocusNode cardFocusNode;
  final FocusNode trailingFocusNode;
  final RankingItem item;
  final AppRepository repository;
  final VoidCallback onTap;
  final bool upcoming;
  final bool reserved;
  final VoidCallback? onReserve;
  final bool? followed;
  final VoidCallback? onFollow;

  @override
  State<_RankCard> createState() => _RankCardState();
}

class _RankCardState extends State<_RankCard> {
  bool _cardFocused = false;
  bool _trailingFocused = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    // 本卡只由剧集行构建（角色行走 _CharacterRankCard）。
    final drama = item.drama!;
    final metric = _rankingMetricText(item, television: true);
    final episodes = drama.episodeLabel;
    // PC hover 显追剧胶囊+提亮，不抢键盘焦点。
    final capsuleVisible =
        _cardFocused ||
        _trailingFocused ||
        (AppScope.pcTvLayoutOf(context) && _hovered);
    final (badgeText, badgeColor) = switch (item.rank) {
      1 => ('TOP 1', const Color(0xFFE60023)),
      2 => ('TOP 2', const Color(0xFFFF9500)),
      3 => ('TOP 3', const Color(0xFF0096E6)),
      _ => ('#${item.rank}', Colors.black54),
    };
    return _contextMenuWrap(
      context,
      widget.contextActions,
      Semantics(
        label: drama.title,
        child: FocusRing(
          radius: V3.radiusPoster,
          child: InkWell(
            focusNode: widget.cardFocusNode,
            onTap: widget.onTap,
            hoverColor: Colors.white.withValues(alpha: 0.06),
            onHover: (hovered) {
              if (_hovered != hovered) setState(() => _hovered = hovered);
            },
            borderRadius: BorderRadius.circular(V3.radiusPoster),
            focusColor: Colors.transparent,
          onFocusChange: (focused) {
            if (_cardFocused != focused) {
              setState(() => _cardFocused = focused);
            }
          },
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AspectRatio(
                aspectRatio: 3 / 4,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(V3.radiusPoster),
                      child: CoverImage(
                        drama: drama,
                        repository: widget.repository,
                        placeholder: const ColoredBox(color: V3.bgCard),
                      ),
                    ),
                    Positioned(
                      left: 6,
                      top: 6,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: badgeColor,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          badgeText,
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w800,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                    if (episodes.isNotEmpty)
                      Positioned(
                        left: 6,
                        bottom: 6,
                        // 追剧胶囊显形时让位，避免压住集数徽标。
                        child: Opacity(
                          opacity: capsuleVisible && !widget.upcoming ? 0 : 1,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.black54,
                              borderRadius: BorderRadius.circular(
                                V3.radiusBadge,
                              ),
                            ),
                            child: Text(
                              episodes,
                              style: const TextStyle(
                                fontSize: V3.fontBadge,
                                fontWeight: FontWeight.w700,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ),
                      ),
                    Positioned(
                      right: 6,
                      bottom: 6,
                      child: Focus(
                        canRequestFocus: false,
                        skipTraversal: true,
                        onFocusChange: (focused) {
                          if (_trailingFocused != focused) {
                            setState(() => _trailingFocused = focused);
                          }
                        },
                        child: widget.upcoming
                            ? FilledButton.icon(
                                focusNode: widget.trailingFocusNode,
                                style: widget.reserved
                                    ? FilledButton.styleFrom(
                                        backgroundColor: V3.bgCard,
                                        foregroundColor: V3.textSecondary,
                                        side: const BorderSide(
                                          color: V3.glassCardBorder,
                                        ),
                                        visualDensity: VisualDensity.compact,
                                      )
                                    : FilledButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                      ),
                                icon: Icon(
                                  widget.reserved
                                      ? Icons.event_available_rounded
                                      : Icons.event_outlined,
                                  size: 16,
                                ),
                                label: Text(
                                  widget.reserved ? tr('已预约') : tr('预约'),
                                ),
                                onPressed: widget.onReserve,
                              )
                            : AnimatedOpacity(
                                opacity: capsuleVisible ? 1 : 0,
                                duration: const Duration(milliseconds: 120),
                                child: IgnorePointer(
                                  ignoring: !capsuleVisible,
                                  child: ExcludeSemantics(
                                    excluding: !capsuleVisible,
                                    child: FollowCapsuleButton(
                                      followed: widget.followed ?? false,
                                      onPressed: widget.onFollow!,
                                      focusNode: widget.trailingFocusNode,
                                    ),
                                  ),
                                ),
                              ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(
                height: 39,
                child: Text(
                  drama.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: V3.textPrimary,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    height: 1.3,
                  ),
                ),
              ),
              SizedBox(
                height: 20,
                child: metric.isEmpty
                    ? null
                    : Text(
                        metric,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: _rankingMetricColor(item, television: true),
                          fontSize: V3.fontCardSubTv,
                          fontWeight: FontWeight.w700,
                        ),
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

/// 角色头像：官方头像原文；缺失/加载失败显首字占位，
/// 不拿剧集封面冒充。
class _CharacterAvatar extends StatelessWidget {
  const _CharacterAvatar({required this.character, required this.size});
  final RankingCharacter character;
  final double size;

  @override
  Widget build(BuildContext context) {
    final placeholder = ColoredBox(
      color: V3.bgCard,
      child: Center(
        child: Text(
          character.name.isEmpty ? '?' : character.name.characters.first,
          style: TextStyle(
            color: V3.textSecondary,
            fontSize: size * 0.4,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
    return ClipOval(
      child: SizedBox(
        width: size,
        height: size,
        child: character.avatar.isEmpty
            ? placeholder
            : Image.network(
                character.avatar,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => placeholder,
              ),
      ),
    );
  }
}

/// 「相关搜索」标注钮：角色行点击去向明示（角色名搜索，
/// 不是角色主页/详情）；行尾焦点位与剧行追剧钮同段表。
class _CharacterSearchChip extends StatelessWidget {
  const _CharacterSearchChip({required this.focusNode, required this.onTap});
  final FocusNode focusNode;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => FocusRing(
    radius: 999,
    child: OutlinedButton.icon(
      focusNode: focusNode,
      style: OutlinedButton.styleFrom(
        foregroundColor: V3.textSecondary,
        side: const BorderSide(color: V3.glassCardBorder),
        visualDensity: VisualDensity.compact,
      ),
      icon: const Icon(Icons.search_rounded, size: 16),
      label: Text(tr('相关搜索')),
      onPressed: onTap,
    ),
  );
}

/// 角色星光榜名次行（手机/pad/TV 列表）：名次+头像+名+
/// 星光值+动态原文+近期标签，行尾相关搜索标注。
class _CharacterRankRow extends StatelessWidget {
  const _CharacterRankRow({
    super.key,
    required this.rowFocusNode,
    required this.trailingFocusNode,
    required this.item,
    required this.television,
    required this.onTap,
  });
  final FocusNode rowFocusNode;
  final FocusNode trailingFocusNode;
  final RankingItem item;
  final bool television;
  final VoidCallback onTap;

  KeyEventResult _onKey(KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final intended = intendedFocusNode();
    if (event.logicalKey == LogicalKeyboardKey.arrowRight &&
        (rowFocusNode.hasPrimaryFocus || intended == rowFocusNode)) {
      focusSync(trailingFocusNode);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowLeft &&
        (trailingFocusNode.hasPrimaryFocus || intended == trailingFocusNode)) {
      focusSync(rowFocusNode);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final character = item.character!;
    final rankColor = switch (item.rank) {
      1 => V3.rankGold,
      2 => V3.rankSilver,
      3 => V3.rankBronze,
      _ => V3.textTertiary,
    };
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => _onKey(event),
      child: FocusRing(
        radius: V3.radiusCard,
        child: InkWell(
          focusNode: rowFocusNode,
          onTap: onTap,
          hoverColor: Colors.white.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(V3.radiusCard),
          focusColor: Colors.transparent,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Row(
              children: [
                SizedBox(
                  width: television ? 64 : 52,
                  child: Text(
                    '${item.rank}',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: rankColor,
                      fontSize: item.rank <= 3
                          ? (television ? 40 : 34)
                          : (television ? 30 : 26),
                      fontWeight: FontWeight.w900,
                      fontStyle: FontStyle.italic,
                    ),
                  ),
                ),
                _CharacterAvatar(
                  character: character,
                  size: television ? 84 : 72,
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        character.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: V3.textPrimary,
                          fontSize: television ? 18 : V3.fontCardTitle,
                          fontWeight: FontWeight.w600,
                          height: 1.3,
                        ),
                      ),
                      if (item.metric.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          item.metric,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: V3.rankGold,
                            fontSize: V3.fontCardSub,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                      if (character.dynamicText.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          character.dynamicText,
                          maxLines: television ? 2 : 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: V3.textSecondary,
                            fontSize: V3.fontCardSub,
                            height: 1.35,
                          ),
                        ),
                      ],
                      if (character.tags.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          character.tags.join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: V3.textTertiary,
                            fontSize: V3.fontCardSub,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                _CharacterSearchChip(
                  focusNode: trailingFocusNode,
                  onTap: onTap,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 角色星光榜 TV 栅格卡：头像居中+TOP 角标+相关搜索
/// 标注常显（不藏焦点后），卡/钮 OK 均走角色名搜索；
/// 段表下键进钮与剧卡同口径。
class _CharacterRankCard extends StatelessWidget {
  const _CharacterRankCard({
    super.key,
    required this.cardFocusNode,
    required this.trailingFocusNode,
    required this.item,
    required this.onTap,
  });
  final FocusNode cardFocusNode;
  final FocusNode trailingFocusNode;
  final RankingItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final character = item.character!;
    final (badgeText, badgeColor) = switch (item.rank) {
      1 => ('TOP 1', const Color(0xFFE60023)),
      2 => ('TOP 2', const Color(0xFFFF9500)),
      3 => ('TOP 3', const Color(0xFF0096E6)),
      _ => ('#${item.rank}', Colors.black54),
    };
    return Semantics(
      label: character.name,
      child: FocusRing(
        radius: V3.radiusPoster,
        child: InkWell(
          focusNode: cardFocusNode,
          onTap: onTap,
          hoverColor: Colors.white.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(V3.radiusPoster),
          focusColor: Colors.transparent,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AspectRatio(
                aspectRatio: 3 / 4,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(V3.radiusPoster),
                      child: ColoredBox(
                        color: V3.bgCard,
                        child: Center(
                          child: _CharacterAvatar(
                            character: character,
                            size: 96,
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      left: 6,
                      top: 6,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: badgeColor,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          badgeText,
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w800,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      right: 6,
                      bottom: 6,
                      child: _CharacterSearchChip(
                        focusNode: trailingFocusNode,
                        onTap: onTap,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(
                height: 39,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      character.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: V3.textPrimary,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        height: 1.3,
                      ),
                    ),
                    if (character.dynamicText.isNotEmpty)
                      Text(
                        character.dynamicText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: V3.textSecondary,
                          fontSize: V3.fontCardSub,
                          height: 1.3,
                        ),
                      ),
                  ],
                ),
              ),
              SizedBox(
                height: 20,
                child: item.metric.isEmpty
                    ? null
                    : Text(
                        item.metric,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: V3.rankGold,
                          fontSize: V3.fontCardSubTv,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
