import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../app_scope.dart';
import '../theme/app_skin.dart';
import '../v3/v3_tokens.dart';
import 'bar_button.dart';
import 'explicit_zone_focus.dart';
import 'focus_ring.dart';
import 'group_card.dart';
import 'pill_button.dart';
import 'translated_text.dart';

class ChoiceOption<T> {
  const ChoiceOption(this.value, this.label, {this.translate, this.group});
  final T value;
  final String label;
  final String? translate;

  /// 文件夹标签分组（如模块/Python/JS）；多组时面板顶部出标签页。
  final String? group;
}

class ChoiceGrid {
  const ChoiceGrid({
    required this.phone,
    required this.wide,
    required this.television,
    required this.wideWidth,
    required this.televisionWidth,
    this.televisionTwoLineColumns,
  });
  final int phone;
  final int wide;
  final int television;
  final double wideWidth;
  final double televisionWidth;

  /// TV双行格列数（站源带类型副行）：不设按 columns-1。
  final int? televisionTwoLineColumns;

  // 312站源抽屉加宽：TV 400宽2列可视区太小、焦点格
  // 易被遮；640宽双行3列（twoLine减一），窄屏按屏宽钳。
  static const sources = ChoiceGrid(
    phone: 3,
    wide: 3,
    television: 3,
    wideWidth: 420,
    televisionWidth: 640,
    televisionTwoLineColumns: 3,
  );
  static const categories = ChoiceGrid(
    phone: 4,
    wide: 5,
    television: 4,
    wideWidth: 520,
    televisionWidth: 440,
  );
}

typedef ChoiceAction = ({String label, IconData icon, VoidCallback onPressed});

Future<T?> showChoicePanel<T>({
  required BuildContext context,
  required String title,
  required List<ChoiceOption<T>> options,
  required T? selected,
  required ChoiceGrid grid,
  ChoiceAction? action,
  List<ChoiceAction> actions = const [],
  List<String> fixedGroups = const [],
  bool showAllGroup = true,
  Widget? header,
}) {
  // 版式认 tvLayout：PC A 方案走 TV 右侧抽屉面板，
  // 鼠标单击/滚轮/点遮罩关闭照常；面板内输入框仍真键盘。
  final form = AppScope.tvLayoutOf(context)
      ? FormFactor.television
      : AppScope.formFactorOf(context);
  final twoLine = options.any((option) => option.translate != null);
  final columns = switch (form) {
    FormFactor.phone => grid.phone,
    FormFactor.pad || FormFactor.window => grid.wide,
    FormFactor.television => grid.television,
  };
  Widget panel(BuildContext context) => _ChoicePanel<T>(
    form: form,
    title: title,
    options: options,
    selected: selected,
    twoLine: twoLine,
    columns: twoLine
        ? (form == FormFactor.television
              ? (grid.televisionTwoLineColumns ?? math.max(2, columns - 1))
              : math.max(2, columns - 1))
        : columns,
    action: action,
    actions: actions,
    fixedGroups: fixedGroups,
    showAllGroup: showAllGroup,
    header: header,
  );
  switch (form) {
    case FormFactor.phone:
      return showModalBottomSheet<T>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        useSafeArea: true,
        constraints: const BoxConstraints(maxHeight: 640),
        backgroundColor: glassDarkOf(context)
            ? V3.bgCard
            : appSkinOf(context).cardStrong,
        builder: panel,
      );
    case FormFactor.pad || FormFactor.window:
      return showAnchoredPanel<T>(
        context: context,
        width: grid.wideWidth,
        builder: panel,
      );
    case FormFactor.television:
      return showGeneralDialog<T>(
        context: context,
        barrierDismissible: true,
        barrierLabel: MaterialLocalizations.of(
          context,
        ).modalBarrierDismissLabel,
        barrierColor: Colors.black54,
        transitionDuration: const Duration(milliseconds: 220),
        pageBuilder: (context, _, _) => Align(
          alignment: Alignment.centerRight,
          child: Material(
            color: glassDarkOf(context)
                ? V3.bgCard
                : appSkinOf(context).cardStrong,
            elevation: 8,
            child: SizedBox(
              width: math.min(
                grid.televisionWidth,
                MediaQuery.sizeOf(context).width * 0.58,
              ),
              height: double.infinity,
              child: panel(context),
            ),
          ),
        ),
        transitionBuilder: (_, animation, _, child) => SlideTransition(
          position: Tween(begin: const Offset(1, 0), end: Offset.zero).animate(
            CurvedAnimation(parent: animation, curve: Curves.easeOutCubic),
          ),
          child: child,
        ),
      );
  }
}

Future<T?> showAnchoredPanel<T>({
  required BuildContext context,
  required double width,
  required WidgetBuilder builder,
  ThemeData? theme,
}) {
  final navigator = Navigator.of(context);
  final overlay = navigator.overlay!.context.findRenderObject()! as RenderBox;
  final anchor = context.findRenderObject()! as RenderBox;
  return navigator.push(
    _AnchoredRoute<T>(
      anchor:
          anchor.localToGlobal(Offset.zero, ancestor: overlay) & anchor.size,
      width: width,
      builder: builder,
      theme: theme,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    ),
  );
}

class _ChoicePanel<T> extends StatefulWidget {
  const _ChoicePanel({
    required this.form,
    required this.title,
    required this.options,
    required this.selected,
    required this.twoLine,
    required this.columns,
    required this.action,
    this.actions = const [],
    this.fixedGroups = const [],
    this.showAllGroup = true,
    this.header,
  });
  final FormFactor form;
  final String title;
  final List<ChoiceOption<T>> options;
  final T? selected;
  final bool twoLine;
  final int columns;
  final ChoiceAction? action;
  final List<ChoiceAction> actions;

  /// 固定分类标签（如模块/Python/JS/在线）：常显，空类也显示，
  /// 不因当前只有一组站源就整排标签消失。
  final List<String> fixedGroups;

  /// 是否显示「全部」签。站源弹窗关掉：站源多时全量列表
  /// 加载慢且难找，打开默认落在当前选中项所在分类。
  final bool showAllGroup;

  /// 标题与分类签之间的附加区（站源弹窗的配置地址输入）。
  final Widget? header;

  @override
  State<_ChoicePanel<T>> createState() => _ChoicePanelState<T>();
}

class _ChoicePanelState<T> extends State<_ChoicePanel<T>> {
  String? _group;
  ScrollController? _gridScroll;
  String? _scrollGroup;

  /// 四签显式段（310）：签/格/动作行全登记稳定节点，
  /// 方向键只按段表走——网格首行上键落当前签（几何遍历
  /// 按列落错签、签拉不到，真机报）、签左右逐签边缘停、
  /// 签下键回网格、OK 切组不抢焦（格子 autofocus 只在
  /// 首开生效，切组后焦点留在签上）。
  final _pool = FocusNodePool();
  var _switchedGroup = false;
  List<String?> _tabGroups = const [];
  List<ChoiceOption<T>> _visibleOptions = const [];

  FocusNode _tabNode(String? group) =>
      _pool.node('choice-group|${group ?? '全部'}');
  FocusNode _cellNode(String? group, int index) =>
      _pool.node('choice-cell|${group ?? '全部'}|$index');
  FocusNode _actionNode(int index) => _pool.node('choice-action|$index');

  int get _actionCount =>
      (widget.action != null ? 1 : 0) + widget.actions.length;

  void _focusCell(int index, {int attempt = 0}) {
    if (index < 0 || index >= _visibleOptions.length) return;
    final node = _cellNode(_group, index);
    if (focusNodeAttached(node) && node.canRequestFocus) {
      node.requestFocus();
      // 已构建但在可视区外（cache区）的格子 requestFocus
      // 不自动滚入：显式滚到中部，焦点不被边缘遮挡。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final scroll = _gridScroll;
        if (!mounted || scroll == null || !scroll.hasClients) return;
        final spacing = widget.form == FormFactor.television
            ? V3.chipGapTv
            : V3.chipGap;
        final row = index ~/ widget.columns;
        final cellTop = 12 + row * (_extent + spacing);
        final viewport = scroll.position.viewportDimension;
        final current = scroll.offset;
        // 只在焦点行贴边/出界时滚到中部，行内移动不晃。
        if (cellTop - current < _extent ||
            cellTop + _extent - current > viewport - _extent) {
          final target = (cellTop - viewport / 2 + _extent / 2).clamp(
            0.0,
            scroll.position.maxScrollExtent,
          );
          scroll.jumpTo(target);
        }
      });
      return;
    }
    // 目标格屏外未构建：先按行预滚再下一帧落焦，有界重试。
    final scroll = _gridScroll;
    if (scroll != null && scroll.hasClients) {
      final spacing = widget.form == FormFactor.television
          ? V3.chipGapTv
          : V3.chipGap;
      final row = index ~/ widget.columns;
      final offset = (row * (_extent + spacing)).clamp(
        0.0,
        scroll.position.maxScrollExtent,
      );
      scroll.jumpTo(offset);
    }
    if (attempt >= 4) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focusCell(index, attempt: attempt + 1);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Rect? _nodeRect(FocusNode node) {
    final context = node.context;
    if (context == null || !context.mounted) return null;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  /// 头部区（配置地址字段/二维码钮/历史 chip）下键落当前
  /// 签：头部与签之间还有可聚焦行（历史 chip）时先几何
  /// 落那行，下一键再落当前签，不跳行也不落错签。
  bool _headerDownToCurrentTab(FocusNode primary) {
    if (_tabGroups.isEmpty || widget.header == null) return false;
    final tabNode = _tabNode(_group);
    final tabRect = _nodeRect(tabNode);
    final primaryRect = _nodeRect(primary);
    if (tabRect == null || primaryRect == null) return false;
    if (primaryRect.bottom > tabRect.top + 4) return false;
    final known = <FocusNode>{
      for (final group in _tabGroups) _tabNode(group),
      for (var i = 0; i < _visibleOptions.length; i++) _cellNode(_group, i),
      for (var i = 0; i < _actionCount; i++) _actionNode(i),
    };
    final panelBox = context.findRenderObject();
    final panelRect = panelBox is RenderBox && panelBox.hasSize
        ? panelBox.localToGlobal(Offset.zero) & panelBox.size
        : null;
    for (final node in FocusManager.instance.rootScope.descendants) {
      if (known.contains(node) ||
          node is FocusScopeNode ||
          !node.canRequestFocus ||
          node.skipTraversal) {
        continue;
      }
      final rect = _nodeRect(node);
      if (rect == null || rect.isEmpty) continue;
      if (panelRect != null && !panelRect.contains(rect.center)) continue;
      final route = ModalRoute.of(node.context!);
      if (route != null && !route.isCurrent) continue;
      if (rect.top >= primaryRect.bottom - 4 &&
          rect.bottom <= tabRect.top + 4) {
        return false;
      }
    }
    tabNode.requestFocus();
    return true;
  }

  KeyEventResult _onPanelKey(KeyEvent event) {
    if (widget.form != FormFactor.television || event is KeyUpEvent) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isShiftPressed ||
        keyboard.isControlPressed ||
        keyboard.isAltPressed ||
        keyboard.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    final direction = arrowDirectionOf(event);
    if (direction == null) return KeyEventResult.ignored;
    final primary = FocusManager.instance.primaryFocus;
    if (primary == null || primary is FocusScopeNode) {
      return KeyEventResult.ignored;
    }
    // 分类签段：左右逐签边缘停、下回网格（选中格/首格，
    // 空组落动作行）、上进头部（无头部停住不跳标题）。
    final tabIndex = _tabGroups.indexWhere(
      (group) => _tabNode(group) == primary,
    );
    if (tabIndex >= 0) {
      switch (direction) {
        case TraversalDirection.left:
          if (tabIndex > 0) _tabNode(_tabGroups[tabIndex - 1]).requestFocus();
        case TraversalDirection.right:
          if (tabIndex + 1 < _tabGroups.length) {
            _tabNode(_tabGroups[tabIndex + 1]).requestFocus();
          }
        case TraversalDirection.down:
          if (_visibleOptions.isNotEmpty) {
            final selectedAt = _visibleOptions.indexWhere(
              (option) => option.value == widget.selected,
            );
            _focusCell(selectedAt >= 0 ? selectedAt : 0);
          } else if (_actionCount > 0) {
            _actionNode(0).requestFocus();
          }
        case TraversalDirection.up:
          if (widget.header != null) return KeyEventResult.ignored;
      }
      return KeyEventResult.handled;
    }
    // 网格段：左右逐格、上下逐行；首行上键落当前签，
    // 末行下键落动作行/停住，不几何斜跳。
    var cellIndex = -1;
    for (var i = 0; i < _visibleOptions.length; i++) {
      if (_cellNode(_group, i) == primary) {
        cellIndex = i;
        break;
      }
    }
    if (cellIndex >= 0) {
      final columns = widget.columns;
      switch (direction) {
        case TraversalDirection.left:
          if (cellIndex > 0) _focusCell(cellIndex - 1);
        case TraversalDirection.right:
          if (cellIndex + 1 < _visibleOptions.length) {
            _focusCell(cellIndex + 1);
          }
        case TraversalDirection.up:
          if (cellIndex >= columns) {
            _focusCell(cellIndex - columns);
          } else if (_tabGroups.isNotEmpty) {
            _tabNode(_group).requestFocus();
          } else if (widget.header != null) {
            return KeyEventResult.ignored;
          }
        case TraversalDirection.down:
          if (cellIndex + columns < _visibleOptions.length) {
            _focusCell(cellIndex + columns);
          } else if (_actionCount > 0) {
            _actionNode(0).requestFocus();
          }
      }
      return KeyEventResult.handled;
    }
    // 动作行段：左右逐个、上回网格末格/当前签、下停住。
    for (var i = 0; i < _actionCount; i++) {
      if (_actionNode(i) != primary) continue;
      switch (direction) {
        case TraversalDirection.left:
          if (i > 0) _actionNode(i - 1).requestFocus();
        case TraversalDirection.right:
          if (i + 1 < _actionCount) _actionNode(i + 1).requestFocus();
        case TraversalDirection.up:
          if (_visibleOptions.isNotEmpty) {
            _focusCell(_visibleOptions.length - 1);
          } else if (_tabGroups.isNotEmpty) {
            _tabNode(_group).requestFocus();
          } else if (widget.header != null) {
            return KeyEventResult.ignored;
          }
        case TraversalDirection.down:
          break;
      }
      return KeyEventResult.handled;
    }
    // 头部区下键落当前签（见 _headerDownToCurrentTab）。
    if (direction == TraversalDirection.down &&
        _headerDownToCurrentTab(primary)) {
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  double get _extent => switch ((widget.form, widget.twoLine)) {
    (FormFactor.phone, false) => 36.0,
    (FormFactor.phone, true) => 50.0,
    (FormFactor.pad || FormFactor.window, false) => 34.0,
    (FormFactor.pad || FormFactor.window, true) => 48.0,
    (FormFactor.television, false) => 42.0,
    (FormFactor.television, true) => 56.0,
  };

  /// 选中项预滚偏移（残留 P1 弹窗落点）：GridView.builder
  /// 屏外项不构建，选中站源排在深处时 autofocus 永不触发、
  /// 焦点停路由 scope 方向键全死。按选中行预滚到该行，
  /// 选中格构建出来 autofocus 才落得上。无选中落首行。
  double _initialOffset(List<ChoiceOption<T>> options) {
    final at = options.indexWhere((o) => o.value == widget.selected);
    if (at <= 0) return 0;
    final spacing = widget.form == FormFactor.television
        ? V3.chipGapTv
        : V3.chipGap;
    final row = at ~/ widget.columns;
    return row * (_extent + spacing);
  }

  @override
  void initState() {
    super.initState();
    if (!widget.showAllGroup) {
      // 无「全部」签时默认打开当前选中项所在分类，
      // 找不到就落第一个有站源的分类（302 F：此前落
      // 第一个固定签，空签打开无格子 autofocus、无首焦，
      // 遥控不知焦点在哪）；全空才落第一个固定签，
      // 空态落点见分类签 autofocus。
      for (final option in widget.options) {
        if (option.value == widget.selected && option.group != null) {
          _group = option.group;
          break;
        }
      }
      _group ??= widget.fixedGroups
          .where(
            (group) => widget.options.any((option) => option.group == group),
          )
          .firstOrNull;
      _group ??= widget.fixedGroups.firstOrNull;
    }
  }

  @override
  void dispose() {
    _gridScroll?.dispose();
    _pool.dispose();
    super.dispose();
  }

  Widget _grid(
    BuildContext context,
    List<ChoiceOption<T>> options,
    T? selected,
  ) {
    final form = widget.form;
    final television = form == FormFactor.television;
    final spacing = television ? V3.chipGapTv : V3.chipGap;
    return Padding(
      padding: EdgeInsets.only(right: form == FormFactor.phone ? 12 : 0),
      child: GridView.builder(
        key: ValueKey(_group),
        controller: _gridScroll,
        // 焦点环不贴边裁切：四边留白大于环宽。
        padding: EdgeInsets.all(television ? 12 : 6),
        itemCount: options.length,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: widget.columns,
          mainAxisSpacing: spacing,
          crossAxisSpacing: spacing,
          mainAxisExtent: _extent,
        ),
        itemBuilder: (context, index) => _ChoiceCell<T>(
          option: options[index],
          selected: options[index].value == selected,
          focusNode: _cellNode(_group, index),
          autofocus:
              !_switchedGroup &&
              (options[index].value == selected ||
                  (index == 0 && !options.any((o) => o.value == selected))),
          form: form,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final form = widget.form;
    final title = widget.title;
    final selected = widget.selected;
    final twoLine = widget.twoLine;
    final columns = widget.columns;
    final action = widget.action;
    final groups = <String>{
      ...widget.fixedGroups,
      for (final option in widget.options)
        if (option.group != null) option.group!,
    }.toList();
    final options = _group == null
        ? widget.options
        : [
            for (final option in widget.options)
              if (option.group == _group) option,
          ];
    // 显式段表登记（310）：签行显形时才有签段。
    _tabGroups = groups.length > 1 || widget.fixedGroups.isNotEmpty
        ? [if (widget.showAllGroup) null, ...groups]
        : const [];
    _visibleOptions = options;
    // 切分类后旧偏移对新组无意义：换 controller 按新组选中
    // 项预滚；焦点留在签上不抢焦（310），下键回网格时
    // 按选中/首格落焦并预滚到该行。
    if (_scrollGroup != _group || _gridScroll == null) {
      _scrollGroup = _group;
      _gridScroll?.dispose();
      _gridScroll = ScrollController(
        initialScrollOffset: _initialOffset(options),
      );
    }
    final text = Theme.of(context).textTheme;
    final colors = Theme.of(context).colorScheme;
    final television = form == FormFactor.television;
    final spacing = television ? V3.chipGapTv : V3.chipGap;
    final header = Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: text.titleLarge?.copyWith(
                  fontWeight: FontWeight.w800,
                  fontSize: television ? 25 : 20,
                ),
              ),
              Text(
                tr('{0} 个', [options.length]),
                style: (television ? text.bodyMedium : text.bodySmall)
                    ?.copyWith(color: colors.onSurfaceVariant),
              ),
            ],
          ),
        ),
        if (form == FormFactor.phone)
          BarButton(
            icon: Icons.close_rounded,
            tooltip: tr('关闭'),
            onPressed: () => Navigator.pop(context),
          ),
      ],
    );
    return FocusSectionMarker(
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: (_, event) => _onPanelKey(event),
        child: Padding(
          padding: switch (form) {
            FormFactor.phone => const EdgeInsets.fromLTRB(16, 0, 4, 20),
            FormFactor.pad ||
            FormFactor.window => const EdgeInsets.fromLTRB(16, 12, 16, 12),
            FormFactor.television => const EdgeInsets.fromLTRB(32, 24, 32, 20),
          },
          child: Column(
            // TV抽屉全高：网格Expanded吃满剩余可视区，
            // 动作行（打开模块）钉底，不挤占网格高度。
            mainAxisSize: television ? MainAxisSize.max : MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              header,
              if (widget.header != null) ...[
                SizedBox(height: television ? 16 : 10),
                Padding(
                  padding: EdgeInsets.only(
                    right: form == FormFactor.phone ? 12 : 0,
                  ),
                  child: widget.header!,
                ),
              ],
              if (groups.length > 1 || widget.fixedGroups.isNotEmpty) ...[
                SizedBox(height: television ? 16 : 10),
                // 分类标签一行横排等宽（模块/Python/JS/在线），
                // 不竖排：PillButton 容器会撑满 Wrap 整行导致逐个换行。
                Padding(
                  padding: EdgeInsets.only(
                    right: form == FormFactor.phone ? 12 : 0,
                  ),
                  child: Row(
                    spacing: V3.chipGap,
                    children: [
                      for (final group in [
                        if (widget.showAllGroup) null,
                        ...groups,
                      ])
                        Expanded(
                          child: FocusRing(
                            radius: 999,
                            child: PillButton(
                              label: group ?? tr('全部'),
                              style: _group == group
                                  ? PillStyle.primary
                                  : PillStyle.secondary,
                              dense: true,
                              expand: true,
                              focusNode: _tabNode(group),
                              // 空签无格子可落：遥控形态首焦落
                              // 当前分类签，左右换签有出口；
                              // 手机/PC 不抢焦。切组后不靠
                              // autofocus 抢焦（310）。
                              autofocus:
                                  !_switchedGroup &&
                                  options.isEmpty &&
                                  _group == group &&
                                  form != FormFactor.phone &&
                                  form != FormFactor.window,
                              onPressed: () => setState(() {
                                _group = group;
                                _switchedGroup = true;
                              }),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
              SizedBox(height: television ? 20 : 12),
              // 定高滚动：不用 shrinkWrap 全量建格，站源多时只建可见格。
              // TV全高抽屉网格Expanded吃满，手机/PC定高。
              if (television)
                Expanded(child: _grid(context, options, selected))
              else
                SizedBox(
                  height: () {
                    final extent = switch ((form, twoLine)) {
                      (FormFactor.phone, false) => 36.0,
                      (FormFactor.phone, true) => 50.0,
                      (FormFactor.pad || FormFactor.window, false) => 34.0,
                      (FormFactor.pad || FormFactor.window, true) => 48.0,
                      (FormFactor.television, false) => 42.0,
                      (FormFactor.television, true) => 56.0,
                    };
                    final rows = (options.length + columns - 1) ~/ columns;
                    final full =
                        rows * extent +
                        (rows > 0 ? (rows - 1) * spacing : 0) +
                        (television ? 24 : 12);
                    // TV 720p 弹窗全高：标题/输入行/分类签/动作行
                    // 约占 360，网格定高须按屏高收（此前固定 560
                    // 在 720p 溢出 162px，站源弹窗真机矮屏同病）。
                    final cap = television
                        ? (MediaQuery.sizeOf(context).height -
                                  (widget.header != null ? 500 : 360))
                              .clamp(120.0, 560.0)
                        : 420.0;
                    return full.clamp(0.0, cap);
                  }(),
                  child: _grid(context, options, selected),
                ),
              if (options.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 18),
                  child: Text(
                    tr('这个分类里还没有站源'),
                    style: text.bodyMedium?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
              if (action != null || widget.actions.isNotEmpty)
                Padding(
                  // 打开模块钉抽屉底部（312）：与网格分隔，
                  // 焦点下到末行再下即达，不遮网格可视区。
                  padding: EdgeInsets.only(top: television ? 14 : 8),
                  child: Wrap(
                    spacing: V3.chipGap,
                    runSpacing: V3.chipGap,
                    children: [
                      for (final (index, entry) in [
                        ?action,
                        ...widget.actions,
                      ].indexed)
                        FocusRing(
                          radius: 999,
                          child: PillButton(
                            label: entry.label,
                            icon: entry.icon,
                            style: PillStyle.secondary,
                            dense: true,
                            focusNode: _actionNode(index),
                            // 全空且无分类签时首焦落第一个动作
                            // （打开模块），不悬空。
                            autofocus:
                                options.isEmpty &&
                                groups.isEmpty &&
                                index == 0 &&
                                form != FormFactor.phone &&
                                form != FormFactor.window,
                            onPressed: () {
                              Navigator.pop(context);
                              entry.onPressed();
                            },
                          ),
                        ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ChoiceCell<T> extends StatelessWidget {
  const _ChoiceCell({
    required this.option,
    required this.selected,
    this.autofocus = false,
    this.focusNode,
    required this.form,
  });
  final ChoiceOption<T> option;
  final bool selected;
  final bool autofocus;
  final FocusNode? focusNode;
  final FormFactor form;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final skin = appSkinOf(context);
    final dark = glassDarkOf(context);
    final radius = switch (form) {
      FormFactor.phone => 12.0,
      FormFactor.pad || FormFactor.window => 10.0,
      FormFactor.television => 14.0,
    };
    return FocusRing(
      radius: radius,
      child: Material(
        color: selected
            ? (dark ? V3.pillWhite : skin.primaryText.withValues(alpha: 0.84))
            : (dark ? V3.glassCard : Colors.transparent),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radius),
          side: BorderSide(
            color: dark ? V3.glassCardBorder : colors.outlineVariant,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          autofocus: autofocus,
          focusNode: focusNode,
          focusColor: Colors.transparent,
          onTap: () => Navigator.pop(context, option.value),
          child: Semantics(
            selected: selected,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      option.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: form == FormFactor.television ? 14 : 13,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w600,
                        color: selected
                            ? (dark ? V3.onPillWhite : skin.background)
                            : colors.onSurface,
                      ),
                    ),
                    if (option.translate case final source?)
                      TranslatedText(
                        source,
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: form == FormFactor.television ? 13 : 11,
                          color: selected
                              ? (dark ? V3.onPillWhite : skin.background)
                              : colors.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AnchoredRoute<T> extends PopupRoute<T> {
  _AnchoredRoute({
    required this.anchor,
    required this.width,
    required this.builder,
    this.theme,
    required this.barrierLabel,
  });
  final Rect anchor;
  final double width;
  final WidgetBuilder builder;
  final ThemeData? theme;
  @override
  final String barrierLabel;

  @override
  Color? get barrierColor => null;
  @override
  bool get barrierDismissible => true;
  @override
  Duration get transitionDuration => const Duration(milliseconds: 150);

  @override
  Widget buildPage(BuildContext context, _, _) {
    final activeTheme = theme ?? Theme.of(context);
    final colors = activeTheme.colorScheme;
    final dark = activeTheme.brightness == Brightness.dark;
    final panel = Material(
      color: dark ? V3.bgCard : colors.surfaceContainerHigh,
      elevation: 6,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(V3.radiusCard),
        side: BorderSide(
          color: dark ? V3.glassCardBorder : colors.outlineVariant,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Builder(builder: builder),
    );
    return CustomSingleChildLayout(
      delegate: _AnchoredLayout(anchor, width),
      child: theme != null ? Theme(data: activeTheme, child: panel) : panel,
    );
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    _,
    Widget child,
  ) => FadeTransition(
    opacity: CurvedAnimation(parent: animation, curve: Curves.easeOut),
    child: child,
  );
}

class _AnchoredLayout extends SingleChildLayoutDelegate {
  const _AnchoredLayout(this.anchor, this.width);
  final Rect anchor;
  final double width;
  static const _margin = 16.0;
  static const _gap = 6.0;

  bool _placeAbove(double maxHeight) {
    final below = maxHeight - anchor.bottom - _gap - _margin;
    final above = anchor.top - _gap - _margin;
    return below < 220 && above > below;
  }

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final maxWidth = math.min(width, constraints.maxWidth - _margin * 2);
    final above = _placeAbove(constraints.maxHeight);
    final available = above
        ? anchor.top - _gap - _margin
        : constraints.maxHeight - anchor.bottom - _gap - _margin;
    return BoxConstraints(
      maxWidth: maxWidth,
      minWidth: maxWidth,
      maxHeight: math.max(0, available),
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final x = (anchor.right - childSize.width).clamp(
      _margin,
      math.max(_margin, size.width - childSize.width - _margin),
    );
    final y = _placeAbove(size.height)
        ? math.max(_margin, anchor.top - _gap - childSize.height)
        : anchor.bottom + _gap;
    return Offset(x.toDouble(), y.toDouble());
  }

  @override
  bool shouldRelayout(_AnchoredLayout oldDelegate) =>
      anchor != oldDelegate.anchor || width != oldDelegate.width;
}
