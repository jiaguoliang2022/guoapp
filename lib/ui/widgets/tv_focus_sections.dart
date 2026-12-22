import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'focus_ring.dart';

/// TV 显式焦点分区（糖葫芦段表口径自写）：方向键只走分区表，
/// 不再几何最近邻猜落点。两种表：
/// - [tvSectionKey]：按当前布局把页内可聚焦控件分行成表
///   （行内左右逐格、上下落相邻行最近列），动态列表/设置
///   详情/模块详情这类节点由子控件自带的页面用；
/// - [tvNodeTableKey]：调用方显式登记节点段表（固定
///   瓷砖矩阵这类版式用），列按比例映射。
/// 边缘口径统一：左边缘可交外层（回侧栏）或停住，上边缘可
/// 交外层（回顶栏），右/下边缘停住不乱跳；懒列表最后一行
/// 下键先滚再找（交回 remotePageKey 的滚动重试），不吞键。
/// 输入框光标移动、滑杆左右调值不拦截。

typedef _Item = ({FocusNode node, Rect rect, bool selected});

/// 上下往返列记忆（302 F 历史头行↔网格）：竖移时记住
/// 期望列中心，落短行/宽窄头行后反向竖移回原列，不被
/// 中间落点的中心带偏。段表内横移更新期望列；页面自有
/// 横移链（如历史网格 _gridKey）落格后调 [forget]，
/// 下一次竖移按新格中心重新记。只传给需要的页面，
/// 不传的页面行为不变。
class TvColumnMemory {
  double? _centerX;
  void forget() => _centerX = null;

  /// 页面显式落焦（如首行海报上键落搜索框）绕开段表竖移时，
  /// 把出发格中心记为期望列，头行下键仍回原列。
  void remember(double centerX) => _centerX = centerX;
}

List<_Item> _collect(BuildContext pageContext) {
  final scope = FocusScope.of(pageContext);
  final items = <_Item>[];
  for (final node in scope.traversalDescendants) {
    if (node is FocusScopeNode || !node.canRequestFocus || node.skipTraversal) {
      continue;
    }
    final context = node.context;
    if (context == null || !context.mounted) continue;
    // 只认本页子树：壳层侧栏/相邻 tab 的节点不进本页分区表。
    var inside = false;
    var hidden = false;
    var selected = false;
    context.visitAncestorElements((element) {
      if (element == pageContext) inside = true;
      final widget = element.widget;
      // 页签/chip 选中项：上下进该行落选中项，不按列猜
      // （宽搜索框上键不该落到别的页签误切签）。
      if (widget is Semantics && widget.properties.selected == true) {
        selected = true;
      }
      if ((widget is ExcludeFocus && widget.excluding) ||
          (widget is Offstage && widget.offstage) ||
          (widget is Visibility && !widget.visible)) {
        hidden = true;
      }
      return element != pageContext;
    });
    if (!inside || hidden) continue;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) continue;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) continue;
    if (box.size.isEmpty) continue;
    final rect = box.localToGlobal(Offset.zero) & box.size;
    final view = View.of(context);
    final viewport = Offset.zero & (view.physicalSize / view.devicePixelRatio);
    // 包住整屏的容器不进表；懒列表缓存区（屏外一截）进表，
    // 下键落过去 revealFocus 会滚入。放宽量盖住一两行缓存，
    // 相邻 tab 页靠 ExcludeFocus/子树过滤，不靠这里。
    if (rect.width > viewport.width * .9 &&
        rect.height > viewport.height * .9) {
      continue;
    }
    if (!rect.overlaps(viewport.inflate(720))) continue;
    items.add((node: node, rect: rect, selected: selected));
  }
  return items;
}

/// 分行：纵向投影重叠超过 4px 的算同一行（海报卡/瓷砖同行
/// top 齐平；行内小钮与整行卡重叠同行，行内按 left 排序）。
List<List<_Item>> _rows(List<_Item> items) {
  final sorted = [...items]
    ..sort((a, b) {
      final byTop = a.rect.top.compareTo(b.rect.top);
      return byTop != 0 ? byTop : a.rect.left.compareTo(b.rect.left);
    });
  final rows = <List<_Item>>[];
  var rowTop = 0.0;
  var rowBottom = 0.0;
  for (final item in sorted) {
    if (rows.isEmpty ||
        item.rect.top >= rowBottom - 4 ||
        item.rect.bottom <= rowTop + 4) {
      rows.add([item]);
      rowTop = item.rect.top;
      rowBottom = item.rect.bottom;
    } else {
      rows.last.add(item);
      rowTop = math.min(rowTop, item.rect.top);
      rowBottom = math.max(rowBottom, item.rect.bottom);
    }
  }
  for (final row in rows) {
    row.sort((a, b) => a.rect.left.compareTo(b.rect.left));
  }
  return rows;
}

bool _isSlider(FocusNode node) =>
    node.context?.findAncestorWidgetOfExactType<Slider>() != null;

void _land(FocusNode target, FocusNode current) {
  revealFocus(
    target,
    fallback: () {
      if (focusNodeAttached(current)) focusSync(current);
    },
  );
}

/// 行分区导航。当前焦点不在表内（弹窗/未知子控件）返回
/// ignored，调用方回落 remotePageKey 几何兜底，不困死。
/// [wrapRightFromRow] 起的行右边缘绕到下一行首格（网格逐格
/// 顺序走）；[wrapLeftFromRow] 起的行左边缘绕回上一行末格。
KeyEventResult tvSectionKey(
  BuildContext pageContext,
  KeyEvent event, {
  VoidCallback? onUpEdge,
  VoidCallback? onLeftEdge,
  bool leftEdgeIgnored = false,
  int wrapRightFromRow = 1 << 30,
  int wrapLeftFromRow = 1 << 30,
  bool selectedPriority = true,
  TvColumnMemory? columnMemory,
}) => _tvSectionKey(
  pageContext,
  event,
  onUpEdge: onUpEdge,
  onLeftEdge: onLeftEdge,
  leftEdgeIgnored: leftEdgeIgnored,
  wrapRightFromRow: wrapRightFromRow,
  wrapLeftFromRow: wrapLeftFromRow,
  selectedPriority: selectedPriority,
  columnMemory: columnMemory,
).$1;

/// 段表 + 几何兜底整链：段表未接（焦点不在表内）才回落
/// remotePageKey；左边缘 [leftEdgeIgnored] 命中时绝不回落
/// 几何最近邻（会斜跳到其它行），直接交外层：壳层根路由
/// 页 ignored 冒泡回侧栏，push 页 handled 停住（侧栏在
/// 下层路由够不到，ignored 会被默认遍历几何斜跳）。
KeyEventResult tvSectionPageKey(
  BuildContext pageContext,
  KeyEvent event, {
  VoidCallback? onUpEdge,
  VoidCallback? onLeftEdge,
  bool leftEdgeIgnored = false,
  int wrapRightFromRow = 1 << 30,
  int wrapLeftFromRow = 1 << 30,
  bool selectedPriority = true,
  TvColumnMemory? columnMemory,
}) {
  final (result, leftEdge) = _tvSectionKey(
    pageContext,
    event,
    onUpEdge: onUpEdge,
    onLeftEdge: onLeftEdge,
    leftEdgeIgnored: leftEdgeIgnored,
    wrapRightFromRow: wrapRightFromRow,
    wrapLeftFromRow: wrapLeftFromRow,
    selectedPriority: selectedPriority,
    columnMemory: columnMemory,
  );
  if (result != KeyEventResult.ignored) return result;
  if (leftEdge) return _leftEdgeResult(pageContext);
  return remotePageKey(
    pageContext,
    event,
    onUpEdge: onUpEdge,
    onLeftEdge: onLeftEdge,
  );
}

KeyEventResult _leftEdgeResult(BuildContext context) =>
    ModalRoute.of(context)?.isFirst == false
    ? KeyEventResult.handled
    : KeyEventResult.ignored;

/// [selectedPriority]：上下进相邻行时落该行唯一 selected
/// 项（页签/胶囊行当前值）；同行多个 selected（音乐双
/// 胶囊组）不优先、按列落。下载选集这类已勾选=selected
/// 的网格传 false，恒同列落点不被勾选格劫持。
(KeyEventResult, bool) _tvSectionKey(
  BuildContext pageContext,
  KeyEvent event, {
  VoidCallback? onUpEdge,
  VoidCallback? onLeftEdge,
  bool leftEdgeIgnored = false,
  int wrapRightFromRow = 1 << 30,
  int wrapLeftFromRow = 1 << 30,
  bool selectedPriority = true,
  TvColumnMemory? columnMemory,
}) {
  if (event is KeyUpEvent) return (KeyEventResult.ignored, false);
  final key = event.logicalKey;
  if (key != LogicalKeyboardKey.arrowUp &&
      key != LogicalKeyboardKey.arrowDown &&
      key != LogicalKeyboardKey.arrowLeft &&
      key != LogicalKeyboardKey.arrowRight) {
    return (KeyEventResult.ignored, false);
  }
  if (pageRouteCovered(pageContext) || textFieldKeepsKey(key)) {
    return (KeyEventResult.ignored, false);
  }
  final rows = _rows(_collect(pageContext));
  var current = intendedFocusNode() ?? FocusManager.instance.primaryFocus;
  (int, int)? at;
  for (var r = 0; r < rows.length && at == null; r++) {
    for (var c = 0; c < rows[r].length; c++) {
      if (rows[r][c].node == current) at = (r, c);
    }
  }
  if (at == null) {
    // 意图节点不在表内但真实焦点在：认真实焦点，不被陈旧意图劫持。
    final primary = FocusManager.instance.primaryFocus;
    if (primary != null && primary != current) {
      current = primary;
      for (var r = 0; r < rows.length && at == null; r++) {
        for (var c = 0; c < rows[r].length; c++) {
          if (rows[r][c].node == current) at = (r, c);
        }
      }
    }
  }
  if (at == null || current == null) {
    return (KeyEventResult.ignored, false);
  }
  final (row, col) = at;
  final here = rows[row][col];
  switch (key) {
    case LogicalKeyboardKey.arrowLeft:
      if (_isSlider(current)) return (KeyEventResult.ignored, false);
      if (col > 0) {
        columnMemory?._centerX = rows[row][col - 1].rect.center.dx;
        _land(rows[row][col - 1].node, current);
      } else if (row >= wrapLeftFromRow && row > 0) {
        columnMemory?._centerX = rows[row - 1].last.rect.center.dx;
        _land(rows[row - 1].last.node, current);
      } else if (onLeftEdge != null) {
        onLeftEdge();
      } else if (leftEdgeIgnored) {
        return (KeyEventResult.ignored, true);
      }
      return (KeyEventResult.handled, false);
    case LogicalKeyboardKey.arrowRight:
      if (_isSlider(current)) return (KeyEventResult.ignored, false);
      if (col < rows[row].length - 1) {
        columnMemory?._centerX = rows[row][col + 1].rect.center.dx;
        _land(rows[row][col + 1].node, current);
      } else if (row >= wrapRightFromRow && row < rows.length - 1) {
        columnMemory?._centerX = rows[row + 1].first.rect.center.dx;
        _land(rows[row + 1].first.node, current);
      }
      return (KeyEventResult.handled, false);
    case LogicalKeyboardKey.arrowUp:
    case LogicalKeyboardKey.arrowDown:
      final down = key == LogicalKeyboardKey.arrowDown;
      final nextRow = down ? row + 1 : row - 1;
      // 列记忆：期望列取记忆值（竖移不更新），无记忆取
      // 当前中心；落短行/头行后反向回原列。
      final desiredX = columnMemory?._centerX ?? here.rect.center.dx;
      columnMemory?._centerX = desiredX;
      if (nextRow >= 0 && nextRow < rows.length) {
        final selected = rows[nextRow].where((item) => item.selected);
        if (selectedPriority && selected.length == 1) {
          _land(selected.first.node, current);
          return (KeyEventResult.handled, false);
        }
        // 相邻行落期望列最近格：网格同列、宽窄行按位置对齐。
        var best = rows[nextRow].first;
        var bestGap = (best.rect.center.dx - desiredX).abs();
        for (final item in rows[nextRow].skip(1)) {
          final gap = (item.rect.center.dx - desiredX).abs();
          if (gap < bestGap) {
            best = item;
            bestGap = gap;
          }
        }
        _land(best.node, current);
        return (KeyEventResult.handled, false);
      }
      // 表边缘但滚动区还能滚（懒列表下一行未构建）：交回
      // remotePageKey 先滚再找，不停住吞键。
      final scrollable = Scrollable.maybeOf(current.context!);
      final position = scrollable?.position;
      if (position != null &&
          position.hasContentDimensions &&
          (down
              ? position.pixels < position.maxScrollExtent - 1
              : position.pixels > position.minScrollExtent + 1)) {
        return (
          remotePageKey(
            pageContext,
            event,
            onUpEdge: onUpEdge,
            onLeftEdge: onLeftEdge,
          ),
          false,
        );
      }
      if (!down && onUpEdge != null) onUpEdge();
      return (KeyEventResult.handled, false);
    default:
      return (KeyEventResult.ignored, false);
  }
}

/// 显式节点段表导航：[sections] 每段一行节点（null/禁用跳过），
/// 上下按列比例映射（7 列海报行下到 4 列瓷砖行落对应位置）。
KeyEventResult tvNodeTableKey(
  KeyEvent event,
  List<List<FocusNode?>> sections, {
  VoidCallback? onUpEdge,
  VoidCallback? onLeftEdge,
  bool leftEdgeIgnored = false,
}) => _tvNodeTableKey(
  event,
  sections,
  onUpEdge: onUpEdge,
  onLeftEdge: onLeftEdge,
  leftEdgeIgnored: leftEdgeIgnored,
).$1;

/// 节点段表 + 几何兜底整链，左边缘口径同 [tvSectionPageKey]。
KeyEventResult tvNodeTablePageKey(
  BuildContext pageContext,
  KeyEvent event,
  List<List<FocusNode?>> sections, {
  VoidCallback? onUpEdge,
  VoidCallback? onLeftEdge,
  bool leftEdgeIgnored = false,
}) {
  final (result, leftEdge) = _tvNodeTableKey(
    event,
    sections,
    onUpEdge: onUpEdge,
    onLeftEdge: onLeftEdge,
    leftEdgeIgnored: leftEdgeIgnored,
  );
  if (result != KeyEventResult.ignored) return result;
  if (leftEdge) return _leftEdgeResult(pageContext);
  return remotePageKey(pageContext, event, onUpEdge: onUpEdge);
}

(KeyEventResult, bool) _tvNodeTableKey(
  KeyEvent event,
  List<List<FocusNode?>> sections, {
  VoidCallback? onUpEdge,
  VoidCallback? onLeftEdge,
  bool leftEdgeIgnored = false,
}) {
  if (event is KeyUpEvent) return (KeyEventResult.ignored, false);
  final key = event.logicalKey;
  if (key != LogicalKeyboardKey.arrowUp &&
      key != LogicalKeyboardKey.arrowDown &&
      key != LogicalKeyboardKey.arrowLeft &&
      key != LogicalKeyboardKey.arrowRight) {
    return (KeyEventResult.ignored, false);
  }
  if (textFieldKeepsKey(key)) return (KeyEventResult.ignored, false);
  final rows = [
    for (final section in sections)
      [
        for (final node in section)
          if (node != null && node.canRequestFocus) node,
      ],
  ]..removeWhere((row) => row.isEmpty);
  var current = intendedFocusNode() ?? FocusManager.instance.primaryFocus;
  (int, int)? at;
  for (var r = 0; r < rows.length && at == null; r++) {
    final c = rows[r].indexOf(current ?? rows[r].first);
    if (current != null && c >= 0) at = (r, c);
  }
  if (at == null) {
    final primary = FocusManager.instance.primaryFocus;
    if (primary != null && primary != current) {
      current = primary;
      for (var r = 0; r < rows.length && at == null; r++) {
        final c = rows[r].indexOf(primary);
        if (c >= 0) at = (r, c);
      }
    }
  }
  if (at == null || current == null) return (KeyEventResult.ignored, false);
  final (row, col) = at;
  void land(FocusNode target) => ensureFocus(
    target,
    fallback: () {
      if (focusNodeAttached(current!)) focusSync(current);
    },
  );
  switch (key) {
    case LogicalKeyboardKey.arrowLeft:
      if (col > 0) {
        land(rows[row][col - 1]);
      } else if (onLeftEdge != null) {
        onLeftEdge();
      } else if (leftEdgeIgnored) {
        return (KeyEventResult.ignored, true);
      }
      return (KeyEventResult.handled, false);
    case LogicalKeyboardKey.arrowRight:
      if (col < rows[row].length - 1) land(rows[row][col + 1]);
      return (KeyEventResult.handled, false);
    case LogicalKeyboardKey.arrowUp:
    case LogicalKeyboardKey.arrowDown:
      final down = key == LogicalKeyboardKey.arrowDown;
      final nextRow = down ? row + 1 : row - 1;
      if (nextRow < 0 || nextRow >= rows.length) {
        if (!down && onUpEdge != null) onUpEdge();
        return (KeyEventResult.handled, false);
      }
      final from = rows[row].length;
      final to = rows[nextRow].length;
      final targetCol = from <= 1 || to <= 1
          ? 0
          : (col * (to - 1) / (from - 1)).round().clamp(0, to - 1);
      land(rows[nextRow][targetCol]);
      return (KeyEventResult.handled, false);
    default:
      return (KeyEventResult.ignored, false);
  }
}

/// TV/pad 分段页签行（替代 TabBar：Tab 无焦点节点暴露，
/// 遥控落上去也切不了签）。焦点落到哪签切哪签（与模块/
/// 设置分组列同口径），左右逐格、上下进出内容区；点按同样
/// 切换。手机/PC 不用本组件，原 TabBar 不动。
class TvTabRow extends StatelessWidget {
  const TvTabRow({
    super.key,
    required this.labels,
    required this.index,
    required this.onSelect,
    this.focusNodes,
    this.expand = false,
    this.labelColor,
    this.unselectedColor,
    this.indicatorColor,
  });

  final List<String> labels;
  final int index;
  final ValueChanged<int> onSelect;
  final List<FocusNode>? focusNodes;
  final bool expand;
  final Color? labelColor;
  final Color? unselectedColor;
  final Color? indicatorColor;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    Widget tab(int i) {
      final selected = i == index;
      return Semantics(
        selected: selected,
        child: FocusRing(
          radius: 12,
          scale: 1,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              focusNode: focusNodes?[i],
              borderRadius: BorderRadius.circular(12),
              onTap: () => onSelect(i),
              onFocusChange: (focused) {
                if (focused && i != index) onSelect(i);
              },
              child: Container(
                height: 48,
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(
                      color: selected
                          ? (indicatorColor ?? colors.primary)
                          : Colors.transparent,
                      width: 2,
                    ),
                  ),
                ),
                child: Text(
                  labels[i],
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected
                        ? (labelColor ?? colors.onSurface)
                        : (unselectedColor ?? colors.onSurfaceVariant),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Row(
      children: [
        for (var i = 0; i < labels.length; i++)
          if (expand) Expanded(child: tab(i)) else tab(i),
      ],
    );
  }
}

/// 可滚动纯文本区（公告/日志/全文）：上下键滚内容，滚到
/// 顶/底再按交回外层移焦（此前到底仍吞键、焦点困死，
/// 296 P2 日志公告滚不到底同类）。白细边示焦。
class TvScrollText extends StatefulWidget {
  const TvScrollText({
    super.key,
    required this.child,
    this.autofocus = false,
    this.maxHeight,
  });

  final Widget child;
  final bool autofocus;
  final double? maxHeight;

  @override
  State<TvScrollText> createState() => _TvScrollTextState();
}

class _TvScrollTextState extends State<TvScrollText> {
  final _scroll = ScrollController();
  var _focused = false;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(KeyEvent event) {
    if (event is KeyUpEvent || !_scroll.hasClients) {
      return KeyEventResult.ignored;
    }
    final step = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => -160.0,
      LogicalKeyboardKey.arrowDown => 160.0,
      _ => null,
    };
    if (step == null) return KeyEventResult.ignored;
    final position = _scroll.position;
    if (position.maxScrollExtent <= 0) return KeyEventResult.ignored;
    if (step < 0 && position.pixels <= 0) return KeyEventResult.ignored;
    if (step > 0 && position.pixels >= position.maxScrollExtent - 1) {
      return KeyEventResult.ignored;
    }
    _scroll.animateTo(
      (position.pixels + step).clamp(0, position.maxScrollExtent),
      duration: const Duration(milliseconds: 150),
      curve: Curves.easeOut,
    );
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final scroll = SingleChildScrollView(
      controller: _scroll,
      child: widget.child,
    );
    return Focus(
      autofocus: widget.autofocus,
      onFocusChange: (focused) => setState(() => _focused = focused),
      onKeyEvent: (_, event) => _onKey(event),
      child: Container(
        constraints: widget.maxHeight == null
            ? null
            : BoxConstraints(maxHeight: widget.maxHeight!),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: focusVisible(_focused)
              ? Border.all(color: colors.onSurface, width: 2)
              : Border.all(color: Colors.transparent, width: 2),
        ),
        padding: const EdgeInsets.all(8),
        child: scroll,
      ),
    );
  }
}

/// 带显式焦点节点的弹出菜单钮：当前 Flutter 的
/// [PopupMenuButton] 没有 focusNode 参数，段表登记不了、
/// 关菜单也还不了焦。改用 IconButton/InkWell 挂调用方
/// 节点 + [showMenu] 弹出同一组菜单项，点按/OK/空格
/// 均可开，关菜单先还焦回钮再执行选中动作（动作开
/// 新弹层时新弹层自己的首焦随后接管，不被抢回）。
class TvPopupMenuButton<T> extends StatelessWidget {
  const TvPopupMenuButton({
    super.key,
    this.focusNode,
    this.tooltip,
    this.color,
    this.shape,
    this.initialValue,
    required this.onSelected,
    required this.itemBuilder,
    this.icon,
    this.child,
  }) : assert(icon != null || child != null);

  final FocusNode? focusNode;
  final String? tooltip;
  final Color? color;
  final ShapeBorder? shape;
  final T? initialValue;
  final ValueChanged<T> onSelected;
  final PopupMenuItemBuilder<T> itemBuilder;
  final Widget? icon;
  final Widget? child;

  Future<void> _open(BuildContext context) async {
    final box = context.findRenderObject();
    final overlay = Overlay.of(context).context.findRenderObject();
    if (box is! RenderBox || overlay is! RenderBox) return;
    final position = RelativeRect.fromRect(
      Rect.fromPoints(
        box.localToGlobal(Offset.zero, ancestor: overlay),
        box.localToGlobal(box.size.bottomRight(Offset.zero), ancestor: overlay),
      ),
      Offset.zero & overlay.size,
    );
    final value = await showMenu<T>(
      context: context,
      position: position,
      items: itemBuilder(context),
      initialValue: initialValue,
      color: color,
      shape: shape,
    );
    if (!context.mounted) return;
    final node = focusNode;
    if (node != null && focusNodeAttached(node) && node.canRequestFocus) {
      node.requestFocus();
    }
    if (value != null) onSelected(value);
  }

  @override
  Widget build(BuildContext context) => FocusRing(
    radius: 12,
    child: Builder(
      builder: (anchor) => icon != null
          ? IconButton(
              focusNode: focusNode,
              tooltip: tooltip,
              onPressed: () => _open(anchor),
              icon: icon!,
            )
          : Tooltip(
              message: tooltip ?? '',
              child: Material(
                type: MaterialType.transparency,
                child: InkWell(
                  focusNode: focusNode,
                  borderRadius: BorderRadius.circular(12),
                  onTap: () => _open(anchor),
                  child: child,
                ),
              ),
            ),
    ),
  );
}
