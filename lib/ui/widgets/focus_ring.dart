import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart' show FrameCallback;
import 'package:flutter/services.dart';

import '../app_scope.dart';
import '../v3/v3_tokens.dart';

bool focusVisible(bool focused) =>
    focused &&
    FocusManager.instance.highlightMode == FocusHighlightMode.traditional;

EditableTextState? focusedTextField() => FocusManager
    .instance
    .primaryFocus
    ?.context
    ?.findAncestorStateOfType<EditableTextState>();

class KeyboardControls extends InheritedWidget {
  const KeyboardControls({super.key, this.handles, required super.child});
  final bool Function(KeyEvent event)? handles;

  @override
  bool updateShouldNotify(KeyboardControls oldWidget) => false;
}

bool keyboardControlsFocused([KeyEvent? event]) {
  final controls = FocusManager.instance.primaryFocus?.context
      ?.getInheritedWidgetOfExactType<KeyboardControls>();
  return controls != null &&
      (event == null || (controls.handles?.call(event) ?? true));
}

bool textFieldKeepsKey(LogicalKeyboardKey key) {
  final value = focusedTextField()?.textEditingValue;
  if (value == null) return false;
  final selection = value.selection;
  return switch (key) {
    LogicalKeyboardKey.arrowLeft =>
      !selection.isCollapsed || selection.extentOffset > 0,
    LogicalKeyboardKey.arrowRight =>
      !selection.isCollapsed || selection.extentOffset < value.text.length,
    _ => false,
  };
}

/// 扫码字段焦点登记（310）：FormTextField 扫码形态的字段
/// 节点自带显式键处理（右直达二维码钮、左跳头、上下交
/// 页面段表），全局 _leaveTextField 几何离开必须让位，
/// 否则站源弹窗头部字段下键被几何送到按列的错签、段表
/// 的「落当前签」永远轮不到。
final _scanFieldFocusNodes = <FocusNode>{};

void registerScanFieldFocus(FocusNode node) => _scanFieldFocusNodes.add(node);

void unregisterScanFieldFocus(FocusNode node) =>
    _scanFieldFocusNodes.remove(node);

bool isScanFieldFocus(FocusNode? node) =>
    node != null && _scanFieldFocusNodes.contains(node);

/// 页面显式段表标记：包住段表 Focus 的区域（设置详情/
/// 模块详情/站源弹窗），扫码字段据此把上下/左边缘交段表
/// 而非几何兜底；无标记的裸弹窗字段自己几何离开。
class FocusSectionMarker extends InheritedWidget {
  const FocusSectionMarker({super.key, required super.child});

  @override
  bool updateShouldNotify(FocusSectionMarker oldWidget) => false;
}

typedef _Outline = ({
  LayerLink link,
  double radius,
  double spread,
  Color color,
  double stroke,
});

typedef _Ring = ({
  Rect rect,
  double radius,
  double stroke,
  Rect clip,
  Color color,
});

_Ring _lerpRing(_Ring a, _Ring b, double t) => (
  rect: Rect.lerp(a.rect, b.rect, t)!,
  radius: lerpDouble(a.radius, b.radius, t)!,
  stroke: lerpDouble(a.stroke, b.stroke, t)!,
  clip: Rect.lerp(a.clip, b.clip, t)!,
  color: Color.lerp(a.color, b.color, t)!,
);

final _outlineLayout = ValueNotifier<Size>(Size.zero);
final _focusedOutline = ValueNotifier<_FocusOutlineState?>(null);
final _outlineMoving = ValueNotifier(false);

/// 焦点轨迹日志开关：`--dart-define=TV_FOCUS_TRACE=true` 编译时打开，
/// 按 debugLabel 打印「谁 → 谁」，真机发作时直接定位跳跃点，
/// 不再看现象猜位置。默认关，不影响正式包。
const tvFocusTrace = bool.fromEnvironment('TV_FOCUS_TRACE');

void traceFocus(String message) {
  if (tvFocusTrace) debugPrint('[tv-focus] $message');
}

String _focusLabel(FocusNode? node) =>
    node?.debugLabel ?? node?.runtimeType.toString() ?? 'null';

/// 落焦链 token：同一用途共用一个 token，每次新请求递增
/// 其代际、作废该用途上一条未完成的重试链，连续按键时旧链
/// 不再把焦点抢回上一格（新造的「乱跑」）。不同用途各用
/// 各的 token 互不作废：页面级请求不能作废壳层恢复链
/// （否则切 tab 后第二帧静默返回、焦点停路由 scope），壳层
/// 侧栏右键进内容与顶栏下键进内容两条恢复链也不能互相
/// 作废——此前共用一个全局独立计数器正是这个坑。
class FocusChainToken {
  int _generation = 0;
  int _next() => ++_generation;
  bool _valid(int generation) => generation == _generation;
}

/// 页面级落焦链默认 token：显式段表内的 reveal/ensure 共用，
/// 新按键作废旧链。
final _pageFocusToken = FocusChainToken();

/// 全局落焦意图代际：每次新的 reveal/ensure/focusSync 意图
/// 递增。落焦校验只认「落焦之后有没有更新的意图」：已落焦
/// 的节点被重建错位 detach/reattach、焦点掉回 scope 时，
/// 没有新意图就必须重试抢回（否则焦点悬空整页按键失效）；
/// 已有新意图（哪怕走的另一个 token，如壳层恢复链）时旧
/// 校验让位，不把焦点从新链手里抢回来跳过板块标题。
/// 只看 landed 一刀切不重试正是前者实证：新目标刚落焦就被
/// 同类型控件错位复用 detach，校验放弃、焦点停在 scope。
int _focusIntentEpoch = 0;

/// 在途落焦意图（ensure 等目标构建/reveal 等下一帧落焦/
/// 落焦校验未完）：校验抢回前还要看有没有别的链在途——
/// 壳层恢复链先发起、页面链后落焦，页面节点被壳层目标
/// 插入错位 detach 时壳层链还没落，页面校验抢回会把壳层
/// 落点顶掉。意图落稳/miss/被作废时摘除。
int _nextFocusIntentId = 0;

/// 最近一次落焦意图目标：requestFocus 要到帧末才更新
/// primaryFocus，连按方向键时 handler 读 primary 会读到
/// 上一格、每下都算同一格（按五次才挪一格）。handler
/// 优先认意图目标，落稳后下一帧清除。
FocusNode? _intendedFocus;
FocusNode? intendedFocusNode() =>
    focusNodeAttached(_intendedFocus) ? _intendedFocus : null;
void _recordIntended(FocusNode node) {
  _intendedFocus = node;
  // 下一帧无条件过期：落焦失败时意图若永久保留，会劫持后续
  // 方向键（remotePageKey 优先认它，页外意图让每键 ignored，
  // 焦点环停在原地四方向全死）。连按在同一帧内仍认意图。
  _nextFrame((_) {
    if (_intendedFocus == node) _intendedFocus = null;
  });
}

final _activeFocusIntents = <int>{};

/// 节点是否真在焦点树上。不能只看 `node.context != null`：
/// FocusAttachment.detach 不清 context，节点被移出树后
/// context 仍指向旧 element；旧 element 被同类型控件复用
/// （Row 增删子项错位复用）时 mounted 甚至还是 true，
/// 拿它当「已构建」会 reveal 一个已脱离的节点、requestFocus
/// 落空还吞掉 fallback/滚动重试。detach 同时把节点从父
/// 节点摘下，故 parent 为空即不在树上（根 scope 除外，
/// 落焦目标不会是它）。
bool focusNodeAttached(FocusNode? node) {
  final context = node?.context;
  return node != null &&
      context != null &&
      context.mounted &&
      node.parent != null;
}

/// 忙碌禁用保焦守卫（残留 P1 全域）：聚焦控件按 OK 后变
/// busy 禁用（onPressed 变 null / enabled:false），Flutter 把
/// 节点 canRequestFocus 置假、焦点掉回路由 scope，busy 结束
/// 重新启用不会自动还焦，长操作期间遥控像失联。全域约百处
/// 同病，逐处改回调不禁用会漏，统一在这里守：记住最后一个
/// 真实落点，焦点掉到 scope 且该节点确因禁用不可聚焦时，
/// 等它恢复可用、且焦点仍悬空（用户没自行移走）就落回去。
/// 节点被拆（退页/关弹窗）或用户已落到别的真实节点时放弃，
/// 不抢焦；主动失焦（点空白收键盘）节点仍可聚焦，不介入。
class BusyFocusGuard extends StatefulWidget {
  const BusyFocusGuard({super.key, required this.child});
  final Widget child;

  @override
  State<BusyFocusGuard> createState() => _BusyFocusGuardState();
}

class _BusyFocusGuardState extends State<BusyFocusGuard> {
  FocusNode? _lastReal;
  Timer? _watch;
  int _watchTicks = 0;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_onFocusChange);
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_onFocusChange);
    _watch?.cancel();
    super.dispose();
  }

  void _onFocusChange() {
    final primary = FocusManager.instance.primaryFocus;
    if (primary != null && primary is! FocusScopeNode) {
      _lastReal = primary;
      _watch?.cancel();
      _watch = null;
      return;
    }
    final last = _lastReal;
    if (last == null || _watch != null) return;
    // 立即判一次、下一帧再判一次：禁用与焦点回落同帧发生，
    // 通知时节点可能已不可聚焦（直接守），也可能要等重建
    // 定型（下一帧守）；节点仍可聚焦说明主动失焦，不守。
    _maybeWatch(last);
    _nextFrame((_) {
      if (!mounted) return;
      _maybeWatch(last);
    });
  }

  void _maybeWatch(FocusNode last) {
    if (_watch != null) return;
    final now = FocusManager.instance.primaryFocus;
    if (now != null && now is! FocusScopeNode) return;
    if (!focusNodeAttached(last) || last.canRequestFocus) return;
    _watchTicks = 0;
    _watch = Timer.periodic(const Duration(milliseconds: 120), (_) {
      final primaryNow = FocusManager.instance.primaryFocus;
      if ((primaryNow != null && primaryNow is! FocusScopeNode) ||
          !focusNodeAttached(last) ||
          ++_watchTicks > 250) {
        _watch?.cancel();
        _watch = null;
        return;
      }
      if (last.canRequestFocus) {
        _watch?.cancel();
        _watch = null;
        traceFocus('busy-restore ${_focusLabel(last)}');
        last.requestFocus();
      }
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// 静止画面无新帧时 postFrame 永远不跑：登记后强制调度一帧。
void _nextFrame(FrameCallback callback) {
  WidgetsBinding.instance.addPostFrameCallback(callback);
  WidgetsBinding.instance.ensureVisualUpdate();
}

/// 几何遍历同步落焦：未接显式段表的页面方向键走最近邻，
/// 落点当场 requestFocus，不走 revealFocus 的「先滚、下一帧
/// 落焦」延迟链——延迟链带代际作废，连续按键互相作废只剩
/// 最后一次生效，真机表现为卡键迟滞。几何候选本就限定在
/// 视口内，滚动只作下一帧的补正（目标被裁边时带入视口），
/// 且焦点已移走就不滚，避免把页面拽回上一格。
void focusSync(
  FocusNode node, {
  ScrollPositionAlignmentPolicy? alignmentPolicy,
  double? alignment,
  Duration? duration,
  Curve? curve,
}) {
  traceFocus(
    '${_focusLabel(FocusManager.instance.primaryFocus)} -> '
    '${_focusLabel(node)} (sync)',
  );
  _focusIntentEpoch++;
  _recordIntended(node);
  node.requestFocus();
  final context = node.context;
  if (context == null || !context.mounted) return;
  _nextFrame((_) {
    if (!node.hasPrimaryFocus) return;
    final targetContext = node.context;
    if (targetContext == null || !targetContext.mounted) return;
    final box = targetContext.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return;
    final scrollable = Scrollable.maybeOf(targetContext);
    // 滚动阈值：目标只被裁边小半（出界不超过自身半宽/半高）
    // 就不动——下一帧 ensureVisible 触发 sliver 重建可能把刚
    // 聚焦的节点 detach，正是延迟落焦要避开的问题；出界超过
    // 半行才滚带入视口。
    final rect = box.localToGlobal(Offset.zero) & box.size;
    final viewportBox = scrollable?.context.findRenderObject();
    final viewport = viewportBox is RenderBox && viewportBox.hasSize
        ? viewportBox.localToGlobal(Offset.zero) & viewportBox.size
        : Offset.zero &
              (View.of(targetContext).physicalSize /
                  View.of(targetContext).devicePixelRatio);
    final overflowX = math.max(
      viewport.left - rect.left,
      rect.right - viewport.right,
    );
    final overflowY = math.max(
      viewport.top - rect.top,
      rect.bottom - viewport.bottom,
    );
    if (overflowX <= rect.width / 2 && overflowY <= rect.height / 2) {
      return;
    }
    if (scrollable == null) {
      box.showOnScreen(rect: (Offset.zero & box.size).inflate(16));
    } else {
      scrollable.position.ensureVisible(
        box,
        alignment: alignment ?? 0,
        alignmentPolicy:
            alignmentPolicy ?? ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        duration: duration ?? Duration.zero,
        curve: curve ?? Curves.ease,
      );
    }
  });
}

/// 保证可见再落焦（借鉴 THL remote_target 机制，自行实现）：
/// 目标已构建时先只滚最近的滚动祖先把目标带入视口（不连带
/// 滚外层竖向列表，右键不让整页纵向跳动），下一帧再请求
/// 焦点——同帧先落焦再 jumpTo 会触发 sliver 重建把刚聚焦的
/// 节点 detach，焦点回落上一格（分类下键进板块标题实证）；
/// 目标未构建（懒列表屏外）时不静默作废，下一帧重试，
/// 最多两帧，仍不在树上则交回调用方的段表处理。
void revealFocus(
  FocusNode node, {
  ScrollPositionAlignmentPolicy? alignmentPolicy,
  double? alignment,
  Duration? duration,
  Curve? curve,
  int attempt = 0,
  int? generation,
  VoidCallback? fallback,
  FocusChainToken? token,
  int? intentId,
}) {
  final chain = token ?? _pageFocusToken;
  // generation 为空才是新意图（内部重试带 generation 不算），
  // 递增全局代际让更早落焦的校验让位，并登记在途意图。
  if (generation == null) {
    _focusIntentEpoch++;
    _recordIntended(node);
  }
  final intent = intentId ?? ++_nextFocusIntentId;
  _activeFocusIntents.add(intent);
  final gen = generation ?? chain._next();
  if (!chain._valid(gen)) {
    _activeFocusIntents.remove(intent);
    return;
  }
  if (!focusNodeAttached(node)) {
    if (attempt < 2) {
      _nextFrame(
        (_) => revealFocus(
          node,
          alignmentPolicy: alignmentPolicy,
          alignment: alignment,
          duration: duration,
          curve: curve,
          attempt: attempt + 1,
          generation: gen,
          fallback: fallback,
          token: chain,
          intentId: intent,
        ),
      );
    } else {
      traceFocus('reveal-miss ${_focusLabel(node)}');
      _activeFocusIntents.remove(intent);
      // 目标始终不在树上：回调用方的本段 entry，不让焦点
      // 停在路由 scope 上整页按键失效。
      fallback?.call();
    }
    return;
  }
  final context = node.context!;
  traceFocus(
    '${_focusLabel(FocusManager.instance.primaryFocus)} -> '
    '${_focusLabel(node)}',
  );
  // 目标已完整在视口内、无需滚动时同步落焦：延迟一帧的
  // 链在连按方向键时每下都读到旧落点、互相作废，按五次
  // 才挪一格（Jordan 2026-12-18 实机反馈）。只有真要滚动
  // 带入视口时才走下面先滚、下一帧落焦，避开 sliver
  // 重建 detach 刚聚焦节点。
  final visibleBox = context.findRenderObject();
  if (visibleBox is RenderBox && visibleBox.attached && visibleBox.hasSize) {
    final rect = visibleBox.localToGlobal(Offset.zero) & visibleBox.size;
    final scrollable = Scrollable.maybeOf(context);
    final viewportBox = scrollable?.context.findRenderObject();
    final viewport = viewportBox is RenderBox && viewportBox.hasSize
        ? viewportBox.localToGlobal(Offset.zero) & viewportBox.size
        : Offset.zero &
              (View.of(context).physicalSize /
                  View.of(context).devicePixelRatio);
    if (viewport.contains(rect.topLeft) &&
        viewport.contains(rect.bottomRight)) {
      node.requestFocus();
      // 同步落焦也要校验：下一帧目标被重建移出树、焦点
      // 掉回 scope 时走 fallback，不停在路由 scope。
      final epochAtLanding = _focusIntentEpoch;
      _nextFrame((_) {
        _activeFocusIntents.remove(intent);
        if (!chain._valid(gen) || node.hasPrimaryFocus) return;
        if (epochAtLanding != _focusIntentEpoch) return;
        final primary = FocusManager.instance.primaryFocus;
        if (primary != null && primary is! FocusScopeNode) return;
        if (focusNodeAttached(node)) {
          node.requestFocus();
        } else {
          fallback?.call();
        }
      });
      return;
    }
  }
  // 第一段只滚不落焦。
  final box = context.findRenderObject();
  if (box is RenderBox && box.attached && box.hasSize) {
    final scrollable = Scrollable.maybeOf(context);
    if (scrollable == null) {
      box.showOnScreen(rect: (Offset.zero & box.size).inflate(16));
    } else {
      // 只滚最近的滚动祖先：横滑带右键只滚本行，网格下键只滚
      // 本页竖向列表，不连带外层一起跳。
      scrollable.position.ensureVisible(
        box,
        alignment: alignment ?? 0,
        alignmentPolicy:
            alignmentPolicy ?? ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        duration: duration ?? Duration.zero,
        curve: curve ?? Curves.ease,
      );
    }
  }
  // 第二段下一帧再落焦：滚动引起的重建已完成，节点不会刚
  // 聚焦就被 detach 回落上一格。代际号作废被新按键取代的链；
  // 目标若在这一帧被移出树，交回重试/miss 口径，不静默吞。
  _nextFrame((_) {
    if (!chain._valid(gen)) {
      _activeFocusIntents.remove(intent);
      return;
    }
    if (!focusNodeAttached(node)) {
      if (attempt < 2) {
        revealFocus(
          node,
          alignmentPolicy: alignmentPolicy,
          alignment: alignment,
          duration: duration,
          curve: curve,
          attempt: attempt + 1,
          generation: gen,
          fallback: fallback,
          token: chain,
          intentId: intent,
        );
      } else {
        traceFocus('reveal-miss ${_focusLabel(node)}');
        _activeFocusIntents.remove(intent);
        fallback?.call();
      }
      return;
    }
    node.requestFocus();
    // 记落焦时刻的全局意图代际：校验帧里代际没变，说明
    // 落焦后没有更新的落焦意图，此时焦点掉回 scope 只能是
    // 节点被重建错位 detach/reattach（同类型控件增删复用）
    // 或根本没落上，必须重试抢回本节点、不能放弃停在
    // _ModalScope；代际已变说明新链（哪怕另一个 token）
    // 已接管，旧校验让位，不抢回跳过新链的落点（如标题）。
    final epochAtLanding = _focusIntentEpoch;
    _nextFrame((_) {
      if (!chain._valid(gen) || node.hasPrimaryFocus) {
        _activeFocusIntents.remove(intent);
        return;
      }
      if (epochAtLanding != _focusIntentEpoch) {
        _activeFocusIntents.remove(intent);
        return;
      }
      final primary = FocusManager.instance.primaryFocus;
      if (primary != null && primary is! FocusScopeNode) {
        _activeFocusIntents.remove(intent);
        return;
      }
      // 别的落焦链还在途（如壳层恢复等目标构建）：它落焦
      // 后焦点自然恢复，本校验不抢回顶掉它的落点。
      if (_activeFocusIntents.length > 1) {
        _activeFocusIntents.remove(intent);
        return;
      }
      traceFocus('reveal-fallback ${_focusLabel(node)}');
      if (focusNodeAttached(node) && attempt < 2) {
        // 节点还在树上（错位复用后已 reattach）：先重试本
        // 节点，fallback 留给重试耗尽/节点真不在树时。
        revealFocus(
          node,
          alignmentPolicy: alignmentPolicy,
          alignment: alignment,
          duration: duration,
          curve: curve,
          attempt: attempt + 1,
          generation: gen,
          fallback: fallback,
          token: chain,
          intentId: intent,
        );
      } else if (fallback != null) {
        _activeFocusIntents.remove(intent);
        fallback();
      } else if (attempt < 2) {
        revealFocus(
          node,
          alignmentPolicy: alignmentPolicy,
          alignment: alignment,
          duration: duration,
          curve: curve,
          attempt: attempt + 1,
          generation: gen,
          token: chain,
          intentId: intent,
        );
      } else {
        traceFocus('reveal-miss ${_focusLabel(node)}');
        _activeFocusIntents.remove(intent);
      }
    });
  });
}

/// 先滚再落焦：目标不在构建树时先让宿主把该 index 滚进视口，
/// 随后按帧重试约 300ms，动画滚动（180ms）期间目标构建出来
/// 即落焦，不提前判 miss。滚动每 6 帧补发一次：一次半屏不够
/// 时继续滚，不再静默 miss 还吞键。代际号保证新按键立刻
/// 作废旧链，多条链不并发抢焦。
/// 横滑带/网格屏外目标统一走这里，不再 context==null 直接放弃
/// 还返回 handled 让下键像没反应。
void ensureFocus(
  FocusNode node, {
  VoidCallback? scrollIntoView,
  int attempt = 0,
  int? generation,
  VoidCallback? fallback,
  FocusChainToken? token,
  int? intentId,
}) {
  final chain = token ?? _pageFocusToken;
  if (generation == null) _focusIntentEpoch++;
  final intent = intentId ?? ++_nextFocusIntentId;
  _activeFocusIntents.add(intent);
  final gen = generation ?? chain._next();
  if (!chain._valid(gen)) {
    _activeFocusIntents.remove(intent);
    return;
  }
  if (focusNodeAttached(node)) {
    revealFocus(
      node,
      generation: gen,
      fallback: fallback,
      token: chain,
      intentId: intent,
    );
    return;
  }
  if (attempt >= 18) {
    traceFocus('ensure-miss ${_focusLabel(node)}');
    _activeFocusIntents.remove(intent);
    fallback?.call();
    return;
  }
  if (attempt % 6 == 0) scrollIntoView?.call();
  _nextFrame(
    (_) => ensureFocus(
      node,
      scrollIntoView: scrollIntoView,
      attempt: attempt + 1,
      generation: gen,
      fallback: fallback,
      token: chain,
      intentId: intent,
    ),
  );
}

/// 本页路由已被弹窗/新页面盖住（不管是不是 PopupRoute：
/// showGeneralDialog、底部弹层、自定义 Overlay 路由都算）。
/// 页面段表此时必须让位，否则焦点还停在页面节点时方向键
/// 被页面表吃掉，弹层里按了没反应。
bool pageRouteCovered(BuildContext context) =>
    ModalRoute.of(context)?.isCurrent == false;

/// 显式焦点段标记：挂在已接段表的页面（首页/分类页）根部。
/// 段内方向键只走页面显式表，表里查不到就停住，不再回落
/// 几何最近邻穿透缝隙乱跳；未接段表的页面与弹窗不受影响，
/// 仍走最近邻，等各自段表接完再逐页挂标记。
///
/// 光靠遍历策略 return false 不够：那只表示本策略不移动，
/// 按键还会冒泡到上层 app 级策略/默认遍历，有机会把焦点
/// 移到段表之外。所以本组件同时挂一层吞键 Focus：页面
/// handler（内层）先接，handled 的不到这里；没被段表接住
/// 的方向键在这里 handled 停住，不再向上冒泡。本页被弹层
/// 盖住时让位（弹层内方向键照常遍历），输入框内光标移动
/// 也不吞。
class ExplicitFocusScope extends StatelessWidget {
  const ExplicitFocusScope({super.key, required this.child});

  final Widget child;

  static bool of(BuildContext? context) =>
      context?.getInheritedWidgetOfExactType<_ExplicitFocusMarker>() != null;

  @override
  Widget build(BuildContext context) => _ExplicitFocusMarker(
    child: Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (node, event) {
        if (event is KeyUpEvent) return KeyEventResult.ignored;
        final key = event.logicalKey;
        if (key != LogicalKeyboardKey.arrowUp &&
            key != LogicalKeyboardKey.arrowDown &&
            key != LogicalKeyboardKey.arrowLeft &&
            key != LogicalKeyboardKey.arrowRight) {
          return KeyEventResult.ignored;
        }
        if (pageRouteCovered(context) || textFieldKeepsKey(key)) {
          return KeyEventResult.ignored;
        }
        traceFocus(
          'explicit-stop '
          '${_focusLabel(FocusManager.instance.primaryFocus)} $key',
        );
        return KeyEventResult.handled;
      },
      child: child,
    ),
  );
}

class _ExplicitFocusMarker extends InheritedWidget {
  const _ExplicitFocusMarker({required super.child});

  @override
  bool updateShouldNotify(_ExplicitFocusMarker oldWidget) => false;
}

/// 选项组进组落点标记（opt-in）：包住一排/一团单选 chip
/// （如弹幕颜色/合并/显示区域）。上/下键从组外进入时不落
/// 几何最近的那个 chip（常是首个/左上角，与当前值无关），
/// 改落组内 `Semantics(selected: true)` 的当前值 chip；
/// 组内上下移动、左右键进出组都不重定向，逐格走原样。
/// 没挂标记的区域完全不受影响。
class FocusEntryGroup extends InheritedWidget {
  const FocusEntryGroup({super.key, required super.child});

  @override
  bool updateShouldNotify(FocusEntryGroup oldWidget) => false;
}

/// 节点所属的最近 [FocusEntryGroup] 元素；不在组内返回 null。
Element? _entryGroupOf(FocusNode node) {
  final context = node.context;
  if (context == null) return null;
  Element? group;
  context.visitAncestorElements((element) {
    if (element.widget is FocusEntryGroup) {
      group = element;
      return false;
    }
    return true;
  });
  return group;
}

/// 节点在 [group] 内是否带 selected 语义（当前值 chip）：
/// 只认组内那层 Semantics，组外的 selected 祖先不算。
bool _selectedInEntryGroup(FocusNode node, Element group) {
  final context = node.context;
  if (context == null) return false;
  var selected = false;
  context.visitAncestorElements((element) {
    if (identical(element, group)) return false;
    final widget = element.widget;
    if (widget is Semantics && widget.properties.selected == true) {
      selected = true;
      return false;
    }
    return true;
  });
  return selected;
}

/// 上/下进组重定向：几何落点 [best] 在某个 [FocusEntryGroup]
/// 内、且当前焦点不在同一组时，改落组内当前值（selected
/// 语义）后代；组内无当前值/当前值不可达时保持几何落点，
/// 不把人晾在组外。左右键不走这里（调用方已过滤）。
FocusNode _redirectEntryGroup(
  FocusNode current,
  FocusNode best,
  FocusScopeNode scope,
  bool Function(FocusNode node)? accept,
) {
  final group = _entryGroupOf(best);
  if (group == null || identical(_entryGroupOf(current), group)) return best;
  for (final node in scope.traversalDescendants) {
    if (node is FocusScopeNode ||
        !node.canRequestFocus ||
        node.skipTraversal ||
        (accept != null && !accept(node))) {
      continue;
    }
    final context = node.context;
    if (context == null || !context.mounted) continue;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) continue;
    var hidden = false;
    context.visitAncestorElements((element) {
      final widget = element.widget;
      if ((widget is ExcludeFocus && widget.excluding) ||
          (widget is Offstage && widget.offstage) ||
          (widget is Visibility && !widget.visible)) {
        hidden = true;
        return false;
      }
      return true;
    });
    if (hidden) continue;
    if (!identical(_entryGroupOf(node), group)) continue;
    if (_selectedInEntryGroup(node, group)) return node;
  }
  return best;
}

/// 内容区首个可焦点项落焦：壳层进内容恢复链超时（entry
/// 18 帧没构建出来）时用，不停在顶栏让用户以为按下没反应。
/// 只在 [context] 子树（当前 tab 的 Navigator）里找真实
/// 可见的节点，按行（top 容差）从上到下、行内从左到右取
/// 第一个；[exclude] 里的壳层导航钮不算内容。视口内无
/// 候选（列表已滚走、源海报被回收/重排）时退内容区已
/// 构建首项并滚入视口落焦，绝不因屏外就返回 false 让
/// 调用方退回侧栏（豆包 P1-3）；子树里真没有可落点才
/// 返回 false。
bool focusFirstInContent(
  BuildContext context, {
  Set<FocusNode> exclude = const {},
}) {
  final scope = FocusScope.of(context);
  final candidates = <(Rect, FocusNode)>[];
  final offscreen = <(Rect, FocusNode)>[];
  for (final node in scope.traversalDescendants) {
    if (node is FocusScopeNode ||
        !node.canRequestFocus ||
        node.skipTraversal ||
        exclude.contains(node)) {
      continue;
    }
    final nodeContext = node.context;
    if (nodeContext == null || !nodeContext.mounted) continue;
    // 只认本子树内的节点，别把壳层/其它 tab 的钮算进来。
    var inside = false;
    nodeContext.visitAncestorElements((element) {
      if (element == context) {
        inside = true;
        return false;
      }
      return true;
    });
    if (!inside) continue;
    final route = ModalRoute.of(nodeContext);
    if (route != null && !route.isCurrent) continue;
    var hidden = false;
    nodeContext.visitAncestorElements((element) {
      final widget = element.widget;
      if ((widget is ExcludeFocus && widget.excluding) ||
          (widget is Offstage && widget.offstage) ||
          (widget is Visibility && !widget.visible)) {
        hidden = true;
        return false;
      }
      return true;
    });
    if (hidden) continue;
    final box = nodeContext.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) continue;
    if (box.size.isEmpty) continue;
    final rect = box.localToGlobal(Offset.zero) & box.size;
    final view = View.of(nodeContext);
    final viewport = Offset.zero & (view.physicalSize / view.devicePixelRatio);
    if (rect.width > viewport.width * .9 &&
        rect.height > viewport.height * .9) {
      continue;
    }
    (rect.overlaps(viewport.inflate(4)) ? candidates : offscreen).add((
      rect,
      node,
    ));
  }
  final pool = candidates.isNotEmpty ? candidates : offscreen;
  if (pool.isEmpty) return false;
  pool.sort((a, b) {
    final rowA = (a.$1.top / 24).floor();
    final rowB = (b.$1.top / 24).floor();
    if (rowA != rowB) return rowA.compareTo(rowB);
    return a.$1.left.compareTo(b.$1.left);
  });
  traceFocus('entry-fallback-first ${_focusLabel(pool.first.$2)}');
  _focusIntentEpoch++;
  if (candidates.isNotEmpty) {
    pool.first.$2.requestFocus();
  } else {
    // 屏外首项先滚再落焦（revealFocus 两段），落点可见。
    revealFocus(pool.first.$2);
  }
  return true;
}

bool _explicitOnly(FocusNode node) {
  final context = node.context;
  if (context == null) return false;
  // 弹层是独立路由（不限 PopupRoute），方向键仍需遍历钮组；
  // 本页被盖住时页面段表让位，不能把弹层焦点困死或抢键。
  if (pageRouteCovered(context)) return false;
  return ExplicitFocusScope.of(context);
}

/// 方向键最近邻遍历：上下左右落到几何上最近的控件。
///
/// Flutter 默认方向算法按「带」分组打分，宽控件（顶栏搜索框）
/// 会抢走同行相邻胶囊的右键——分类行焦点在「推荐」按右跳到
/// 上方搜索框，而不是右边的「全部」。遥控口径就是最近一个：
/// 主轴间隙 + 横轴错位加权，同行相邻必然胜过跨行远控件，
/// 网格里同列正下方胜过斜下方。Tab 顺序仍走父类
/// （ReadingOrder / Ordered），只换方向键落点。
bool focusNearestInDirection(
  FocusNode current,
  TraversalDirection direction,
  TraversalRequestFocusCallback? requestFocusCallback, {
  bool Function(FocusNode node)? accept,

  /// 候选与视口相交的放宽量。默认只认屏内，防跳到屏外页；
  /// 设置详情这类单列长页要放宽一截：下一项隔着卡片间距/
  /// 小节标题刚出屏底时仍是正确落点，落焦后 focusSync
  /// 会滚动带入。此前只放宽 4px，下键在卡片间隔处被过滤
  /// 卡死、下面的设置够不到（282 自审 P0）。
  double viewportMargin = 4,
}) {
  final currentContext = current.context;
  if (currentContext == null) return false;
  final currentBox = currentContext.findRenderObject();
  if (currentBox is! RenderBox || !currentBox.attached || !currentBox.hasSize) {
    return false;
  }
  final from = currentBox.localToGlobal(Offset.zero) & currentBox.size;
  final scope = current.nearestScope;
  if (scope == null) return false;
  FocusNode? best;
  var bestScore = double.infinity;
  for (final node in scope.traversalDescendants) {
    if (node == current ||
        node is FocusScopeNode ||
        !node.canRequestFocus ||
        node.skipTraversal ||
        (accept != null && !accept(node))) {
      continue;
    }
    final context = node.context;
    if (context == null || !context.mounted) continue;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) continue;
    var hidden = false;
    context.visitAncestorElements((element) {
      final widget = element.widget;
      if ((widget is ExcludeFocus && widget.excluding) ||
          (widget is Offstage && widget.offstage) ||
          (widget is Visibility && !widget.visible)) {
        hidden = true;
        return false;
      }
      return true;
    });
    if (hidden) continue;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) continue;
    if (box.size.isEmpty) continue;
    final rect = box.localToGlobal(Offset.zero) & box.size;
    // 分区候选集：屏外页（PageView 相邻页/Hero 屏外卡）与
    // 包住整屏的容器不参与竞争，否则焦点跳到看不见处或被
    // 大容器吞掉。只留与视口相交、尺寸小于视口九成的控件。
    final view = View.of(context);
    final viewport = Offset.zero & (view.physicalSize / view.devicePixelRatio);
    if (!rect.overlaps(viewport.inflate(viewportMargin))) continue;
    if (rect.width > viewport.width * .9 &&
        rect.height > viewport.height * .9) {
      continue;
    }
    // 主轴间隙：候选在方向一侧的边与当前边距离；负值是
    // 主轴投影重叠（错行排布），重叠过半的容器类候选排除，
    // 免得包住当前控件的大卡抢走相邻小控件。
    // 横轴错位：两矩形横轴投影的间隙，同行/同列为 0。
    final (primaryGap, crossGap, crossCenter) = switch (direction) {
      TraversalDirection.right => (
        rect.left - from.right,
        _axisGap(from.top, from.bottom, rect.top, rect.bottom),
        (rect.center.dy - from.center.dy).abs(),
      ),
      TraversalDirection.left => (
        from.left - rect.right,
        _axisGap(from.top, from.bottom, rect.top, rect.bottom),
        (rect.center.dy - from.center.dy).abs(),
      ),
      TraversalDirection.down => (
        rect.top - from.bottom,
        _axisGap(from.left, from.right, rect.left, rect.right),
        (rect.center.dx - from.center.dx).abs(),
      ),
      TraversalDirection.up => (
        from.top - rect.bottom,
        _axisGap(from.left, from.right, rect.left, rect.right),
        (rect.center.dx - from.center.dx).abs(),
      ),
    };
    final primarySize = switch (direction) {
      TraversalDirection.right ||
      TraversalDirection.left => math.min(from.width, rect.width),
      TraversalDirection.down ||
      TraversalDirection.up => math.min(from.height, rect.height),
    };
    if (primaryGap < -primarySize / 2) continue;
    // 中心必须在方向一侧，避免同行左侧宽控件被右键选中。
    final centerDelta = switch (direction) {
      TraversalDirection.right => rect.center.dx - from.center.dx,
      TraversalDirection.left => from.center.dx - rect.center.dx,
      TraversalDirection.down => rect.center.dy - from.center.dy,
      TraversalDirection.up => from.center.dy - rect.center.dy,
    };
    if (centerDelta <= 1) continue;
    // 分区优先：同行/同列（横轴投影重叠）先走完，边缘才
    // 跨行跨区。跨行候选加固定大罚分，保证分类行右键依次
    // 走相邻胶囊、走完才到搜索框；网格下键先同列正下方。
    final score =
        (crossGap > 0 ? 100000.0 : 0) +
        math.max(primaryGap, 0) +
        math.max(-primaryGap, 0) * 0.5 +
        crossGap * 4 +
        crossCenter * 0.1;
    if (score < bestScore) {
      bestScore = score;
      best = node;
    }
  }
  if (best == null) return false;
  // 上/下进选项组落当前值 chip（FocusEntryGroup opt-in）；
  // 左右逐格走不重定向，组内上下也不重定向。
  if (direction == TraversalDirection.up ||
      direction == TraversalDirection.down) {
    best = _redirectEntryGroup(current, best, scope, accept);
  }
  if (requestFocusCallback != null) {
    requestFocusCallback(best);
  } else {
    best.requestFocus();
  }
  return true;
}

double _axisGap(double aStart, double aEnd, double bStart, double bEnd) {
  if (bStart > aEnd) return bStart - aEnd;
  if (aStart > bEnd) return aStart - bEnd;
  return 0;
}

int _remotePageScrollGeneration = 0;

/// 方向键无候选时先滚再找：滚当前节点最近的竖向滚动祖先
/// 大半屏，下一帧用同一当前节点重试最近邻（新候选已构建/
/// 进视口）；一段仍找不到就同代际继续滚下一段（最多 8
/// 段，约 6 屏），直到找到候选或滚到边缘——下一项隔着
/// 纯展示长段/大卡片时一段大半屏够不着，此前直接滚回，
/// 远处项永远够不到。滚到底/顶或 8 段用完仍无候选才把
/// 当前焦点滚回视口。返回 false 表示无可滚/已到边缘，
/// 调用方按真边缘处理。整条链同一代际：连按新链递增代际
/// 作废旧链，不抢回旧落点；每段都查焦点已被用户/新链移
/// 走就不抢、也不滚回拽页面；当前节点滚动后被移出树则
/// 放弃，不落到无关节点。
bool _scrollPageAndRetry(
  FocusNode current,
  TraversalDirection direction,
  bool Function(FocusNode node) accept,
) {
  final context = current.context;
  if (context == null || !context.mounted) return false;
  final scrollable = Scrollable.maybeOf(context);
  if (scrollable == null) return false;
  final position = scrollable.position;
  if (!position.hasContentDimensions || !position.hasViewportDimension) {
    return false;
  }

  // 下一段目标：已到边缘（目标与当前位置差不足 1）返回
  // null。viewportDimension 每段重读，滚动中途视口尺寸
  // 变化（旋转/形态切换）也按新尺寸走。
  double? nextTarget() {
    if (!position.hasContentDimensions || !position.hasViewportDimension) {
      return null;
    }
    final step = position.viewportDimension * 0.75;
    final target = direction == TraversalDirection.down
        ? math.min(position.pixels + step, position.maxScrollExtent)
        : math.max(position.pixels - step, position.minScrollExtent);
    return (target - position.pixels).abs() < 1 ? null : target;
  }

  if (nextTarget() == null) return false;
  final generation = ++_remotePageScrollGeneration;

  void attempt(int segment) {
    final target = nextTarget();
    if (target == null) {
      // 已滚到边缘仍无候选：把当前焦点滚回视口，不让焦点
      // 环停在屏外——滚动已发生、焦点没动，用户看不见环、
      // 四方向像全死。
      _ensureNodeVisible(current, direction);
      return;
    }
    traceFocus('remote-scroll-retry $direction #$segment -> $target');
    position.jumpTo(target);
    _nextFrame((_) {
      if (generation != _remotePageScrollGeneration) return;
      if (!focusNodeAttached(current)) return;
      // 焦点已被用户/新链移走就不抢，也不继续滚页面。
      final primary = FocusManager.instance.primaryFocus;
      if (intendedFocusNode() != current &&
          primary != current &&
          primary != null &&
          primary is! FocusScopeNode) {
        return;
      }
      final moved = focusNearestInDirection(
        current,
        direction,
        focusSync,
        accept: accept,
        viewportMargin: 240,
      );
      if (moved) return;
      if (segment < 8) {
        attempt(segment + 1);
      } else {
        // 8 段用完仍无候选（纯展示超长段）：滚回当前焦点，
        // 不把环留在屏外。
        _ensureNodeVisible(current, direction);
      }
    });
  }

  attempt(1);
  return true;
}

/// 把节点滚回其最近滚动祖先的视口：已完整可见就不动（近
/// 底部小滚后焦点仍在屏内时不回跳，屏内新内容照常看）；
/// 出界才滚，下滚失败对齐顶边（尽量多露下方内容）、上滚
/// 失败对齐底边。无滚动祖先时 showOnScreen 兜底。
void _ensureNodeVisible(FocusNode node, TraversalDirection direction) {
  if (!focusNodeAttached(node)) return;
  final context = node.context!;
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.attached || !box.hasSize) return;
  final scrollable = Scrollable.maybeOf(context);
  if (scrollable == null) {
    box.showOnScreen(rect: (Offset.zero & box.size).inflate(16));
    return;
  }
  final viewportBox = scrollable.context.findRenderObject();
  if (viewportBox is RenderBox && viewportBox.hasSize) {
    final rect = box.localToGlobal(Offset.zero) & box.size;
    final viewport = viewportBox.localToGlobal(Offset.zero) & viewportBox.size;
    if (rect.top >= viewport.top && rect.bottom <= viewport.bottom) {
      return;
    }
  }
  scrollable.position.ensureVisible(
    box,
    alignment: direction == TraversalDirection.down ? 0 : 1,
  );
}

/// 未接显式段表页面（追剧/历史/设置详情等）的遥控方向键：
/// 只在本页子树内按最近邻逐格移动，不依赖全局 Shortcuts
/// 是否被形态判定吞掉，也不串到侧栏/相邻 tab。左/上边缘
/// 交外层（回侧栏/顶栏），其余边缘停住不乱跳。
KeyEventResult remotePageKey(
  BuildContext pageContext,
  KeyEvent event, {
  VoidCallback? onUpEdge,
  VoidCallback? onLeftEdge,
}) {
  if (event is KeyUpEvent) return KeyEventResult.ignored;
  final direction = switch (event.logicalKey) {
    LogicalKeyboardKey.arrowUp => TraversalDirection.up,
    LogicalKeyboardKey.arrowDown => TraversalDirection.down,
    LogicalKeyboardKey.arrowLeft => TraversalDirection.left,
    LogicalKeyboardKey.arrowRight => TraversalDirection.right,
    _ => null,
  };
  if (direction == null || textFieldKeepsKey(event.logicalKey)) {
    return KeyEventResult.ignored;
  }
  if (pageRouteCovered(pageContext)) return KeyEventResult.ignored;
  var current = intendedFocusNode() ?? FocusManager.instance.primaryFocus;
  if (current == null || current is FocusScopeNode) {
    return KeyEventResult.ignored;
  }
  bool inside(FocusNode node) {
    final nodeContext = node.context;
    if (nodeContext == null) return false;
    var found = false;
    nodeContext.visitAncestorElements((element) {
      if (element == pageContext) {
        found = true;
        return false;
      }
      return true;
    });
    return found;
  }

  if (!inside(current)) {
    // 意图在页外但真实焦点在页内：认真实焦点，不被陈旧意图劫持。
    final primary = FocusManager.instance.primaryFocus;
    if (primary == null || primary is FocusScopeNode || !inside(primary)) {
      return KeyEventResult.ignored;
    }
    current = primary;
  }
  final moved = focusNearestInDirection(
    current,
    direction,
    focusSync,
    accept: inside,
    // 单页长列表下一项常隔着卡片间距/小节标题刚出屏：
    // 放宽候选一截先落焦再滚入，不在间隔处卡死。
    viewportMargin: 240,
  );
  if (moved) return KeyEventResult.handled;
  // P0 兜底：放宽后仍无候选（下一项更远/懒列表未构建）
  // 时先滚大半屏、下一帧再找，不直接停住吞键。滚不动
  // （已到底/顶）才算真边缘，走下面出口/停住口径。
  if ((direction == TraversalDirection.down ||
          direction == TraversalDirection.up) &&
      _scrollPageAndRetry(current, direction, inside)) {
    return KeyEventResult.handled;
  }
  if (direction == TraversalDirection.left && onLeftEdge != null) {
    onLeftEdge();
    return KeyEventResult.handled;
  }
  if (direction == TraversalDirection.up && onUpEdge != null) {
    onUpEdge();
    return KeyEventResult.handled;
  }
  // 左边缘无出口时交壳层回侧栏；其余停住。
  return direction == TraversalDirection.left
      ? KeyEventResult.ignored
      : KeyEventResult.handled;
}

/// 全局方向遍历：Tab 走阅读序，方向键走最近邻。
/// 落焦回调写死同步的 focusSync，不再注入延迟两帧的
/// revealFocus：显式段表命中的按键由页面 handler 返回
/// handled、根本到不了这里；到这里的都是未接段表页面的
/// 几何遍历，必须当场落焦，连续按键不互相作废。
class NearestTraversalPolicy extends ReadingOrderTraversalPolicy {
  NearestTraversalPolicy() : super(requestFocusCallback: focusSync);

  @override
  bool inDirection(FocusNode currentNode, TraversalDirection direction) {
    // 显式段内拆掉几何回退：查不到就停住（返回 false 交
    // 上层 ignored），跳跃点不再换个位置继续乱跑。
    if (_explicitOnly(currentNode)) {
      traceFocus('explicit-stop ${_focusLabel(currentNode)} $direction');
      return false;
    }
    return focusNearestInDirection(
          currentNode,
          direction,
          requestFocusCallback,
        ) ||
        super.inDirection(currentNode, direction);
  }
}

/// 侧栏等显式顺序组：Tab 走 NumericFocusOrder，方向键走最近邻，
/// 与全局口径一致，不再由默认算法跨行乱跳。
class OrderedNearestTraversalPolicy extends OrderedTraversalPolicy {
  OrderedNearestTraversalPolicy() : super(requestFocusCallback: focusSync);

  @override
  bool inDirection(FocusNode currentNode, TraversalDirection direction) {
    if (_explicitOnly(currentNode)) {
      traceFocus('explicit-stop ${_focusLabel(currentNode)} $direction');
      return false;
    }
    return focusNearestInDirection(
          currentNode,
          direction,
          requestFocusCallback,
        ) ||
        super.inDirection(currentNode, direction);
  }
}

class FocusOutlineScrollBehavior extends MaterialScrollBehavior {
  const FocusOutlineScrollBehavior();

  /// 314 PC 鼠标拖拽滚动：Material 默认 dragDevices 不含 mouse，
  /// Windows 上分类胶囊行/横滑带/竖向列表鼠标点住拖不动，
  /// 只能键盘方向键。补 mouse 后全端滚动区可鼠标拖；
  /// 手机无鼠标、TV 遥控不走指针，均不受影响。点按与拖拽
  /// 由手势竞技场按 slop 分流，单击胶囊/卡片照常。
  @override
  Set<PointerDeviceKind> get dragDevices => {
    ...super.dragDevices,
    PointerDeviceKind.mouse,
  };

  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    final indicator = super.buildOverscrollIndicator(context, child, details);
    if (axisDirectionToAxis(details.direction) != Axis.vertical) {
      return indicator;
    }
    final television =
        context.getInheritedWidgetOfExactType<AppScope>()?.television ?? false;
    if (!television &&
        FocusManager.instance.highlightMode == FocusHighlightMode.touch) {
      return indicator;
    }
    return FocusOutlineLayer(child: indicator);
  }
}

class _OutlineScope extends InheritedWidget {
  const _OutlineScope({
    required this.shown,
    required this.area,
    required super.child,
  });
  final ValueNotifier<_Outline?> shown;
  final BuildContext area;

  @override
  bool updateShouldNotify(_OutlineScope oldWidget) =>
      shown != oldWidget.shown || area != oldWidget.area;
}

class FocusOutlineLayer extends StatefulWidget {
  const FocusOutlineLayer({super.key, required this.child});
  final Widget child;

  @override
  State<FocusOutlineLayer> createState() => _FocusOutlineLayerState();
}

class _FocusOutlineLayerState extends State<FocusOutlineLayer> {
  final _shown = ValueNotifier<_Outline?>(null);

  @override
  Widget build(BuildContext context) => _OutlineScope(
    shown: _shown,
    area: context,
    child: ClipRect(
      child: Stack(
        alignment: Alignment.topLeft,
        fit: StackFit.passthrough,
        children: [
          widget.child,
          ValueListenableBuilder(
            valueListenable: _shown,
            builder: (context, outline, _) => switch (outline) {
              final outline? => Positioned(
                left: 0,
                top: 0,
                child: IgnorePointer(
                  child: CompositedTransformFollower(
                    link: outline.link,
                    showWhenUnlinked: false,
                    child: CustomPaint(painter: _OutlinePainter(outline)),
                  ),
                ),
              ),
              null => const SizedBox.shrink(),
            },
          ),
        ],
      ),
    ),
  );
}

class _OutlinePainter extends CustomPainter {
  _OutlinePainter(this.outline)
    : super(repaint: Listenable.merge([_outlineLayout, _outlineMoving]));
  final _Outline outline;

  @override
  void paint(Canvas canvas, Size size) {
    final leader = outline.link.leaderSize;
    if (leader == null || _outlineMoving.value) return;
    final inset = outline.spread - 1.5;
    final rect = (Offset.zero & leader).inflate(inset);
    final radius = Radius.circular(outline.radius + inset);
    // 白色细边 2dp + 1dp 黑色伴随边，浅色海报上也看得见。
    // stroke 已按 density 钳最小物理宽（见 FocusOutline
    // build）：低 density 720p 盒子边宽不缩没。
    canvas
      ..drawRRect(
        RRect.fromRectAndRadius(rect.inflate(1.5), radius),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = outline.stroke + 1
          ..color = const Color(0x99000000),
      )
      ..drawRRect(
        RRect.fromRectAndRadius(rect, radius),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = outline.stroke
          ..color = outline.color,
      );
  }

  @override
  bool shouldRepaint(_OutlinePainter oldDelegate) =>
      oldDelegate.outline != outline;
}

class FocusOutlineMotion extends StatefulWidget {
  const FocusOutlineMotion({super.key, required this.child});
  final Widget child;

  @override
  State<FocusOutlineMotion> createState() => _FocusOutlineMotionState();
}

class _FocusOutlineMotionState extends State<FocusOutlineMotion>
    with SingleTickerProviderStateMixin {
  late final _motion =
      AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 150),
      )..addStatusListener((status) {
        if (status == AnimationStatus.completed) _outlineMoving.value = false;
      });
  _FocusOutlineState? _target;
  _Ring? _from;
  _Ring? _drawn;
  bool _syncing = false;
  bool _sampling = false;
  bool _television = false;

  @override
  void initState() {
    super.initState();
    _focusedOutline.addListener(_scheduleSync);
  }

  @override
  void dispose() {
    _focusedOutline.removeListener(_scheduleSync);
    _motion.dispose();
    if (_outlineMoving.value) _outlineMoving.value = false;
    super.dispose();
  }

  _Ring? _current() {
    final root = context.findRenderObject();
    if (root is! RenderBox) return null;
    final to = _target?._ring(root);
    if (!_motion.isAnimating) return to;
    final from = _from;
    if (to == null || from == null) return null;
    return _lerpRing(from, to, Curves.easeOutCubic.transform(_motion.value));
  }

  void _scheduleSync() {
    if (_syncing) return;
    _syncing = true;
    scheduleMicrotask(_sync);
  }

  void _sync() {
    _syncing = false;
    final next = _focusedOutline.value;
    if (!mounted || next == _target) return;
    final previous = _target;
    final from = _drawn;
    _target = next;
    _drawn = null;
    _track();
    if (next == null ||
        from == null ||
        !_television ||
        previous?._route != next._route) {
      _motion.stop();
      _outlineMoving.value = false;
      return;
    }
    _from = from;
    _outlineMoving.value = true;
    _motion.forward(from: 0);
    // Ticker 被关（后台路由/offstage）时动画永不完成，静态描边
    // 会被永久抑制；超时强制复位，焦点环必须回来。
    Timer(const Duration(milliseconds: 300), () {
      if (!_motion.isAnimating) _outlineMoving.value = false;
    });
  }

  void _track() {
    if (_sampling || _target == null) return;
    _sampling = true;
    WidgetsBinding.instance.addPostFrameCallback(_sample);
  }

  void _sample(Duration _) {
    _sampling = false;
    final target = _target;
    if (!mounted || target == null) return;
    if (_motion.isAnimating || target._outline != null) {
      _drawn = _current() ?? _drawn;
    }
    _track();
  }

  @override
  Widget build(BuildContext context) {
    _television = AppScope.televisionOf(context);
    return Stack(
      alignment: Alignment.topLeft,
      fit: StackFit.passthrough,
      children: [
        widget.child,
        Positioned.fill(
          child: IgnorePointer(
            child: CustomPaint(painter: _MotionPainter(this)),
          ),
        ),
      ],
    );
  }
}

class _MotionPainter extends CustomPainter {
  _MotionPainter(this.motion)
    : super(repaint: Listenable.merge([motion._motion, _outlineMoving]));
  final _FocusOutlineMotionState motion;

  @override
  void paint(Canvas canvas, Size size) {
    if (!motion._motion.isAnimating) return;
    final ring = motion._current();
    if (ring == null) return;
    canvas
      ..save()
      ..clipRect(ring.clip)
      ..drawRRect(
        RRect.fromRectAndRadius(
          ring.rect.inflate(1.5),
          Radius.circular(ring.radius + 1.5),
        ),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = ring.stroke + 1
          ..color = const Color(0x99000000),
      )
      ..drawRRect(
        RRect.fromRectAndRadius(ring.rect, Radius.circular(ring.radius)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = ring.stroke
          ..color = ring.color,
      )
      ..restore();
  }

  @override
  bool shouldRepaint(_MotionPainter oldDelegate) =>
      oldDelegate.motion != motion;
}

class _LayoutProbe extends SingleChildRenderObjectWidget {
  const _LayoutProbe({required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderLayoutProbe();
}

class _RenderLayoutProbe extends RenderProxyBox {
  @override
  void performLayout() {
    super.performLayout();
    _outlineLayout.value = size;
  }
}

class FocusOutline extends StatefulWidget {
  const FocusOutline({
    super.key,
    required this.visible,
    required this.radius,
    required this.child,
    this.offset = 3,
  });
  final bool visible;
  final double radius;
  final Widget child;
  final double offset;

  @override
  State<FocusOutline> createState() => _FocusOutlineState();
}

class _FocusOutlineState extends State<FocusOutline> {
  LayerLink? _link;
  GlobalKey? _child;
  _Outline? _outline;
  ValueNotifier<_Outline?>? _shown;
  BuildContext? _area;
  ModalRoute<Object?>? _route;
  Color _color = Colors.transparent;
  bool _active = true;
  bool _published = false;

  @override
  void activate() {
    super.activate();
    _active = true;
  }

  @override
  void deactivate() {
    _active = false;
    // 移出树（条件插入错位复用/GlobalKey 搬家/懒列表回收）
    // 即撤下已发布描边，不等 dispose：否则描边层里留着
    // 旧 link，leader 被新控件复用时残留白边画到别人身上
    // （305 下载页批量筛选图标残留）。_outline 清空让
    // reactivate 后 build 重新发布，不丢真焦点描边。
    if (_published) {
      _outline = null;
      _publish();
    }
    super.deactivate();
  }

  void _ensureTracking(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<_OutlineScope>();
    _shown = scope?.shown;
    _area = scope?.area;
    _route = ModalRoute.of(context);
    _link ??= LayerLink();
    _child ??= GlobalKey();
  }

  @override
  void dispose() {
    if (_published) {
      _outline = null;
      _publish();
    }
    super.dispose();
  }

  void _publish() {
    final shown = _shown;
    final link = _link;
    if (shown == null || link == null) return;
    _published = _outline != null;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_outline case final outline? when mounted) {
        shown.value = outline;
        _focusedOutline.value = this;
        // 首帧 leader 尺寸可能还没就绪、描边画了个空：
        // 强制再出一帧重画，不等用户按方向键才显形
        // （进历史页首帧白边不显、右键才显残留）。
        WidgetsBinding.instance.ensureVisualUpdate();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _outline == outline) {
            shown.value = null;
            shown.value = outline;
            WidgetsBinding.instance.ensureVisualUpdate();
          }
        });
      } else {
        if (shown.value?.link == link) shown.value = null;
        if (_focusedOutline.value == this) _focusedOutline.value = null;
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  _Ring? _ring(RenderBox root) {
    if (!mounted || !_active) return null;
    final box = _child?.currentContext?.findRenderObject();
    final area = _area?.findRenderObject();
    if (box is! RenderBox ||
        area is! RenderBox ||
        !box.attached ||
        !area.attached ||
        !box.hasSize ||
        !area.hasSize) {
      return null;
    }
    final inset = widget.offset + 1.5;
    final local = (Offset.zero & box.size).inflate(inset);
    final rect = MatrixUtils.transformRect(box.getTransformTo(root), local);
    final scale = rect.width / local.width;
    return (
      rect: rect,
      radius: math.min((widget.radius + inset) * scale, rect.shortestSide / 2),
      stroke: math.max(2 * scale, 2 / View.of(context).devicePixelRatio),
      clip: MatrixUtils.transformRect(
        area.getTransformTo(root),
        Offset.zero & area.size,
      ),
      color: _color,
    );
  }

  @override
  Widget build(BuildContext context) {
    // 结构常驻：非 TV 不可见时裸返回、可见才包 KeyedSubtree
    // 会让子树换父重挂销毁裸 InkWell 焦点节点（同 FocusRing）。
    _ensureTracking(context);
    _color = Colors.white;
    // 焦点白边最小物理宽 2px：density<1 时逻辑边宽放大
    // 补足（720p 低密度盒子不缩没），density>=1 保持
    // 2dp 细边不随分辨率变粗。
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final _Outline? outline = widget.visible
        ? (
            link: _link!,
            radius: widget.radius,
            spread: widget.offset + 3,
            color: _color,
            stroke: math.max(2.0, 2.0 / dpr),
          )
        : null;
    if (outline != _outline) {
      _outline = outline;
      _publish();
    }
    final child = KeyedSubtree(key: _child!, child: widget.child);
    return CompositedTransformTarget(
      link: _link!,
      child: _LayoutProbe(child: child),
    );
  }
}

class FocusRing extends StatefulWidget {
  const FocusRing({
    super.key,
    required this.radius,
    required this.child,
    this.offset = 3,
    this.scale = 1.05,
  });
  final double radius;
  final Widget child;
  final double offset;
  final double scale;

  @override
  State<FocusRing> createState() => _FocusRingState();
}

class _FocusRingState extends State<FocusRing> {
  bool _focused = false;

  /// 包裹层自己的节点（不抢焦、不进遍历）：_focused 以它
  /// 实际 hasFocus 为准自愈。条件插入/删除让同类型
  /// FocusRing 按位置错位复用时，state 会带着上一位置的
  /// _focused=true 套到邻居控件上（305 下载页进批量头部
  /// 插入全选钮，批量钮的描边残留在筛选图标上、与任务行
  /// 真焦点双描边），且错位后 onFocusChange 不一定补发。
  final _node = FocusNode(
    debugLabel: 'focus-ring',
    canRequestFocus: false,
    skipTraversal: true,
  );
  var _syncScheduled = false;

  @override
  void initState() {
    super.initState();
    // highlightMode 翻转（切电视形态/首帧 strategy 落地）不触发
    // 焦点变化，不监听的话初始焦点要等按一次方向键才显形；
    // 焦点移动时顺带按实际 hasFocus 校正错位残留。
    FocusManager.instance.addListener(_syncFocused);
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_syncFocused);
    _node.dispose();
    super.dispose();
  }

  /// 上次 build 实际画出的可见态：全局焦点广播每次都到
  /// 每个 FocusRing，只有焦点真变或 highlightMode 翻转
  /// 让可见态变了才重建；仍聚焦且可见态不变时 build
  /// 产物与上帧完全相同（scale/描边都不变），跳过。
  /// 308 量化：TileFocus 同口径 20 格 5 次移焦 builder
  /// 40 次降到个位数，FocusRing 是全站 200+ 处同病。
  bool _visibleShown = false;

  void _syncFocused() {
    if (!mounted) return;
    final focused = _node.hasFocus;
    if (focused != _focused || focusVisible(focused) != _visibleShown) {
      setState(() => _focused = focused);
    }
  }

  @override
  Widget build(BuildContext context) {
    // 错位复用当帧 build 时子节点还没换完、hasFocus 可能
    // 仍是旧值；与缓存不一致就排一帧后校正，焦点不移动
    // 的纯结构变化（插入全选钮）也能消残留/补真描边。
    if (_node.hasFocus != _focused && !_syncScheduled) {
      _syncScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _syncScheduled = false;
        _syncFocused();
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    }
    final visible = focusVisible(_focused);
    _visibleShown = visible;
    // AnimatedScale 必须常驻：pad/模拟器非 TV 形态下按 visible
    // 条件插入包装层会让子树 element 换父重挂，裸 InkWell 的
    // 焦点节点被销毁、焦点掉回 scope，胶囊上方向键全死
    // （设置默认倍速 0.75× 卡死实证）。TV 因 television 恒真
    // 一直有包装层所以没暴露。
    final child = AnimatedScale(
      scale: visible ? widget.scale : 1,
      duration: const Duration(milliseconds: 120),
      child: FocusOutline(
        visible: visible,
        radius: widget.radius,
        offset: widget.offset,
        child: widget.child,
      ),
    );
    return Focus(
      focusNode: _node,
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (focused) {
        if (_focused != focused) setState(() => _focused = focused);
      },
      child: child,
    );
  }
}

class FocusPill extends StatefulWidget {
  const FocusPill({
    super.key,
    required this.focusNode,
    required this.selected,
    required this.textStyle,
    required this.child,
  });
  final FocusNode focusNode;
  final bool selected;
  final TextStyle? textStyle;
  final Widget child;

  @override
  State<FocusPill> createState() => _FocusPillState();
}

class _FocusPillState extends State<FocusPill> {
  /// 上次画出的可见态：原 ListenableBuilder 合并监听全局
  /// FocusManager，每次移焦全页每个胶囊都重建；只有本
  /// 胶囊可见态真变（得焦/失焦/highlightMode 翻转）才
  /// 重建，产物不变的广播直接跳过（308 流畅度）。
  bool _visibleShown = false;

  @override
  void initState() {
    super.initState();
    widget.focusNode.addListener(_changed);
    FocusManager.instance.addListener(_changed);
  }

  @override
  void didUpdateWidget(covariant FocusPill oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.focusNode, widget.focusNode)) {
      oldWidget.focusNode.removeListener(_changed);
      widget.focusNode.addListener(_changed);
      _changed();
    }
  }

  @override
  void dispose() {
    widget.focusNode.removeListener(_changed);
    FocusManager.instance.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    if (focusVisible(widget.focusNode.hasPrimaryFocus) != _visibleShown) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    const duration = Duration(milliseconds: 120);
    final colors = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final focused = focusVisible(widget.focusNode.hasPrimaryFocus);
    _visibleShown = focused;
    final selected = widget.selected;
    final style = DefaultTextStyle.of(context).style.merge(widget.textStyle);
    return AnimatedScale(
      scale: focused ? 1.05 : 1,
      duration: duration,
      child: AnimatedContainer(
        duration: duration,
        decoration: ShapeDecoration(
          shape: StadiumBorder(
            side: focused
                ? BorderSide(
                    color: dark ? Colors.black : Colors.white,
                    width: 2,
                  )
                : selected
                ? BorderSide(
                    color: dark ? V3.glassCardBorder : colors.outlineVariant,
                  )
                : BorderSide.none,
          ),
          // 聚焦（遥控停留）= 白胶囊黑字；选中未聚焦 = 玻璃底。
          color: focused
              ? (dark ? V3.pillWhite : colors.onSurface)
              : selected
              ? (dark ? V3.glassCard : colors.secondaryContainer)
              : Colors.transparent,
        ),
        child: Material(
          type: MaterialType.transparency,
          shape: const StadiumBorder(),
          clipBehavior: Clip.antiAlias,
          child: AnimatedDefaultTextStyle(
            duration: duration,
            style: style.copyWith(
              color: focused
                  ? (dark ? V3.onPillWhite : colors.surface)
                  : selected
                  ? (dark ? V3.textPrimary : colors.onSecondaryContainer)
                  : style.color,
            ),
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

class TileFocus extends StatefulWidget {
  const TileFocus({super.key, required this.builder, this.focusNode});
  final Widget Function(FocusNode focusNode) builder;

  /// 外部节点（调用方要程序化落焦时传，生命周期归调用方）。
  final FocusNode? focusNode;

  @override
  State<TileFocus> createState() => _TileFocusState();
}

class _TileFocusState extends State<TileFocus> {
  late final _focusNode = widget.focusNode ?? FocusNode();

  @override
  void initState() {
    super.initState();
    _focusNode.addListener(_changed);
    FocusManager.instance.addListener(_changed);
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_changed);
    _focusNode.removeListener(_changed);
    if (widget.focusNode == null) _focusNode.dispose();
    super.dispose();
  }

  /// 上次画出的焦点三元组：原实现全局广播每次移焦都
  /// 无条件 setState，同页每个 TileFocus 全重建一遍
  /// （308 实测 20 格 5 次移焦 builder 跑 40 次）。
  /// 本格焦点/可见态没变时产物不变，跳过重建；
  /// 后代得焦（hasFocus 变）仍照常重建不漏。
  (bool, bool, bool) _shown = (false, false, false);

  void _changed() {
    if (!mounted) return;
    final now = (
      _focusNode.hasFocus,
      _focusNode.hasPrimaryFocus,
      focusVisible(_focusNode.hasPrimaryFocus),
    );
    if (now != _shown) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    _shown = (
      _focusNode.hasFocus,
      _focusNode.hasPrimaryFocus,
      focusVisible(_focusNode.hasPrimaryFocus),
    );
    final tile = widget.builder(_focusNode);
    // 恒包 Theme+FocusOutline：条件包装同 FocusRing 病。
    return Theme(
      data: Theme.of(context).copyWith(focusColor: Colors.transparent),
      child: FocusOutline(
        visible: focusVisible(_focusNode.hasPrimaryFocus),
        radius: 20,
        offset: 3,
        child: tile,
      ),
    );
  }
}
