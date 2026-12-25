import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// 横向滑切 tab 的目标预览：[label] 是拖拽中/切换后反馈胶囊的文案，
/// [canSwitch] 为假表示已到首/末 tab（只给边界反馈，不切换）。
class TabSwipePreview {
  const TabSwipePreview(this.label, {this.canSwitch = true});
  final String label;
  final bool canSwitch;
}

/// 左边缘系统返回手势区：从这里起手的横向拖拽不触发滑切，
/// 避免与 Android 全面屏返回/ iOS 边缘返回打架。
const tabSwipeEdgeGuard = 24.0;

/// 横向拖拽累计位移达到此值才切换（约一指宽，小幅误碰不切）。
const tabSwipeThreshold = 64.0;

/// 快速横甩的最小位移与速度：甩得快时不用拖满阈值。
const tabSwipeFlingDistance = 28.0;
const tabSwipeFlingVelocity = 550.0;

/// 起手位置是否落在左边缘守卫区。
bool tabSwipeEdgeGuarded(double startX) => startX <= tabSwipeEdgeGuard;

/// 横向 PageView 的左边缘守卫：从屏幕左边缘 [tabSwipeEdgeGuard]
/// 内起手的横向拖拽不翻页，让给 Android 全面屏返回 / iOS
/// 边缘返回，不与系统手势打架；边缘外起手照常滑切。
/// 只抢横向占主导的拖拽（位移 6dp 即认领，先于 PageView
/// 拖拽识别器的 touch slop），竖向滚动与点按不吞；
/// 只认触摸/触控笔，PC 鼠标拖拽、TV 遥控不受影响。
class PageViewEdgeGuard extends StatelessWidget {
  const PageViewEdgeGuard({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => RawGestureDetector(
    behavior: HitTestBehavior.translucent,
    gestures: {
      _EdgeGuardRecognizer:
          GestureRecognizerFactoryWithHandlers<_EdgeGuardRecognizer>(
            _EdgeGuardRecognizer.new,
            (_) {},
          ),
    },
    child: child,
  );
}

class _EdgeGuardRecognizer extends OneSequenceGestureRecognizer {
  int? _pointer;
  Offset? _down;
  bool _won = false;

  @override
  void addPointer(PointerDownEvent event) {
    // 非边缘起手不进竞技场，PageView 照常翻页；已有
    // 在追指针时第二指不抢，守卫只认第一指的起手点。
    if (_pointer != null ||
        !tabSwipeEdgeGuarded(event.position.dx) ||
        (event.kind != PointerDeviceKind.touch &&
            event.kind != PointerDeviceKind.stylus &&
            event.kind != PointerDeviceKind.invertedStylus)) {
      return;
    }
    _pointer = event.pointer;
    _down = event.position;
    _won = false;
    startTrackingPointer(event.pointer, event.transform);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event.pointer != _pointer) return;
    if (event is PointerMoveEvent && !_won) {
      final delta = event.position - _down!;
      if (delta.dx.abs() > 6 && delta.dx.abs() > delta.dy.abs()) {
        // 横向占主导：抢先认领，PageView 拖拽被拒不翻页。
        _won = true;
        resolve(GestureDisposition.accepted);
      } else if (delta.dy.abs() > 6 && delta.dy.abs() >= delta.dx.abs()) {
        // 纵向占主导：主动退出，竖向滚动照常。
        resolve(GestureDisposition.rejected);
        stopTrackingPointer(event.pointer);
      }
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      if (!_won) resolve(GestureDisposition.rejected);
      stopTrackingPointer(event.pointer);
    }
  }

  @override
  void didStopTrackingLastPointer(int pointer) {
    _pointer = null;
    _down = null;
    _won = false;
  }

  @override
  String get debugDescription => 'pageViewEdgeGuard';
}

/// 一次横向拖拽结束时应切换的方向：左滑（dx<0）进下一个 tab（+1），
/// 右滑（dx>0）回上一个（-1）；未达阈值/斜向拖拽返回 0。
/// 纵向位移占主导时不切，上下滚/上下刷视频不被横向手势吞掉。
int tabSwipeDelta({
  required double dx,
  required double dy,
  required double velocityX,
}) {
  if (dx.abs() <= dy.abs()) return 0;
  final fling =
      dx.abs() >= tabSwipeFlingDistance &&
      velocityX.abs() >= tabSwipeFlingVelocity &&
      velocityX.sign == dx.sign;
  if (dx.abs() < tabSwipeThreshold && !fling) return 0;
  return dx < 0 ? 1 : -1;
}

/// 给竖向滚动/竖向 PageView 内容套一层横向阈值滑切：
/// 不嵌套横向 PageView，靠手势竞技场按方向分流——横向占主导才归它，
/// 纵向滚动、点按、内部横向滚动行（胶囊行）都照常工作。
/// 只认触摸/触控笔：鼠标拖拽（PC）、遥控按键（TV）不触发，焦点不受影响。
/// 拖拽中顶部浮出目标 tab 胶囊（进度随位移），切换后停留片刻并震动一下，
/// 切换结果明确可见，不靠猜。
class HorizontalTabSwipe extends StatefulWidget {
  const HorizontalTabSwipe({
    super.key,
    required this.child,
    required this.onSwipe,
    required this.preview,
    this.enabled = true,
    this.feedbackTop = 12,
  });
  final Widget child;

  /// 达到阈值且可切换时回调，delta 为 +1（下一个）/ -1（上一个）。
  final ValueChanged<int> onSwipe;

  /// 某方向的目标预览；返回 null 表示该方向不给反馈也不切换。
  final TabSwipePreview? Function(int delta) preview;
  final bool enabled;

  /// 反馈胶囊距本组件顶部的距离（刷一刷避开顶栏胶囊行）。
  final double feedbackTop;

  @override
  State<HorizontalTabSwipe> createState() => _HorizontalTabSwipeState();
}

class _HorizontalTabSwipeState extends State<HorizontalTabSwipe> {
  Offset? _downGlobal;
  PointerDeviceKind? _kind;
  // 默认忽略，只有本次 _dragStart 校验通过才放行 update/end；
  // 结束/取消/切换 enabled 都回到忽略，残留回调不误切。
  bool _ignored = true;
  // 已接受的拖拽被系统取消时，框架走 onEnd 而非 onCancel
  // （didStopTrackingLastPointer accepted 分支），靠内层
  // Listener 先收到 PointerCancel 打标记，_dragEnd 据此
  // 不切换——系统打断的手势不能误切 tab。
  bool _cancelled = false;
  double _dx = 0;
  double _dy = 0;
  Timer? _feedbackTimer;
  String? _feedbackLabel;
  bool _feedbackCanSwitch = true;
  int _feedbackDelta = 1;

  bool get _dragging => _dx.abs() > 8;

  @override
  void didUpdateWidget(covariant HorizontalTabSwipe oldWidget) {
    super.didUpdateWidget(oldWidget);
    // enabled 切换即作废在途手势的起手信息：禁用期间回调
    // 被置空，结束/取消可能根本不送达，_downGlobal/_kind
    // 若残留，下一次 start 会拿上一次的起手点判边缘守卫
    // （边缘起手被误放行或非边缘被误拦）。切换后新起手
    // 必须重新经 _dragDown 捕获，捕获不到就按忽略处理。
    if (oldWidget.enabled != widget.enabled) {
      _downGlobal = null;
      _kind = null;
      _ignored = true;
    }
    // 拖拽中途被禁用（进详情/进编辑/搜索聚焦）时清掉残留反馈。
    if (oldWidget.enabled && !widget.enabled) {
      _feedbackTimer?.cancel();
      _feedbackLabel = null;
      _dx = 0;
      _dy = 0;
    }
  }

  @override
  void dispose() {
    _feedbackTimer?.cancel();
    super.dispose();
  }

  // 起手点经拖拽识别器的 DragDown 捕获，不能靠外层 Listener：
  // 子组件不命中时（空白区/ColoredBox）GestureDetector 的
  // translucent 命中不回传 hitTarget，deferToChild 的 Listener
  // 根本不在命中路径上，起手点丢失、整次滑切被误判忽略。
  void _dragDown(DragDownDetails details) {
    // 新起手覆盖旧起手点；kind 在 start 时以本次为准。
    // 不在这里放行 _ignored：放行只发生在 start 校验后，
    // 免得第二指 down 把正在进行的边缘手势误放行。
    _downGlobal = details.globalPosition;
    _kind = null;
    _cancelled = false;
  }

  void _dragStart(DragStartDetails details) {
    _kind = details.kind;
    _feedbackTimer?.cancel();
    _dx = 0;
    _dy = 0;
    // 起手点一次性消费：读完即清，本次手势无论以结束、
    // 取消还是中途禁用收场，都不会把起手点留给下一次
    // start 误判边缘守卫。没有本次 down（禁用期间按下、
    // 启用后才移动）时 down 为空，按忽略处理。
    final down = _downGlobal;
    _downGlobal = null;
    _ignored =
        down == null ||
        tabSwipeEdgeGuarded(down.dx) ||
        (_kind != PointerDeviceKind.touch &&
            _kind != PointerDeviceKind.stylus &&
            _kind != PointerDeviceKind.invertedStylus);
  }

  void _dragUpdate(DragUpdateDetails details) {
    if (_ignored) return;
    setState(() {
      _dx += details.delta.dx;
      _dy += details.delta.dy;
    });
  }

  void _dragEnd(DragEndDetails details) {
    if (_ignored || _cancelled) {
      _resetDrag();
      return;
    }
    final delta = tabSwipeDelta(
      dx: _dx,
      dy: _dy,
      velocityX: details.velocity.pixelsPerSecond.dx,
    );
    final preview = delta == 0 ? null : widget.preview(delta);
    _resetDrag();
    if (delta == 0 || preview == null) return;
    setState(() {
      _feedbackLabel = preview.label;
      _feedbackCanSwitch = preview.canSwitch;
      _feedbackDelta = delta;
    });
    _feedbackTimer?.cancel();
    _feedbackTimer = Timer(const Duration(milliseconds: 750), () {
      if (mounted) setState(() => _feedbackLabel = null);
    });
    if (preview.canSwitch) {
      unawaited(HapticFeedback.selectionClick());
      widget.onSwipe(delta);
    }
  }

  void _resetDrag() {
    // 结束/取消统一清零：起手点、指针类型不跨手势残留，
    // 回到默认忽略，下一次起手只认自己的 _dragDown+start。
    _downGlobal = null;
    _kind = null;
    _ignored = true;
    _cancelled = false;
    if (_dx == 0 && _dy == 0) return;
    setState(() {
      _dx = 0;
      _dy = 0;
    });
  }

  @override
  Widget build(BuildContext context) {
    final delta = _dx < 0 ? 1 : -1;
    final dragPreview = _dragging ? widget.preview(delta) : null;
    final label = dragPreview?.label ?? _feedbackLabel;
    final canSwitch = dragPreview?.canSwitch ?? _feedbackCanSwitch;
    final shownDelta = dragPreview != null ? delta : _feedbackDelta;
    final progress = (_dx.abs() / tabSwipeThreshold).clamp(0.0, 1.0);
    final colors = Theme.of(context).colorScheme;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragDown: widget.enabled ? _dragDown : null,
      onHorizontalDragStart: widget.enabled ? _dragStart : null,
      onHorizontalDragUpdate: widget.enabled ? _dragUpdate : null,
      onHorizontalDragEnd: widget.enabled ? _dragEnd : null,
      onHorizontalDragCancel: widget.enabled ? _resetDrag : null,
      // Listener 在 GestureDetector 内层，PointerCancel 先于
      // 识别器的 onEnd 到达（命中路径由深到浅派发）。
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerCancel: (_) => _cancelled = true,
        child: Stack(
          fit: StackFit.expand,
          children: [
            widget.child,
            if (label != null)
              Positioned(
                top: widget.feedbackTop,
                left: 0,
                right: 0,
                child: IgnorePointer(
                  child: Center(
                    child: Semantics(
                      liveRegion: true,
                      label: label,
                      child: ExcludeSemantics(
                        child: AnimatedOpacity(
                          key: const ValueKey('tab-swipe-feedback'),
                          opacity: dragPreview != null
                              ? 0.45 + 0.55 * progress
                              : 1,
                          duration: const Duration(milliseconds: 120),
                          child: Transform.scale(
                            scale: dragPreview != null
                                ? 0.92 + 0.08 * progress
                                : 1,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 7,
                              ),
                              decoration: BoxDecoration(
                                color: colors.inverseSurface.withValues(
                                  alpha: canSwitch ? 0.88 : 0.62,
                                ),
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    shownDelta > 0
                                        ? Icons.chevron_left_rounded
                                        : Icons.chevron_right_rounded,
                                    size: 16,
                                    color: colors.onInverseSurface,
                                  ),
                                  const SizedBox(width: 2),
                                  Text(
                                    label,
                                    style: TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w700,
                                      color: colors.onInverseSurface,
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
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// PC 滚轮横滚：鼠标悬停横向行时竖向滚轮转横向滚动
/// （分类/榜单胶囊行不用拖也不用 Shift）。行已到该方向
/// 边界时不认领事件，放行给外层竖向页面继续滚，不困住滚轮。
class HorizontalWheelScroll extends StatelessWidget {
  const HorizontalWheelScroll({
    super.key,
    required this.controller,
    required this.child,
  });
  final ScrollController controller;
  final Widget child;

  void _onSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || event.scrollDelta.dy == 0) return;
    if (!controller.hasClients) return;
    final position = controller.position;
    if (position.maxScrollExtent <= position.minScrollExtent) return;
    final delta = event.scrollDelta.dy;
    final atStart = position.pixels <= position.minScrollExtent;
    final atEnd = position.pixels >= position.maxScrollExtent;
    if ((delta < 0 && atStart) || (delta > 0 && atEnd)) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (event) {
      if (controller.hasClients) {
        controller.position.pointerScroll(delta);
      }
    });
  }

  @override
  Widget build(BuildContext context) =>
      Listener(onPointerSignal: _onSignal, child: child);
}

/// 横向胶囊行：选中胶囊不在完整可见范围时自动滚入（居中），
/// 已完整可见时不动，点按可见胶囊不跳位。只滚本行，
/// 不像 Scrollable.ensureVisible 那样连带滚动外层竖向列表。
/// 首帧（直达深分类）、选中变化、胶囊数量变化（异步加载）都会校正。
class CapsuleScrollRow extends StatefulWidget {
  const CapsuleScrollRow({
    super.key,
    required this.children,
    required this.selectedIndex,
    this.padding = EdgeInsets.zero,
    this.spacing = 0,
    this.revealToken,
  });
  final List<Widget> children;

  /// 选中胶囊下标；-1 表示无选中（如筛选未选、已看完过滤中）。
  final int selectedIndex;
  final EdgeInsets padding;
  final double spacing;

  /// 胶囊内容换批标记（如切组/切源后标签集变化）：选中下标
  /// 与数量都没变但胶囊宽度变了、选中可能被挤出可见区时，
  /// 标记变化也触发滚入校正。已完整可见时仍不动。
  final Object? revealToken;

  @override
  State<CapsuleScrollRow> createState() => _CapsuleScrollRowState();
}

class _CapsuleScrollRowState extends State<CapsuleScrollRow> {
  final _scroll = ScrollController();
  final _viewport = GlobalKey();
  var _keys = <GlobalKey>[];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
  }

  @override
  void didUpdateWidget(covariant CapsuleScrollRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectedIndex != widget.selectedIndex ||
        oldWidget.children.length != widget.children.length ||
        oldWidget.revealToken != widget.revealToken) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _reveal() {
    if (!mounted || !_scroll.hasClients) return;
    final index = widget.selectedIndex;
    if (index < 0 || index >= _keys.length) return;
    final position = _scroll.position;
    final viewportContext = _viewport.currentContext;
    if (viewportContext == null) return;
    final metrics = capsuleItemMetrics(viewportContext, _keys[index]);
    if (metrics == null) return;
    final target = capsuleRevealOffset(
      pixels: position.pixels,
      minExtent: position.minScrollExtent,
      maxExtent: position.maxScrollExtent,
      viewportWidth: position.viewportDimension,
      itemLeftInViewport: metrics.left,
      itemWidth: metrics.width,
    );
    if (target == null) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _scroll.jumpTo(target);
    } else {
      unawaited(
        _scroll.animateTo(
          target,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_keys.length != widget.children.length) {
      _keys = [for (final _ in widget.children) GlobalKey()];
    }
    return HorizontalWheelScroll(
      controller: _scroll,
      child: SingleChildScrollView(
        key: _viewport,
        controller: _scroll,
        scrollDirection: Axis.horizontal,
        padding: widget.padding,
        child: Row(
          spacing: widget.spacing,
          children: [
            for (final (index, child) in widget.children.indexed)
              KeyedSubtree(key: _keys[index], child: child),
          ],
        ),
      ),
    );
  }
}

/// 胶囊行选中项滚入的位移计算（供 CategoryTabs 等自有滚动控制器复用）：
/// 返回应滚动到的 offset；选中项已完整可见时返回 null（不动）。
double? capsuleRevealOffset({
  required double pixels,
  required double minExtent,
  required double maxExtent,
  required double viewportWidth,
  required double itemLeftInViewport,
  required double itemWidth,
}) {
  if (itemLeftInViewport >= 0 &&
      itemLeftInViewport + itemWidth <= viewportWidth) {
    return null;
  }
  final target = (pixels + itemLeftInViewport - (viewportWidth - itemWidth) / 2)
      .clamp(minExtent, maxExtent);
  return (target - pixels).abs() < 1 ? null : target;
}

/// 取 [item] 相对 [viewport] 的左偏移与宽度，供滚入计算；不可测返回 null。
({double left, double width})? capsuleItemMetrics(
  BuildContext viewportContext,
  GlobalKey itemKey,
) {
  final viewport = viewportContext.findRenderObject();
  final item = itemKey.currentContext?.findRenderObject();
  if (viewport is! RenderBox || item is! RenderBox || !item.hasSize) {
    return null;
  }
  return (
    left:
        item.localToGlobal(Offset.zero).dx -
        viewport.localToGlobal(Offset.zero).dx,
    width: math.max(item.size.width, 0),
  );
}
