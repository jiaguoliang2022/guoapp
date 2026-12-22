import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_scope.dart';
import '../widgets/focus_ring.dart';
import 'squircle.dart';
import 'v3_tokens.dart';

/// 胶囊 Chip（借鉴 ArcaneTV FocusPill / DetailsInlineSourceChip 的
/// 状态分层思路）：选中态与焦点态是两件事——
/// 选中 = 白底黑字（不对勾，选中不改变胶囊宽度）；焦点 = 白描边 + 放大。
/// 片源、清晰度、分类等单选胶囊统一走这里。
///
/// 带 [onTap] 的胶囊自带真实焦点：TV 遥控方向键能停上去、
/// 确认键（select/回车/小键盘回车/手柄 A/空格）触发，
/// PC 键盘 Tab 也能到达；只有 GestureDetector 时遥控
/// 永远走不到（音乐页分类/音质胶囊曾因此在 TV 上不可达）。
/// 调用方已有自己的焦点节点（如刷一刷分类胶囊要按节点
/// 判左右移动）时传 [focusNode]，焦点就落在那个节点上，
/// 不再叠一层内部节点把外部判据架空。
class V3Chip extends StatefulWidget {
  const V3Chip({
    super.key,
    required this.label,
    required this.selected,
    this.focused = false,
    this.onTap,
    this.television = false,
    this.showCheck = false,
    this.focusNode,
    this.autofocus = false,
  });

  final String label;
  final bool selected;

  /// 外部虚拟焦点（调用方自己管焦点态时用）；真实焦点
  /// 停留时内部也会亮，两者取或。
  final bool focused;
  final VoidCallback? onTap;
  final bool television;
  final bool showCheck;
  final FocusNode? focusNode;
  final bool autofocus;

  @override
  State<V3Chip> createState() => _V3ChipState();
}

class _V3ChipState extends State<V3Chip> {
  var _focused = false;
  var _hovered = false;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_highlightChanged);
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_highlightChanged);
    super.dispose();
  }

  /// 上次画出的焦点可见态：全局广播每次移焦都到每个
  /// 胶囊，仍聚焦但可见态没变时跳过重建（308 流畅度，
  /// 同 FocusRing 口径）；highlightMode 翻转仍重建。
  bool _visibleShown = false;

  void _highlightChanged() {
    if (!mounted) return;
    if (focusVisible(_focused) != _visibleShown) setState(() {});
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    // 只认按下：长按确认键的重复事件不连环触发切换。
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    return switch (event.logicalKey) {
      LogicalKeyboardKey.enter ||
      LogicalKeyboardKey.numpadEnter ||
      LogicalKeyboardKey.select ||
      LogicalKeyboardKey.gameButtonA ||
      LogicalKeyboardKey.space => () {
        widget.onTap?.call();
        return KeyEventResult.handled;
      }(),
      _ => KeyEventResult.ignored,
    };
  }

  @override
  Widget build(BuildContext context) {
    // 焦点环只在遥控/键盘高亮模式下画：手机点按、PC 鼠标
    // 不冒描边，与 FocusRing 的口径一致。
    _visibleShown = focusVisible(_focused);
    final focused = widget.focused || _visibleShown;
    // PC 全套照 TV：版式尺寸认 tvLayout；hover 只提亮底色，
    // 不抢键盘焦点（双模）。
    final television = widget.television || AppScope.tvLayoutOf(context);
    final chip = AnimatedScale(
      scale: focused ? 1.05 : 1,
      duration: V3.short,
      curve: V3.ease,
      child: AnimatedContainer(
        duration: V3.short,
        curve: V3.ease,
        height: television ? V3.chipHeightTv : V3.chipHeight,
        alignment: Alignment.center,
        padding: EdgeInsets.symmetric(
          horizontal: television ? V3.chipPaddingHTv : V3.chipPaddingH,
        ),
        decoration: ShapeDecoration(
          color: widget.selected
              ? V3.pillWhite
              : focused
              ? Colors.white.withValues(alpha: 0.30)
              : _hovered
              ? Colors.white.withValues(alpha: 0.22)
              : Colors.white.withValues(alpha: V3.opacityChipIdle),
          shape: SquircleBorder(
            radius: V3.radiusChip,
            side: focused
                ? BorderSide(
                    color: widget.selected ? Colors.black : Colors.white,
                    width: 2,
                  )
                : BorderSide(
                    color: widget.selected
                        ? Colors.transparent
                        : Colors.white.withValues(alpha: V3.opacityChipBorder),
                  ),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.selected && widget.showCheck) ...[
              Icon(
                Icons.check_rounded,
                size: television ? 15 : 13,
                color: V3.onPillWhite,
              ),
              const SizedBox(width: 4),
            ],
            Text(
              widget.label,
              style: TextStyle(
                fontSize: television ? V3.fontChipTv : V3.fontChip,
                fontWeight: FontWeight.w600,
                color: widget.selected
                    ? V3.onPillWhite
                    : Colors.white.withValues(alpha: 0.85),
              ),
            ),
          ],
        ),
      ),
    );
    final onTap = widget.onTap;
    return Semantics(
      label: widget.label,
      selected: widget.selected,
      button: onTap != null,
      onTap: onTap,
      excludeSemantics: true,
      child: onTap == null
          ? chip
          : Focus(
              focusNode: widget.focusNode,
              autofocus: widget.autofocus,
              onFocusChange: (focused) {
                if (_focused != focused) setState(() => _focused = focused);
              },
              onKeyEvent: _onKeyEvent,
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                onEnter: (_) => setState(() => _hovered = true),
                onExit: (_) => setState(() => _hovered = false),
                child: GestureDetector(onTap: onTap, child: chip),
              ),
            ),
    );
  }
}
