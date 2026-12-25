import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../app_scope.dart';
import '../theme/motion.dart';
import '../v3/v3_tokens.dart';
import 'choice_panel.dart';
import 'focus_ring.dart';
import 'pill_button.dart';
import 'tab_swipe.dart';

class CategoryTabs<T> extends StatefulWidget {
  const CategoryTabs({
    super.key,
    required this.options,
    required this.selected,
    required this.onSelected,
    this.onShowAll,
    this.pager,
    this.v3 = false,
    this.selectedFocusNode,
    this.focusNodeOf,
    this.onDown,
    this.onUp,
    this.onLeftEdge,
  });
  final List<ChoiceOption<T>> options;
  final T selected;
  final PageController? pager;

  /// 胶囊分类：选中白底黑字，未选玻璃底（与首页一致）。
  final bool v3;
  final FocusNode? selectedFocusNode;

  /// 每胶囊的焦点节点（TV/平板显式左右链）；不传走几何遍历。
  final FocusNode Function(T value)? focusNodeOf;

  /// 胶囊下键 / 上键 / 首胶囊左键出口（进网格 / 回顶栏 / 回侧栏）。
  final VoidCallback? onDown;
  final VoidCallback? onUp;
  final VoidCallback? onLeftEdge;
  final ValueChanged<T> onSelected;
  final void Function(BuildContext anchor)? onShowAll;

  @override
  State<CategoryTabs<T>> createState() => _CategoryTabsState<T>();
}

class _CategoryTabsState<T> extends State<CategoryTabs<T>> {
  final _scroll = ScrollController();
  final _viewport = GlobalKey();
  final _keys = <T, GlobalKey>{};
  final _row = GlobalKey();
  final _showAllFocus = FocusNode(debugLabel: 'category-show-all');
  bool _overflows = false;
  Rect? _indicator;
  bool _sliding = false;

  @override
  void initState() {
    super.initState();
    // 直达深分类打开时选中胶囊可能在屏外，首帧滚入。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkOverflow();
      _reveal();
    });
  }

  @override
  void didUpdateWidget(covariant CategoryTabs<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 选中变化或分类异步加载（数量变化）后校正选中胶囊可见性。
    if (oldWidget.selected != widget.selected ||
        oldWidget.options.length != widget.options.length) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _checkOverflow();
        _reveal();
      });
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    _showAllFocus.dispose();
    super.dispose();
  }

  /// 胶囊先滚再落焦：下一胶囊未构建时先滚本行再落焦，
  /// 长按连发 immediate 不叠动画。
  void _focusTabNode(
    FocusNode node, {
    required bool forward,
    required bool repeat,
  }) {
    if (focusNodeAttached(node)) {
      revealFocus(node);
      return;
    }
    ensureFocus(
      node,
      scrollIntoView: () {
        if (!_scroll.hasClients) return;
        final position = _scroll.position;
        final target = (position.pixels + (forward ? 180 : -180)).clamp(
          position.minScrollExtent,
          position.maxScrollExtent,
        );
        if (repeat) {
          position.jumpTo(target);
        } else {
          position.animateTo(
            target,
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
          );
        }
      },
    );
  }

  /// TV/平板胶囊显式方向键：左右依次走相邻胶囊（右端续
  /// 全部分类钮），下进内容、上回顶栏、首个左回侧栏；
  /// 不靠几何遍历跳搜索框/侧栏/屏外页。
  KeyEventResult _onTabKey(int index, KeyEvent event) {
    if (event is KeyUpEvent || widget.focusNodeOf == null) {
      return KeyEventResult.ignored;
    }
    final form = AppScope.formFactorOf(context);
    // PC 全套照 TV：方向键段表同样生效（键盘模式）。
    if (form != FormFactor.pad && !AppScope.tvLayoutOf(context)) {
      return KeyEventResult.ignored;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowRight:
        if (index + 1 < widget.options.length) {
          _focusTabNode(
            widget.focusNodeOf!(widget.options[index + 1].value),
            forward: true,
            repeat: event is KeyRepeatEvent,
          );
        } else if (focusNodeAttached(_showAllFocus)) {
          revealFocus(_showAllFocus);
        }
      case LogicalKeyboardKey.arrowLeft:
        if (index > 0) {
          _focusTabNode(
            widget.focusNodeOf!(widget.options[index - 1].value),
            forward: false,
            repeat: event is KeyRepeatEvent,
          );
        } else {
          widget.onLeftEdge?.call();
        }
      case LogicalKeyboardKey.arrowDown:
        widget.onDown?.call();
      case LogicalKeyboardKey.arrowUp:
        widget.onUp?.call();
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  KeyEventResult _onShowAllKey(KeyEvent event) {
    if (event is KeyUpEvent || widget.focusNodeOf == null) {
      return KeyEventResult.ignored;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowLeft:
        if (widget.options.isNotEmpty) {
          final node = widget.focusNodeOf!(widget.options.last.value);
          if (focusNodeAttached(node)) revealFocus(node);
        }
      case LogicalKeyboardKey.arrowDown:
        widget.onDown?.call();
      case LogicalKeyboardKey.arrowUp:
        widget.onUp?.call();
      case LogicalKeyboardKey.arrowRight:
        break;
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  /// 选中胶囊滚入：只滚本行（不连带外层竖向列表，如 TV 分类行在
  /// 内容滚动区内），已完整可见时不动，点按可见胶囊不跳位。
  void _reveal() {
    if (!mounted || !_scroll.hasClients) return;
    final key = _keys[widget.selected];
    if (key == null) return;
    final viewportContext = _viewport.currentContext;
    if (viewportContext == null) return;
    final metrics = capsuleItemMetrics(viewportContext, key);
    if (metrics == null) return;
    final position = _scroll.position;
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
      _scroll.animateTo(
        target,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    }
  }

  void _measure(double inset) {
    if (!mounted) return;
    final tab = _keys[widget.selected]?.currentContext?.findRenderObject();
    final row = _row.currentContext?.findRenderObject();
    if (tab is! RenderBox || row is! RenderBox || !tab.attached) return;
    final origin = tab.localToGlobal(Offset.zero, ancestor: row);
    final rect = Rect.fromLTWH(
      origin.dx + inset,
      0,
      tab.size.width - inset * 2,
      0,
    );
    if (rect == _indicator) return;
    setState(() {
      _sliding = _indicator != null;
      _indicator = rect;
    });
  }

  bool _metricsChanged(ScrollMetricsNotification notification) {
    final overflows = notification.metrics.maxScrollExtent > 0;
    if (overflows != _overflows) setState(() => _overflows = overflows);
    return false;
  }

  /// 首帧/分类换批后主动校正溢出：ScrollMetricsNotification
  /// 不保证首帧就发，PC 上「更多」钮曾可能不出现。
  void _checkOverflow() {
    if (!mounted || !_scroll.hasClients) return;
    final overflows = _scroll.position.maxScrollExtent > 0;
    if (overflows != _overflows) setState(() => _overflows = overflows);
  }

  /// 行尾固定「更多」胶囊：点开全部分类网格，不用拖行找分类
  /// （314 江湖ᴿ PC 反馈）。文字明示，不用纯图标猜。
  Widget _moreButton(
    BuildContext anchor,
    void Function(BuildContext) onShowAll, {
    required bool television,
  }) {
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => _onShowAllKey(event),
      child: Tooltip(
        message: tr('全部分类'),
        child: FocusRing(
          radius: 999,
          child: GlassChip(
            label: tr('更多'),
            selected: false,
            television: television,
            focusNode: _showAllFocus,
            onTap: () => onShowAll(anchor),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.v3) return _v3Build(context);
    // 版式认 tvLayout：PC A 方案走 TV 胶囊尺寸/行高。
    final form = AppScope.tvLayoutOf(context)
        ? FormFactor.television
        : AppScope.formFactorOf(context);
    final colors = Theme.of(context).colorScheme;
    final (height, fontSize, padding, fade) = switch (form) {
      FormFactor.phone => (40.0, 14.0, 12.0, 32.0),
      FormFactor.pad || FormFactor.window => (40.0, 14.0, 14.0, 40.0),
      FormFactor.television => (42.0, 15.0, 16.0, 48.0),
    };
    _keys.removeWhere(
      (value, _) => !widget.options.any((option) => option.value == value),
    );
    final television = form == FormFactor.television;
    if (widget.pager == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _measure(padding));
    }
    final indicator = _indicator;
    final showAll = switch (widget.onShowAll) {
      final onShowAll? when _overflows => Padding(
        padding: EdgeInsets.only(right: television ? 10 : 0),
        child: Builder(
          builder: (anchor) =>
              _moreButton(anchor, onShowAll, television: television),
        ),
      ),
      _ => null,
    };
    return Container(
      height: height,
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: colors.outlineVariant)),
      ),
      child: Row(
        children: [
          if (television) ?showAll,
          Expanded(
            child: Stack(
              children: [
                NotificationListener<ScrollMetricsNotification>(
                  onNotification: _metricsChanged,
                  child: HorizontalWheelScroll(
                    controller: _scroll,
                    child: SingleChildScrollView(
                      key: _viewport,
                      controller: _scroll,
                      scrollDirection: Axis.horizontal,
                      padding: EdgeInsets.only(
                        left: form == FormFactor.phone ? 4 : 0,
                      ),
                      child: Stack(
                        key: _row,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (var i = 0; i < widget.options.length; i++)
                                KeyedSubtree(
                                  key: _keys.putIfAbsent(
                                    widget.options[i].value,
                                    GlobalKey.new,
                                  ),
                                  child: Focus(
                                    canRequestFocus: false,
                                    skipTraversal: true,
                                    onKeyEvent: (_, event) =>
                                        _onTabKey(i, event),
                                    child: _Tab(
                                      label: widget.options[i].label,
                                      selected:
                                          widget.options[i].value ==
                                          widget.selected,
                                      fontSize: fontSize,
                                      padding: padding,
                                      focusNode: widget.focusNodeOf?.call(
                                        widget.options[i].value,
                                      ),
                                      onTap: () => widget.onSelected(
                                        widget.options[i].value,
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          if (widget.pager case final pager?)
                            Positioned.fill(
                              child: IgnorePointer(
                                child: CustomPaint(
                                  painter: _PagerIndicator(
                                    pager: pager,
                                    row: _row,
                                    tabs: [
                                      for (final option in widget.options)
                                        _keys[option.value]!,
                                    ],
                                    selected: widget.options.indexWhere(
                                      (option) =>
                                          option.value == widget.selected,
                                    ),
                                    inset: padding,
                                    color: colors.onSurface,
                                  ),
                                ),
                              ),
                            )
                          else if (indicator != null)
                            AnimatedPositioned(
                              duration: _sliding
                                  ? Motion.of(context, Motion.medium)
                                  : Duration.zero,
                              curve: Motion.standard,
                              left: indicator.left,
                              width: indicator.width,
                              bottom: 0,
                              height: 3,
                              child: IgnorePointer(
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: colors.onSurface,
                                    borderRadius: const BorderRadius.vertical(
                                      top: Radius.circular(3),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (_overflows)
                  Positioned(
                    top: 0,
                    right: 0,
                    bottom: 0,
                    width: fade,
                    child: IgnorePointer(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            colors: [
                              colors.surface.withValues(alpha: 0),
                              colors.surface,
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (!television) ?showAll,
        ],
      ),
    );
  }

  Widget _v3Build(BuildContext context) {
    _keys.removeWhere(
      (value, _) => !widget.options.any((option) => option.value == value),
    );
    final television = AppScope.tvLayoutOf(context);
    // 与首页分类行同高同距，胶囊间距走令牌。
    return SizedBox(
      height: television ? V3.chipRowHeightTv : V3.chipRowHeight,
      child: Row(
        children: [
          Expanded(
            child: NotificationListener<ScrollMetricsNotification>(
              onNotification: _metricsChanged,
              child: HorizontalWheelScroll(
                controller: _scroll,
                child: SingleChildScrollView(
                  key: _viewport,
                  controller: _scroll,
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      for (var i = 0; i < widget.options.length; i++)
                        Padding(
                          padding: EdgeInsets.only(
                            right: television ? V3.chipGapTv : V3.chipGap,
                          ),
                          child: KeyedSubtree(
                            key: _keys.putIfAbsent(
                              widget.options[i].value,
                              GlobalKey.new,
                            ),
                            child: Focus(
                              canRequestFocus: false,
                              skipTraversal: true,
                              onKeyEvent: (_, event) => _onTabKey(i, event),
                              child: FocusRing(
                                radius: 999,
                                child: GlassChip(
                                  focusNode:
                                      widget.focusNodeOf?.call(
                                        widget.options[i].value,
                                      ) ??
                                      (widget.options[i].value ==
                                              widget.selected
                                          ? widget.selectedFocusNode
                                          : null),
                                  label: widget.options[i].label,
                                  television: television,
                                  selected:
                                      widget.options[i].value ==
                                      widget.selected,
                                  onTap: () => widget.onSelected(
                                    widget.options[i].value,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          // 分类行放得下时不放「全部分类」钮，避免与已可见的胶囊重复；
          // 横滑溢出时才出现（与经典模式一致）。
          if (_overflows)
            if (widget.onShowAll case final onShowAll?)
              Padding(
                padding: const EdgeInsets.only(left: 4),
                child: Builder(
                  builder: (anchor) =>
                      _moreButton(anchor, onShowAll, television: television),
                ),
              ),
        ],
      ),
    );
  }
}

class _Tab extends StatelessWidget {
  const _Tab({
    required this.label,
    required this.selected,
    required this.fontSize,
    required this.padding,
    required this.onTap,
    this.focusNode,
  });
  final String label;
  final bool selected;
  final double fontSize;
  final double padding;
  final VoidCallback onTap;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      selected: selected,
      child: FocusRing(
        radius: 8,
        offset: 2,
        child: InkWell(
          focusNode: focusNode,
          onTap: onTap,
          focusColor: Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: padding),
            child: Center(
              child: TweenAnimationBuilder<Color?>(
                tween: ColorTween(
                  end: selected ? colors.onSurface : colors.onSurfaceVariant,
                ),
                duration: Motion.of(context, Motion.medium),
                curve: Motion.standard,
                builder: (context, color, _) => Text(
                  label,
                  style: TextStyle(
                    fontSize: fontSize,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w600,
                    color: color,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PagerIndicator extends CustomPainter {
  _PagerIndicator({
    required this.pager,
    required this.row,
    required this.tabs,
    required this.selected,
    required this.inset,
    required this.color,
  }) : super(repaint: pager);
  final PageController pager;
  final GlobalKey row;
  final List<GlobalKey> tabs;
  final int selected;
  final double inset;
  final Color color;

  Rect? _rect(int index) {
    if (index < 0 || index >= tabs.length) return null;
    final tab = tabs[index].currentContext?.findRenderObject();
    final parent = row.currentContext?.findRenderObject();
    if (tab is! RenderBox || parent is! RenderBox || !tab.hasSize) return null;
    final origin = tab.localToGlobal(Offset.zero, ancestor: parent);
    return Rect.fromLTWH(origin.dx + inset, 0, tab.size.width - inset * 2, 0);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final page =
        pager.hasClients &&
            pager.positions.length == 1 &&
            pager.position.hasContentDimensions
        ? pager.page ?? selected.toDouble()
        : selected.toDouble();
    final low = page.floor();
    final from = _rect(low);
    final to = _rect(low + 1) ?? from;
    if (from == null || to == null) return;
    final rect = Rect.lerp(from, to, page - low)!;
    canvas.drawRRect(
      RRect.fromRectAndCorners(
        Rect.fromLTWH(rect.left, size.height - 3, rect.width, 3),
        topLeft: const Radius.circular(3),
        topRight: const Radius.circular(3),
      ),
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(_PagerIndicator oldDelegate) =>
      oldDelegate.pager != pager ||
      oldDelegate.selected != selected ||
      oldDelegate.inset != inset ||
      oldDelegate.color != color ||
      oldDelegate.tabs.length != tabs.length;
}
