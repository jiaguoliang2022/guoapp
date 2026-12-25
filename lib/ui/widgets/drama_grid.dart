import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../drama_feed.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../theme/motion.dart';
import 'drama_tile.dart';
import '../v3/v3_tokens.dart';
import 'focus_ring.dart';
import 'group_card.dart';
import 'pill_button.dart';
import 'motion/motion_widgets.dart';

/// PC 全套照 TV 栅格列数（315，参考小果窗口化机制）：
/// 元素尺寸基本恒定、靠列数增减吃宽度，不整体等比放大。
/// 原断点太粗（内容宽 1500–1900 同为七列），小窗与全屏
/// 同列同字号观感几乎一样大。新公式按目标卡宽 ~192 算
/// 列：720 窗内容~624 三列、默认窗~1094 五列、1280 窗
/// ~1184 六列、1600 窗~1504 七列、1920 全屏~1824 九列，
/// 卡宽 175–210 基本恒定；超宽同公式加列不失控。
/// 真 TV 公式不动。
@visibleForTesting
int pcTvGridColumns(double width) =>
    ((width + V3.cardGapTv) / (192 + V3.cardGapTv)).round().clamp(3, 16);

(int, double, double) _gridLayoutFor(
  FormFactor form,
  double width, {
  bool pcTv = false,
}) => pcTv
    ? (pcTvGridColumns(width), V3.cardGapTv, 24.0)
    : switch (form) {
        FormFactor.phone => (3, V3.cardGap, 22.0),
        // TV 对齐糖葫芦：窄侧栏（逻辑宽 7.5% 钳 72–120）
        // 后卡宽目标 ~150，按内容宽算列钳 3–16（4K 低
        // 密度逻辑宽加列防卡宽失控）。首页/分类页/搜索页/
        // 骨架屏共用此公式；追剧/历史同公式在各自页面。
        FormFactor.television => (
          ((width + V3.cardGapTv) / 168).round().clamp(3, 16),
          V3.cardGapTv,
          24.0,
        ),
        FormFactor.window => (
          math.max(2, ((width + 16) / 164).floor()),
          16.0,
          24.0,
        ),
        FormFactor.pad => ((width / 180).floor().clamp(4, 9), 18.0, 22.0),
      };

(int, double, double) _posterGridLayoutFor(
  FormFactor form,
  double width, {
  bool pcTv = false,
}) => pcTv
    ? (pcTvGridColumns(width), V3.cardGapTv, 24.0)
    : switch (form) {
        FormFactor.phone => (3, V3.cardGap, 22.0),
        FormFactor.television => (5, V3.cardGapTv, 24.0),
        FormFactor.pad || FormFactor.window => (() {
          final desktop = form == FormFactor.window;
          final minimum = desktop ? 140.0 : 150.0;
          final gap = 16.0;
          final columns = ((width + gap) / (minimum + gap)).floor().clamp(
            1,
            99,
          );
          return (columns, gap, 22.0);
        })(),
      };

(int, double, double) _gridLayout(BuildContext context, double width) =>
    _gridLayoutFor(
      AppScope.formFactorOf(context),
      width,
      pcTv: AppScope.pcTvLayoutOf(context),
    );

/// 栅格列数公式的测试入口（TV 卡宽对齐口径见 _gridLayoutFor）。
@visibleForTesting
(int, double, double) dramaGridLayoutFor(FormFactor form, double width) =>
    _gridLayoutFor(form, width);

double dramaTileWidth(BuildContext context, double width) {
  final (columns, spacing, _) = _gridLayout(context, width);
  return (width - (columns - 1) * spacing) / columns;
}

SliverGridDelegate dramaGridDelegate(BuildContext context, double width) {
  final (columns, spacing, runSpacing) = _gridLayout(context, width);
  final tile = dramaTileWidth(context, width);
  return SliverGridDelegateWithFixedCrossAxisCount(
    crossAxisCount: columns,
    crossAxisSpacing: spacing,
    mainAxisSpacing: runSpacing,
    mainAxisExtent: DramaTile.extentFor(context, tile),
  );
}

class GridColumnsRef {
  int value = 1;
}

class AdaptivePosterGridDelegate extends SliverGridDelegate {
  AdaptivePosterGridDelegate({
    required this.formFactor,
    required this.textScaler,
    required this.television,
    this.pcTv = false,
    this.dramaTile = false,
    this.columnsRef,
  });

  factory AdaptivePosterGridDelegate.drama(
    BuildContext context, {
    GridColumnsRef? columnsRef,
  }) => AdaptivePosterGridDelegate(
    formFactor: AppScope.formFactorOf(context),
    textScaler: MediaQuery.textScalerOf(context),
    television: AppScope.tvLayoutOf(context),
    pcTv: AppScope.pcTvLayoutOf(context),
    dramaTile: true,
    columnsRef: columnsRef,
  );

  factory AdaptivePosterGridDelegate.progress(
    BuildContext context, {
    GridColumnsRef? columnsRef,
  }) => AdaptivePosterGridDelegate(
    formFactor: AppScope.formFactorOf(context),
    textScaler: MediaQuery.textScalerOf(context),
    television: AppScope.tvLayoutOf(context),
    pcTv: AppScope.pcTvLayoutOf(context),
    dramaTile: false,
    columnsRef: columnsRef,
  );

  final FormFactor formFactor;
  final TextScaler textScaler;
  final bool television;
  final bool pcTv;
  final bool dramaTile;
  final GridColumnsRef? columnsRef;

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) {
    final width = constraints.crossAxisExtent;
    final (columns, spacing, runSpacing) = dramaTile
        ? _gridLayoutFor(formFactor, width, pcTv: pcTv)
        : _posterGridLayoutFor(formFactor, width, pcTv: pcTv);
    columnsRef?.value = columns;
    final usableWidth = math.max(0.0, width - spacing * (columns - 1));
    final tileWidth = usableWidth / columns;
    final mainExtent = dramaTile
        ? DramaTile.extentForMetrics(
            tileWidth,
            textScaler: textScaler,
            television: television,
          )
        : ProgressPoster.extentForMetrics(
            tileWidth,
            textScaler: textScaler,
            television: television,
          );
    return SliverGridRegularTileLayout(
      crossAxisCount: columns,
      mainAxisStride: mainExtent + runSpacing,
      crossAxisStride: tileWidth + spacing,
      childMainAxisExtent: mainExtent,
      childCrossAxisExtent: tileWidth,
      reverseCrossAxis: axisDirectionIsReversed(constraints.crossAxisDirection),
    );
  }

  @override
  bool shouldRelayout(covariant AdaptivePosterGridDelegate oldDelegate) =>
      oldDelegate.formFactor != formFactor ||
      oldDelegate.textScaler != textScaler ||
      oldDelegate.television != television ||
      oldDelegate.pcTv != pcTv ||
      oldDelegate.dramaTile != dramaTile;
}

/// 网格行首尾左右键逐格跨行。分组网格（历史时段组）传
/// [hasNextGroup]/[hasPreviousGroup]：组末右键进下一组首项、
/// 组首左键回上一组末项，不在组边界吞键停住（组内只有
/// 一项时右键曾全死，下一组够不着）。
///
/// 跨组优先走 [onNextGroup]/[onPreviousGroup] 显式落点：
/// 下一组首项可能在懒 sliver 屏外未挂载，nextFocus 的
/// traversal 顺序里根本没有它，调用失败还返回 handled
/// 就会吞键卡在组末。显式回调负责先滚再落焦（返回
/// true 表示已受理落焦链）；返回 false 或无回调且遍历
/// 失败时返回 ignored，交外层几何查找兜底，不吞键。
KeyEventResult wrapGridRow(
  int index,
  int columns,
  int count,
  KeyEvent event, {
  bool hasNextGroup = false,
  bool hasPreviousGroup = false,
  bool Function()? onNextGroup,
  bool Function()? onPreviousGroup,
}) {
  if (event is KeyUpEvent) return KeyEventResult.ignored;
  final primary = FocusManager.instance.primaryFocus;
  final last = count - 1;
  switch (event.logicalKey) {
    case LogicalKeyboardKey.arrowRight
        when index % columns == columns - 1 || index == last:
      if (index < last) {
        return (primary?.nextFocus() ?? false)
            ? KeyEventResult.handled
            : KeyEventResult.ignored;
      }
      if (!hasNextGroup) return KeyEventResult.handled;
      if (onNextGroup != null) {
        return onNextGroup() ? KeyEventResult.handled : KeyEventResult.ignored;
      }
      return (primary?.nextFocus() ?? false)
          ? KeyEventResult.handled
          : KeyEventResult.ignored;
    case LogicalKeyboardKey.arrowLeft
        when index % columns == 0 && (index > 0 || hasPreviousGroup):
      if (index == 0 && onPreviousGroup != null) {
        return onPreviousGroup()
            ? KeyEventResult.handled
            : KeyEventResult.ignored;
      }
      return (primary?.previousFocus() ?? false)
          ? KeyEventResult.handled
          : KeyEventResult.ignored;
    default:
      return KeyEventResult.ignored;
  }
}

/// 稳定键表：剧 id + 同 id 第几次出现（`id#occurrence`），
/// 一趟 O(n) 算完。旧实现逐格回扫前面条目是 O(n²)，
/// 长列表每帧构建都付一遍；键规则不变，焦点节点复用语义不变。
@visibleForTesting
List<String> dramaGridKeysFor(List<Drama> items) {
  final seen = <String, int>{};
  return [
    for (final drama in items)
      '${drama.id}#${seen.update(drama.id, (n) => n + 1, ifAbsent: () => 0)}',
  ];
}

/// 网格外（页脚重试钮上键 / error 消失自救）回落网格的把手：
/// 页脚不在网格子树内，靠它把焦点送回指定格（先滚再落焦，
/// 目标未构建时 ensureFocus 重试）。一个网格一个把手，
/// 多页并存（分类分页）时每页各用各的，不要共用。
class DramaGridFocusHandle {
  _DramaSliverGridState? _state;

  void _attach(_DramaSliverGridState state) => _state = state;

  void _detach(_DramaSliverGridState state) {
    if (identical(_state, state)) _state = null;
  }

  /// 落焦到 [index] 格（越界钳到首尾）；网格不在树上/为空返回 false。
  bool focusIndex(int index) => _state?._focusIndexExternal(index) ?? false;

  /// 滚网格所在滚动区半屏（页脚未构建时先滚出来再落焦）。
  void scrollGrid(int direction) => _state?._scrollGrid(direction);
}

class DramaSliverGrid extends StatefulWidget {
  const DramaSliverGrid({
    super.key,
    required this.items,
    required this.onOpen,
    this.onMore,
    this.rankOf,
    this.watchedOf,
    this.followedOf,
    this.autofocus = false,
    this.entered,
    this.showScore = false,
    this.exploreBlur = false,
    this.firstFocusNode,
    this.onUpEdge,
    this.onLeftEdge,
    this.onDownEdge,
    this.focusHandle,
    this.contextActionsOf,
  });
  final bool exploreBlur;
  final FocusNode? firstFocusNode;
  final List<Drama> items;
  final ValueChanged<Drama> onOpen;
  final ValueChanged<Drama>? onMore;
  final int? Function(Drama drama)? rankOf;
  final bool Function(Drama drama)? watchedOf;

  /// 快速追剧 opt-in：传了才在 pad/television 卡上渲染
  /// 追剧胶囊（卡下键进钮、OK 切换，切换走 [onMore]，
  /// 与长按/菜单键同一快速追剧路径）；不传行为不变。
  final bool Function(Drama drama)? followedOf;
  final bool autofocus;
  final Set<Object>? entered;
  final bool showScore;

  /// 首行上键 / 首列左键的出口（回分类胶囊 / 回侧栏）；
  /// 不传则停在原地，不靠几何遍历乱跳到顶栏或侧栏。
  final VoidCallback? onUpEdge;
  final VoidCallback? onLeftEdge;

  /// 末行下键出口（页脚 error 态落重试钮）：入参为当前格下标
  /// （回程按同列落回末行），返回 true 表示已落焦/已受理落焦链。
  /// 返回 false 或不传时末行下键原地停住（handled），
  /// 不靠几何遍历跳到页脚空白/相邻区。只 TV/平板显式链走，
  /// 手机/PC 不变。
  final bool Function(int index)? onDownEdge;

  /// 页脚回落网格的把手，见 [DramaGridFocusHandle]。
  final DramaGridFocusHandle? focusHandle;

  /// PC（pcTvLayout）卡片右键菜单动作（按剧生成，只传
  /// 真实可达项）；不传右键走原 onMore。
  final List<DramaContextAction> Function(Drama drama)? contextActionsOf;

  @override
  State<DramaSliverGrid> createState() => _DramaSliverGridState();
}

class _DramaSliverGridState extends State<DramaSliverGrid> {
  final _columns = GridColumnsRef();
  final _tileFocus = <String, FocusNode>{};

  /// 缓存键表（见 [dramaGridKeysFor]）：items 换表时在
  /// didUpdateWidget 一趟重算，构建逐格查表 O(1)。
  /// 刷新/头部插入后下标平移，键不变，焦点节点与 widget
  /// 不整格重建丢焦；同剧重复出现仍各用各的节点。
  List<String> _keys = const [];
  List<Drama>? _keysItems;

  String _keyFor(int index) => _keys[index];

  void _refreshKeys() {
    _keys = dramaGridKeysFor(widget.items);
    _keysItems = widget.items;
  }

  @override
  void initState() {
    super.initState();
    _refreshKeys();
    widget.focusHandle?._attach(this);
  }

  FocusNode _nodeFor(int index, Drama drama) {
    if (index == 0 && widget.firstFocusNode != null) {
      return widget.firstFocusNode!;
    }
    return _tileFocus.putIfAbsent(
      _keyFor(index),
      () => FocusNode(debugLabel: 'grid-tile-${drama.id}'),
    );
  }

  @override
  void didUpdateWidget(covariant DramaSliverGrid oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.focusHandle, widget.focusHandle)) {
      oldWidget.focusHandle?._detach(this);
      widget.focusHandle?._attach(this);
    }
    // items 同一表引用且长度未变：内容没换（父级因焦点/
    // 形态等重建最常见），键表与节点表原样有效，跳过
    // O(n) 键重算与消失扫描，旧焦点定位语义不变。
    // 原地增删改了长度则不跳，下方照常重算清理；
    // 同长原地换内容属调用方破坏不可变约定，不在此兜底
    // （build 的长度检查同样只认长度）。
    if (identical(oldWidget.items, widget.items) &&
        _keys.length == widget.items.length) {
      return;
    }
    // 数据刷新后清掉消失条目的节点；焦点若落在被清节点上，
    // 按旧 index 恢复到同位置新卡，不静默丢焦点（借鉴
    // THL remote_grid didUpdateWidget 机制，自行实现）。
    // 旧焦点定位认旧键表：items 原地被改时 oldWidget.items
    // 已是新内容，只有缓存的旧表还记得旧位置。
    final oldKeys = _keys;
    _refreshKeys();
    final primary = FocusManager.instance.primaryFocus;
    int? lostIndex;
    final aliveKeys = _keys.toSet();
    // 焦点所在旧卡的位置：按旧键表找，恢复到同位置新卡。
    if (primary != null) {
      for (var i = 0; i < oldKeys.length; i++) {
        if (_tileFocus[oldKeys[i]] == primary &&
            !aliveKeys.contains(oldKeys[i])) {
          lostIndex = i;
        }
      }
      // 焦点停在卡内追剧钮上时 primary 不是卡节点：认祖先
      // 网格 Focus 的稳定键定位旧格，条目消失同样恢复。
      if (lostIndex == null) {
        primary.context?.visitAncestorElements((element) {
          final ancestor = element.widget;
          if (ancestor is Focus && ancestor.key is ValueKey<String>) {
            final key = (ancestor.key! as ValueKey<String>).value;
            final index = oldKeys.indexOf(key);
            if (index >= 0) {
              if (!aliveKeys.contains(key)) lostIndex = index;
              return false;
            }
          }
          return true;
        });
      }
    }
    final stale = [
      for (final key in _tileFocus.keys)
        if (!aliveKeys.contains(key)) key,
    ];
    for (final key in stale) {
      final node = _tileFocus.remove(key);
      if (node == null) continue;
      if (node.hasFocus) {
        // 先 unfocus 再下一帧 dispose：不泄漏，也不在
        // 焦点恢复前把节点抽掉。
        node.unfocus();
        WidgetsBinding.instance.addPostFrameCallback((_) => node.dispose());
      } else {
        node.dispose();
      }
    }
    if (lostIndex case final lost? when widget.items.isNotEmpty) {
      final target = lost.clamp(0, widget.items.length - 1);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focusAt(target);
      });
    }
  }

  @override
  void dispose() {
    widget.focusHandle?._detach(this);
    for (final node in _tileFocus.values) {
      node.dispose();
    }
    super.dispose();
  }

  /// 页脚回落：钳位后先滚再落焦（方向向上，末行在页脚上方）。
  bool _focusIndexExternal(int index) {
    if (!mounted || widget.items.isEmpty) return false;
    _focusAt(index.clamp(0, widget.items.length - 1), direction: -1);
    return true;
  }

  /// 先滚再落焦：目标行未构建时先把页面滚半屏，
  /// 下一帧目标构建后再落焦（ensureFocus 两帧重试），
  /// 不再 context==null 直接放弃还吞键。
  /// [direction] 0=同行移动不纵滚，±1=跨行按向滚半屏。
  void _focusAt(int index, {int direction = 1}) {
    if (index < 0 || index >= widget.items.length) return;
    final node = _nodeFor(index, widget.items[index]);
    if (focusNodeAttached(node)) {
      revealFocus(node);
      return;
    }
    ensureFocus(
      node,
      scrollIntoView: direction == 0 ? null : () => _scrollGrid(direction),
    );
  }

  void _scrollGrid(int direction) {
    final position = Scrollable.maybeOf(context)?.position;
    if (position == null || position.axis != Axis.vertical) return;
    final step = position.viewportDimension * 0.5 * direction;
    final target = (position.pixels + step).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    // 长按连发 immediate，不叠滚动动画。
    position.jumpTo(target);
  }

  /// TV/平板网格显式方向键：左右行内走（行尾续下一行首）、
  /// 上下同列走。边缘口径（借鉴 THL remote_grid）：
  /// 首列左/首行上无出口时返回 ignored 交外层段表，
  /// 末行下走 onDownEdge 出口、无出口原地停；
  /// 只有真正移动才 handled；行尾右键 handled 原地停。
  /// 不用 nextFocus/几何遍历，避免焦点串到侧栏、顶栏、
  /// 相邻分页或屏外卡（分类页焦点乱跑的根源）。
  KeyEventResult _onTileKey(int index, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final form = AppScope.formFactorOf(context);
    // PC 全套照 TV：方向键走显式段表（键盘模式），
    // 鼠标单击/滚轮照常，hover 不抢焦点。
    if (form != FormFactor.pad && !AppScope.tvLayoutOf(context)) {
      return wrapGridRow(index, _columns.value, widget.items.length, event);
    }
    final columns = _columns.value < 1 ? 1 : _columns.value;
    final count = widget.items.length;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowRight:
        if (index + 1 >= count) return KeyEventResult.handled;
        // 同行右移不纵滚；行尾续下一行首才向下滚。
        _focusAt(index + 1, direction: index % columns == columns - 1 ? 1 : 0);
      case LogicalKeyboardKey.arrowLeft:
        if (index % columns == 0) {
          final exit = widget.onLeftEdge;
          if (exit == null) return KeyEventResult.ignored;
          exit();
          return KeyEventResult.handled;
        }
        _focusAt(index - 1, direction: 0);
      case LogicalKeyboardKey.arrowDown:
        if (index + columns >= count) {
          // 末行下键：有出口（页脚重试钮）才走，
          // 无出口/出口没落成原地停住，不跳空白。
          widget.onDownEdge?.call(index);
          return KeyEventResult.handled;
        }
        _focusAt(index + columns, direction: 1);
      case LogicalKeyboardKey.arrowUp:
        if (index < columns) {
          final exit = widget.onUpEdge;
          if (exit == null) return KeyEventResult.ignored;
          exit();
          return KeyEventResult.handled;
        }
        _focusAt(index - columns, direction: -1);
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    // items 原地增删（同表引用、长度变了）时补算键表，
    // 免得查表越界；正常换表已在 didUpdateWidget 算好。
    if (!identical(_keysItems, widget.items) ||
        _keys.length != widget.items.length) {
      _refreshKeys();
    }
    return SliverGrid.builder(
      gridDelegate: AdaptivePosterGridDelegate.drama(
        context,
        columnsRef: _columns,
      ),
      itemCount: widget.items.length,
      itemBuilder: (context, index) {
        final drama = widget.items[index];
        final tile = Focus(
          key: ValueKey(_keyFor(index)),
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: (_, event) => _onTileKey(index, event),
          child: DramaTile(
            drama: drama,
            rank: widget.rankOf?.call(drama),
            watched: widget.watchedOf?.call(drama) ?? false,
            focusNode: _nodeFor(index, drama),
            autofocus: widget.autofocus && index == 0,
            showScore: widget.showScore,
            exploreBlur: widget.exploreBlur,
            onTap: () => widget.onOpen(drama),
            onMore: widget.onMore == null ? null : () => widget.onMore!(drama),
            contextActions: widget.contextActionsOf?.call(drama) ?? const [],
            followed: widget.followedOf?.call(drama),
            onFollow: widget.onMore == null
                ? null
                : () => widget.onMore!(drama),
          ),
        );
        final played = widget.entered;
        if (played == null) return tile;
        return EnterOnce(
          key: ValueKey(_keyFor(index)),
          id: drama.id,
          played: played,
          index: index,
          child: tile,
        );
      },
    );
  }
}

class AutoLoadMore extends StatefulWidget {
  const AutoLoadMore({super.key, required this.feed, required this.child});
  final DramaFeed feed;
  final Widget child;

  @override
  State<AutoLoadMore> createState() => _AutoLoadMoreState();
}

class _AutoLoadMoreState extends State<AutoLoadMore> {
  BuildContext? _scrollable;

  @override
  void initState() {
    super.initState();
    widget.feed.addListener(_feedChanged);
  }

  @override
  void didUpdateWidget(covariant AutoLoadMore oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.feed == widget.feed) return;
    oldWidget.feed.removeListener(_feedChanged);
    widget.feed.addListener(_feedChanged);
  }

  @override
  void dispose() {
    widget.feed.removeListener(_feedChanged);
    super.dispose();
  }

  void _feedChanged() {
    if (!widget.feed.canLoadMore) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final scrollable = _scrollable;
      if (!mounted || scrollable == null || !scrollable.mounted) return;
      final state = scrollable.findAncestorStateOfType<ScrollableState>();
      if (state?.position case final position?
          when position.hasContentDimensions) {
        _check(position, 0, scrollable);
      }
    });
  }

  bool _check(ScrollMetrics metrics, int depth, BuildContext? context) {
    if (depth != 0 || metrics.axis != Axis.vertical) return false;
    _scrollable = context;
    final feed = widget.feed;
    if (metrics.extentAfter < 600 && feed.canLoadMore) {
      WidgetsBinding.instance.addPostFrameCallback((_) => feed.loadMore());
    }
    return false;
  }

  @override
  Widget build(BuildContext context) =>
      NotificationListener<ScrollMetricsNotification>(
        onNotification: (notification) => _check(
          notification.metrics,
          notification.depth,
          notification.context,
        ),
        child: NotificationListener<ScrollUpdateNotification>(
          onNotification: (notification) => _check(
            notification.metrics,
            notification.depth,
            notification.context,
          ),
          child: widget.child,
        ),
      );
}

/// 列表页脚：加载中转圈 / error 态错误文案+重试钮 / 到底提示。
/// TV 六键闭环：error 态重试钮由网格末行下键落焦
/// （[retryFocusNode] + DramaSliverGrid.onDownEdge 接线），
/// 重试钮上键经 [onRetryUp] 回网格末行，其余方向原地停；
/// error 异步消失（重试已启动/成功）时若焦点还在重试钮上，
/// 下一帧自动回网格，不悬空到路由 scope；换 feed/重试节点/
/// 形态导致重试钮消失且旧节点持焦时同样排一帧回程。
/// 用户已移走焦点或本页被盖/切走后 error 再消失，不抢焦
/// 回隐藏页。手机/PC 不接方向键，点击行为不变。
class FeedFooter extends StatefulWidget {
  const FeedFooter({
    super.key,
    required this.feed,
    this.retryFocusNode,
    this.onRetryUp,
  });
  final DramaFeed feed;

  /// 重试钮落点（TV/平板显式链）；不传走按钮自带节点。
  final FocusNode? retryFocusNode;

  /// 重试钮上键 / error 消失自救的回程（回网格末行）。
  final VoidCallback? onRetryUp;

  @override
  State<FeedFooter> createState() => _FeedFooterState();
}

class _FeedFooterState extends State<FeedFooter> {
  /// 重试钮曾持焦：error 消失通知到达时先记下，
  /// 下一帧确认焦点没被用户移走才回程，不抢焦。
  /// 重试钮失焦且 error 还在（用户主动移走/页面被盖/
  /// 切 tab）即清除守候：之后 error 在隐藏页异步消失
  /// 不再排自救抢焦；error 已消失导致的卸载失焦不清，
  /// 那正是要自救的情形。
  bool _retryWasFocused = false;
  bool _rescueQueued = false;

  /// 上一帧形态是否遥控（TV/平板）：切到手机/窗口形态时
  /// 重试钮改用自带节点、外层节点被摘，持焦则排自救。
  bool? _wasRemote;

  bool get _retryShown =>
      widget.feed.error.isNotEmpty && !widget.feed.loadingMore;

  bool _isRemote(FormFactor form) =>
      form == FormFactor.pad || AppScope.tvLayoutOf(context);

  @override
  void initState() {
    super.initState();
    widget.feed.addListener(_feedChanged);
    widget.retryFocusNode?.addListener(_retryFocusChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final remote = _isRemote(AppScope.formFactorOf(context));
    final wasRemote = _wasRemote;
    _wasRemote = remote;
    // 遥控 -> 非遥控：本帧 build 后重试钮不再挂外层节点，
    // 焦点会掉 scope；旧节点正持焦（或守候中）排一帧回程。
    if (wasRemote == true &&
        !remote &&
        ((widget.retryFocusNode?.hasFocus ?? false) || _retryWasFocused)) {
      _retryWasFocused = true;
      _queueRescue(force: true, from: widget.retryFocusNode);
    }
  }

  @override
  void didUpdateWidget(covariant FeedFooter oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldNode = oldWidget.retryFocusNode;
    final wasFocused = (oldNode?.hasFocus ?? false) || _retryWasFocused;
    if (oldWidget.feed != widget.feed) {
      oldWidget.feed.removeListener(_feedChanged);
      widget.feed.addListener(_feedChanged);
    }
    if (!identical(oldNode, widget.retryFocusNode)) {
      oldNode?.removeListener(_retryFocusChanged);
      widget.retryFocusNode?.addListener(_retryFocusChanged);
    }
    // 换 feed 后重试钮不再显示、或换/摘重试节点：旧节点
    // 持焦时焦点即将悬空，排一帧 onRetryUp 回网格，
    // 不等新 feed 的 error 变化（可能永远不来）。
    final nodeGone = !identical(oldNode, widget.retryFocusNode);
    if (wasFocused && (!_retryShown || nodeGone)) {
      _retryWasFocused = true;
      _queueRescue(force: true, from: oldNode);
    } else if (oldWidget.feed != widget.feed || nodeGone) {
      // 重试钮仍在且节点未换：守候以当前节点实际持焦为准。
      _retryWasFocused = widget.retryFocusNode?.hasFocus ?? false;
    }
  }

  @override
  void dispose() {
    widget.feed.removeListener(_feedChanged);
    widget.retryFocusNode?.removeListener(_retryFocusChanged);
    super.dispose();
  }

  void _retryFocusChanged() {
    final node = widget.retryFocusNode;
    if (node == null) return;
    if (node.hasFocus) {
      _retryWasFocused = true;
    } else if (_retryShown) {
      // error 还在却失焦：用户已移走或页面被盖/切走，
      // 清除守候，防 error 后来在隐藏页消失时抢焦。
      _retryWasFocused = false;
    }
  }

  void _feedChanged() {
    final node = widget.retryFocusNode;
    if (node != null && node.hasFocus) _retryWasFocused = true;
    if (_retryShown || !_retryWasFocused) return;
    _queueRescue(force: false, from: node);
  }

  /// 本页是否仍在前台可见：路由被盖（详情/弹窗）、
  /// 切 tab 后 ExcludeFocus/TickerMode 关闭、Offstage/
  /// Visibility 隐藏都算不可见，自救不得把焦点抢回隐藏页。
  bool _pageVisible() {
    if (ModalRoute.of(context)?.isCurrent == false) return false;
    var visible = true;
    context.visitAncestorElements((element) {
      final widget = element.widget;
      if ((widget is ExcludeFocus && widget.excluding) ||
          (widget is TickerMode && !widget.enabled) ||
          (widget is Offstage && widget.offstage) ||
          (widget is Visibility && !widget.visible)) {
        visible = false;
        return false;
      }
      return true;
    });
    return visible;
  }

  /// 排一帧回程自救。[force] 为重试钮/节点/形态已消失
  /// （error 还在也回程）；否则仅 error 消失时回程，
  /// error 又回来则继续守候。执行前复核页面可见与
  /// 焦点未被用户/其他页面接管，任一不满足即放弃清守候。
  void _queueRescue({required bool force, FocusNode? from}) {
    if (_rescueQueued || widget.onRetryUp == null) return;
    _rescueQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _rescueQueued = false;
      if (!mounted) return;
      if (!_pageVisible()) {
        _retryWasFocused = false;
        return;
      }
      if (!force && _retryShown) {
        // error 又回来了（重试再失败）：焦点若还在重试钮上
        // 继续守，不回程；已被移走则放弃。
        _retryWasFocused = widget.retryFocusNode?.hasFocus ?? false;
        return;
      }
      final primary = FocusManager.instance.primaryFocus;
      if (primary != null &&
          primary is! FocusScopeNode &&
          primary != from &&
          // 非 force 时焦点还停在重试节点（按钮已随 error
          // 消失卸载）正是自救对象；force 时新节点已被
          // 聚焦说明有人接管，不抢。
          (force || primary != widget.retryFocusNode)) {
        _retryWasFocused = false;
        return;
      }
      _retryWasFocused = false;
      widget.onRetryUp?.call();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  KeyEventResult _onRetryKey(KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final form = AppScope.formFactorOf(context);
    if (form != FormFactor.pad && !AppScope.tvLayoutOf(context)) {
      return KeyEventResult.ignored;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowUp:
        widget.onRetryUp?.call();
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowDown:
      case LogicalKeyboardKey.arrowLeft:
      case LogicalKeyboardKey.arrowRight:
        // 页脚只有重试钮一个落点，其余方向原地停，
        // 不几何遍历跳到空白/相邻区。
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  @override
  Widget build(BuildContext context) {
    final feed = widget.feed;
    final form = AppScope.formFactorOf(context);
    final remote = _isRemote(form);
    _wasRemote = remote;
    final theme = Theme.of(context);
    final caption = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    return SizedBox(
      height: 72,
      child: FadeSwitcher(
        // TV/平板重试钮共用外层节点：淡出保留旧子树会让同一
        // 节点在 error 快速翻转时双挂，遥控形态直接切换；
        // 手机/PC 不挂外层节点，保留原淡入淡出。
        duration: remote && widget.retryFocusNode != null
            ? Duration.zero
            : Motion.short,
        child: KeyedSubtree(
          key: ValueKey(
            feed.loadingMore
                ? 0
                : feed.error.isNotEmpty
                ? 1
                : feed.hasMore
                ? 2
                : 3,
          ),
          child: Center(
            child: feed.loadingMore
                ? SizedBox.square(
                    dimension: 24,
                    child: CircularProgressIndicator(
                      strokeWidth: 3,
                      color: glassDarkOf(context)
                          ? V3.textPrimary
                          : theme.colorScheme.onSurface,
                    ),
                  )
                : feed.error.isNotEmpty
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          feed.error,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: caption,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Focus(
                        canRequestFocus: false,
                        skipTraversal: true,
                        onKeyEvent: (_, event) => _onRetryKey(event),
                        child: FocusRing(
                          radius: 999,
                          child: PillButton(
                            label: tr('重试'),
                            style: PillStyle.secondary,
                            dense: true,
                            focusNode: remote ? widget.retryFocusNode : null,
                            onPressed: feed.hasMore
                                ? feed.loadMore
                                : () => feed.reload(force: true),
                          ),
                        ),
                      ),
                    ],
                  )
                : feed.hasMore
                ? null
                : Text(tr('已经到底了'), style: caption),
          ),
        ),
      ),
    );
  }
}

class DramaGridSkeleton extends StatefulWidget {
  const DramaGridSkeleton({super.key, required this.padding});
  final EdgeInsets padding;

  @override
  State<DramaGridSkeleton> createState() => _DramaGridSkeletonState();
}

class _DramaGridSkeletonState extends State<DramaGridSkeleton>
    with SingleTickerProviderStateMixin {
  late final _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );
  late final _opacity = Tween(
    begin: .45,
    end: 1.0,
  ).animate(CurvedAnimation(parent: _pulse, curve: Motion.standard));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.reduced(context)) {
      _pulse
        ..stop()
        ..value = 1;
    } else if (!_pulse.isAnimating) {
      _pulse.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    label: tr('正在加载'),
    child: ExcludeSemantics(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final padding = widget.padding;
          final width = constraints.maxWidth - padding.horizontal;
          final (columns, _, runSpacing) = _gridLayout(context, width);
          final extent = DramaTile.extentFor(
            context,
            dramaTileWidth(context, width),
          );
          final rows = constraints.hasBoundedHeight
              ? ((constraints.maxHeight - padding.vertical) /
                        (extent + runSpacing))
                    .ceil()
                    .clamp(1, 12)
              : 4;
          final fill = glassDarkOf(context)
              ? V3.glassCard
              : Theme.of(context).colorScheme.surfaceContainerHighest;
          return FadeTransition(
            opacity: _opacity,
            child: GridView.builder(
              primary: false,
              physics: const NeverScrollableScrollPhysics(),
              padding: padding,
              gridDelegate: dramaGridDelegate(context, width),
              itemCount: rows * columns,
              itemBuilder: (context, _) => _SkeletonTile(fill: fill),
            ),
          );
        },
      ),
    ),
  );
}

class _SkeletonTile extends StatelessWidget {
  const _SkeletonTile({required this.fill});
  final Color fill;

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    final title =
        scaler.scale(DramaTile.titleStyle(context).fontSize!) *
        V3.cardTitleLineHeight;
    final subtitle =
        scaler.scale(DramaTile.subtitleStyle(context).fontSize!) *
        V3.cardSubLineHeight;
    Widget bar(double height, double width) => Padding(
      padding: EdgeInsets.zero,
      child: SizedBox(
        height: height,
        child: FractionallySizedBox(
          alignment: Alignment.centerLeft,
          widthFactor: width,
          heightFactor: .7,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: fill,
              borderRadius: BorderRadius.circular(4),
            ),
          ),
        ),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AspectRatio(
          aspectRatio: 2 / 3,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: fill,
              borderRadius: BorderRadius.circular(V3.radiusPoster),
            ),
          ),
        ),
        const SizedBox(height: V3.coverCaptionGap),
        bar(title, .9),
        bar(title, .6),
        const SizedBox(height: V3.cardTitleSubGap),
        bar(subtitle, .4),
      ],
    );
  }
}
