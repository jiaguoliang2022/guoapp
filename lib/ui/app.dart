import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import '../app_build.dart';
import '../app_device.dart';
import '../app_flavor.dart';
import '../app_language.dart';
import '../background_downloads.dart';
import '../background_playback.dart';
import '../boss_key.dart';
import '../content_translation.dart';
import '../core_bridge.dart';
import '../local_resources.dart'
    show
        isLocalConfigUrl,
        localResourceRootPaths,
        localScriptCopies,
        refreshLocalResources,
        scanContainsLocalScript,
        writeLocalResourceFile;
import '../local_store.dart';
import '../picture_in_picture.dart';
import '../remote/remote_protocol.dart'
    show ScriptAlreadyExists, preserveDisplayModeInBackup, scriptPushIsPython;
import '../remote/lan_merge.dart' show LanMergeOutcome;
import '../remote/remote_server.dart';
import '../sync/full_sync.dart';
import '../sync/record_merge.dart';
import '../theme_color.dart';
import '../window_title_bar.dart';
import 'app_scope.dart';
import 'cover_blur.dart';
import 'device_registration.dart';
import 'mine/vod_config_loader.dart';
import 'player/player_input.dart';
import 'shell/app_shell.dart';
import 'terms_page.dart';
import 'theme/app_theme.dart';
import 'theme/motion.dart';
import 'theme/system_color.dart';
import 'v3/v3_tokens.dart';
import 'users/unlock_page.dart';
import 'widgets/desktop_drop_import.dart';
import 'widgets/focus_ring.dart';

/// 纯遥控键：DPAD_CENTER 映射为 select，手柄 A 为
/// gameButtonA，遥控菜单键为 contextMenu。触摸设备产生
/// 不了这三个键，任何安卓设备上出现都证明是遥控环境——
/// 含模拟器里装手机包测 TV：模拟器有虚拟触摸屏，此前
/// 菜单键不在自救键里、方向/回车被触摸判据挡住，播放页
/// 一直停在平板形态，菜单键无效、底栏控件选不中
/// （Jordan 2026-12-19 雷电模拟器实测）。
@visibleForTesting
bool remoteConfirmKey(LogicalKeyboardKey key) =>
    key == LogicalKeyboardKey.select ||
    key == LogicalKeyboardKey.gameButtonA ||
    key == LogicalKeyboardKey.contextMenu;

final _arrowKeys = {
  LogicalKeyboardKey.arrowUp,
  LogicalKeyboardKey.arrowDown,
  LogicalKeyboardKey.arrowLeft,
  LogicalKeyboardKey.arrowRight,
};

/// 部分盒子/蓝牙遥控的 OK 发的是 ENTER（66）或小键盘回车
/// （160），不是 DPAD_CENTER——电视播放页的确认键集合一直
/// 含 enter/numpadEnter，自救漏掉它们，这类盒子误判平板后
/// 按 OK 永远切不回电视形态。但回车也是键盘键，必须加
/// 环境门槛（见 [remoteRescueKey]），不能无条件算遥控。
final _enterKeys = {
  LogicalKeyboardKey.enter,
  LogicalKeyboardKey.numpadEnter,
  // 空格型 OK 盒子同回车门槛自救。
  LogicalKeyboardKey.space,
};

/// 无触摸横屏大屏 = 盒子/投影的形态特征：手机/平板都有
/// 触摸屏，外接键盘按回车/方向键不会满足。尺寸门槛取
/// 640×360：720p 盒子密度 2 时逻辑尺寸只有 640×360，
/// 旧门槛 900×500 把这类盒子挡在自救外。
bool _remoteEnvironment({
  required bool touchscreen,
  required Size logicalSize,
}) =>
    !touchscreen &&
    logicalSize.width > logicalSize.height &&
    logicalSize.width >= 640 &&
    logicalSize.height >= 360;

/// 是否该键证明当前是遥控环境、需要从误判形态切回电视形态：
/// 纯遥控键在任何安卓设备上都算；回车/方向键只在
/// 无触摸横屏大屏（盒子）上算，且文本框聚焦时不算——
/// 正在打字按回车是提交、按方向键是移光标，不能把
/// 输入中的人切去电视形态。模拟器例外：它有虚拟触摸屏，
/// 但横屏下按方向/回车/空格就是在用键盘模拟遥控测 TV
/// （Jordan 定版双环境验收），同样切电视形态；竖屏模拟器
/// 测手机版不切。
@visibleForTesting
bool remoteRescueKey(
  LogicalKeyboardKey key, {
  required bool touchscreen,
  required Size logicalSize,
  bool textFieldFocused = false,
  bool emulator = false,
}) {
  if (remoteConfirmKey(key)) return true;
  if (textFieldFocused) return false;
  if (!_arrowKeys.contains(key) && !_enterKeys.contains(key)) return false;
  if (emulator) return logicalSize.width > logicalSize.height;
  return _remoteEnvironment(touchscreen: touchscreen, logicalSize: logicalSize);
}

final _focusKeys = {
  LogicalKeyboardKey.arrowUp,
  LogicalKeyboardKey.arrowDown,
  LogicalKeyboardKey.arrowLeft,
  LogicalKeyboardKey.arrowRight,
  LogicalKeyboardKey.enter,
  LogicalKeyboardKey.numpadEnter,
  LogicalKeyboardKey.space,
  LogicalKeyboardKey.select,
  LogicalKeyboardKey.gameButtonA,
};

/// 非电视形态是否吞掉焦点键：手机（触摸）与 PC（鼠标键盘）
/// 吞掉，避免焦点环乱跳、方向键抢滚动；安卓平板形态不吞——
/// 盒子误判成平板时遥控方向键/确认键至少能走焦点，不至于
/// 完全触发不了只能插鼠标。无触摸横屏大屏（盒子）即使
/// 误判成手机形态也不吞，自救切形态前遥控键先能走焦点。
/// 电视形态永不吞。
@visibleForTesting
bool shouldBlockFocusKey({
  required bool television,
  required bool desktop,
  required FormFactor? formFactor,
  required LogicalKeyboardKey key,
  required bool textFieldFocused,
  required bool keyboardControls,
  Size logicalSize = Size.zero,
  // 与 DuanjuApp/AppDevice 同口径：默认 false = 未知，不默认
  // 有触摸，否则调用方漏传时无触摸横屏大屏（盒子误判手机
  // 形态）的遥控键会被当真手机吞掉。
  bool touchscreen = false,
  // PC A 方案：方向键走 TV 段表、Tab 遍历，不吞。
  bool pcTvLayout = false,
}) {
  if (television || pcTvLayout) return false;
  if (key == LogicalKeyboardKey.tab) return true;
  if (!_focusKeys.contains(key)) return false;
  if (textFieldFocused || keyboardControls) return false;
  if (!desktop &&
      _remoteEnvironment(touchscreen: touchscreen, logicalSize: logicalSize)) {
    return false;
  }
  // 自动形态（formFactor 为 null）的大屏安卓实际是平板形态，
  // 同样放行，否则盒子自动判定下遥控还是被吞。
  final pad =
      formFactor == FormFactor.pad ||
      (formFactor == null && logicalSize.shortestSide >= 600);
  if (!desktop && pad) return false;
  // 大屏横屏（侧栏已显示的模拟器/盒子，逻辑尺寸如 960×540、
  // 最短边不足 600 被自动形态漏判）方向键也不能吞：吞了
  // 焦点纹丝不动、焦点环还不显形，用户体感就是遥控失灵
  // （Jordan 2026-12-18 实机反馈上下左右都动不了）。
  if (!desktop &&
      logicalSize.width >= 840 &&
      logicalSize.height >= 480 &&
      logicalSize.width > logicalSize.height) {
    return false;
  }
  return true;
}

class DuanjuApp extends StatefulWidget {
  const DuanjuApp({
    super.key,
    required this.repository,
    this.store,
    this.bootstrapError,
    this.onRetry,
    this.television = false,
    // 与 AppDevice 同口径：默认 false = 未知，不默认有触摸，
    // 否则探不到设备信息时遥控自救方向键判据被堵死。
    this.touchscreen = false,
    this.emulator = false,
    this.version = '',
  });
  final AppRepository repository;
  final LocalStore? store;
  final String? bootstrapError;
  final VoidCallback? onRetry;
  final bool television;
  final bool touchscreen;

  /// 安卓模拟器（雷电等）：有虚拟触摸屏，遥控自救的方向键
  /// 判据对它放行横屏键盘遥控，见 [remoteRescueKey]。
  final bool emulator;
  final String version;

  @override
  State<DuanjuApp> createState() => _DuanjuAppState();
}

class _DuanjuAppState extends State<DuanjuApp> with WidgetsBindingObserver {
  final _navigator = GlobalKey<NavigatorState>();
  final _dropImport = DesktopDropImportController();
  // 几何遍历同步落焦（策略内写死 focusSync）：显式段表命中
  // 的按键由页面 handler handled，未接段表页面走几何当场
  // 落焦，不再注入延迟两帧、带代际作废的 revealFocus，
  // 连续按键不互相作废卡键。
  final _traversalPolicy = NearestTraversalPolicy();
  GlobalKey<AppShellState>? _shell;
  int? _shellEpoch;
  Color? _systemColor;
  int? _profileEpoch;
  var _television = false;
  var _phone = false;

  /// 遥控自救：盒子被误判成平板/手机形态时，用户按下遥控
  /// 确认键（或无触摸横屏大屏上按回车/方向键）即证明这是
  /// 遥控环境，切回电视形态并持久化，不让他对着鼠标界面发呆。
  var _remoteRescued = false;
  FormFactor? _formFactor;

  /// PC A 方案版式是否生效（与 build 传 AppScope 同口径）。
  bool get _pcTvLayout {
    if (!desktopPlatform || (widget.store?.pcLegacyLayout ?? false)) {
      return false;
    }
    if (_formFactor == FormFactor.window) return true;
    if (_formFactor != null) return false;
    final view = WidgetsBinding.instance.platformDispatcher.implicitView;
    return view != null &&
        view.physicalSize.width / view.devicePixelRatio >= 600;
  }

  (Color, bool, bool, bool, bool)? _themeKey;
  CoverBlur? _coverBlur;
  (bool, int)? _coverBlurKey;
  late (ThemeData, ThemeData) _themes;
  final _backgroundPlayback = BackgroundPlaybackController();
  String? _syncedLanguage;
  DateTime? _lastEscapePopAt;
  (String, int)? _syncedIncognito;
  bool? _syncedTranslating;
  bool? _syncedHighlightTelevision;
  FocusNode? _lastRealFocus;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    FocusManager.instance
      ..addEarlyKeyEventHandler(_keyboardModality)
      ..addEarlyKeyEventHandler(_blockKeyboardFocus)
      ..addEarlyKeyEventHandler(_leaveTextField)
      ..addEarlyKeyEventHandler(_scrollPage)
      ..addLateKeyEventHandler(_escape);
    FocusManager.instance.addListener(_rememberFocus);
    // 遥控自救必须排在播放页的硬件键处理之前：平板/手机
    // 播放页把方向键当快进/音量、空格当暂停并 claim，
    // 只挂焦点 early handler 时自救永远轮不到，误判形态
    // 的盒子/模拟器在播放页按什么都切不回电视形态。
    // 本 handler 在 App 启动时最先注册，播放页后注册，
    // 硬件键按注册序分发，自救先行。
    HardwareKeyboard.instance.addHandler(_rescueRemoteHardwareKey);
    HardwareKeyboard.instance.addHandler(_windowMaximizeShortcut);
    _loadSystemColor();
  }

  /// 焦点记忆：记住最后一个真实落点，焦点丢失自救先回这里
  /// （详情返回原海报、弹窗关闭回调用钮的兜底），不再乱落
  /// 第一个控件/菜单钮。
  void _rememberFocus() {
    final node = FocusManager.instance.primaryFocus;
    if (node != null && node is! FocusScopeNode) _lastRealFocus = node;
  }

  @override
  void dispose() {
    _backgroundPlayback.dispose();
    FocusManager.instance.removeListener(_rememberFocus);
    HardwareKeyboard.instance.removeHandler(_rescueRemoteHardwareKey);
    HardwareKeyboard.instance.removeHandler(_windowMaximizeShortcut);
    FocusManager.instance
      ..removeEarlyKeyEventHandler(_keyboardModality)
      ..removeEarlyKeyEventHandler(_blockKeyboardFocus)
      ..removeEarlyKeyEventHandler(_leaveTextField)
      ..removeEarlyKeyEventHandler(_scrollPage)
      ..removeLateKeyEventHandler(_escape);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _backgroundPlayback.syncAppLifecycle(state);
    if (state == AppLifecycleState.resumed) {
      _loadSystemColor();
    }
  }

  @override
  void didChangeLocales(List<Locale>? locales) => setState(() {});

  void _rebuildAll() {
    void rebuild(Element element) {
      element.markNeedsBuild();
      element.visitChildren(rebuild);
    }

    if (mounted) (context as Element).visitChildren(rebuild);
  }

  Future<void> _loadSystemColor() async {
    final color = await readSystemColor();
    if (mounted && color != _systemColor) {
      setState(() => _systemColor = color);
    }
  }

  /// 壳层导航钮判定（侧栏 nav-/side-、顶功能区 top-）：
  /// 自救候选排除它们优先内容首项，内容真空才退壳层钮。
  static bool _isShellFocusNode(FocusNode node) {
    final label = node.debugLabel ?? '';
    return label.startsWith('nav-') ||
        label.startsWith('side-') ||
        label.startsWith('top-');
  }

  /// 焦点丢失自救：primaryFocus 只剩 scope（切页/删项/弹窗关闭/
  /// 列表刷新后常见）时，方向/确认键第一下先把焦点落到当前页
  /// 内容区第一个可见可聚焦控件（排除侧栏/顶栏壳层钮，
  /// 内容真空才退壳层钮），画面上立刻有落点；不然遥控按
  /// 多少下都像没反应、找不见焦点。首键不吞（301 二选一
  /// 取「返回 false 交段表」）：方向/Tab 落焦后放行本键，
  /// 由页面段表/几何遍历同键移一格；确认键仍吞，避免
  /// 落焦同键误激活还没看清的落点。手机触摸形态不介入
  /// （方向键先走遥控自救切形态）。
  bool _rescueLostFocus(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    if (!_television && _formFactor == FormFactor.phone) return false;
    if (!_focusKeys.contains(event.logicalKey) &&
        event.logicalKey != LogicalKeyboardKey.tab) {
      return false;
    }
    final primary = FocusManager.instance.primaryFocus;
    if (primary != null && primary is! FocusScopeNode) return false;
    final view = WidgetsBinding.instance.platformDispatcher.implicitView;
    if (view == null) return false;
    final screen = Offset.zero & (view.physicalSize / view.devicePixelRatio);
    final remembered = _lastRealFocus;
    final all = <FocusNode>[
      ?remembered,
      ...FocusManager.instance.rootScope.descendants,
    ];
    // 内容候选优先（记忆落点是壳层钮时也排到内容之后），
    // 壳层钮只作内容真空时的最后落点。
    final candidates = <FocusNode>[
      ...all.where((node) => !_isShellFocusNode(node)),
      ...all.where(_isShellFocusNode),
    ];
    for (final node in candidates) {
      if (!node.canRequestFocus || node.skipTraversal) continue;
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
      if (!rect.overlaps(screen)) continue;
      if (rect.width > screen.width * .9 && rect.height > screen.height * .9) {
        continue;
      }
      node.requestFocus();
      // 方向/Tab 首键不吞：返回 false 交页面段表同键移格；
      // 确认键吞掉防误激活（见上方注释）。
      final confirm =
          event.logicalKey == LogicalKeyboardKey.enter ||
          event.logicalKey == LogicalKeyboardKey.numpadEnter ||
          event.logicalKey == LogicalKeyboardKey.space ||
          event.logicalKey == LogicalKeyboardKey.select ||
          event.logicalKey == LogicalKeyboardKey.gameButtonA;
      return confirm;
    }
    return false;
  }

  KeyEventResult _blockKeyboardFocus(KeyEvent event) {
    if (PlayerKeyClaim.isClaimed(event)) return KeyEventResult.handled;
    final key = event.logicalKey;
    // 遥控自救切形态优先于焦点丢失自救：盒子误判平板时确认键
    // 先切电视形态，不能被焦点落点吞掉留在平板形态。
    if (!_television && event is KeyDownEvent && _rescueRemote(key)) {
      // 自救的这一下只负责切形态，不顺带触发当前焦点，
      // 切完初始焦点落在顶栏，下一键起遥控全通。
      return KeyEventResult.handled;
    }
    if (_rescueLostFocus(event)) return KeyEventResult.handled;
    if (_television) return KeyEventResult.ignored;
    final view = WidgetsBinding.instance.platformDispatcher.implicitView;
    return shouldBlockFocusKey(
          television: _television,
          desktop: desktopPlatform,
          formFactor: _formFactor,
          key: key,
          textFieldFocused: focusedTextField() != null,
          keyboardControls: keyboardControlsFocused(event),
          logicalSize: view == null
              ? Size.zero
              : view.physicalSize / view.devicePixelRatio,
          touchscreen: widget.touchscreen,
          pcTvLayout: _pcTvLayout,
        )
        ? KeyEventResult.handled
        : KeyEventResult.ignored;
  }

  /// 硬件键层遥控自救（见 initState 注册处注释）：只在
  /// 非电视形态、按下时介入，切形态这一下吞掉，下一键起
  /// 遥控全通；其余键一律放行不影响现有处理。
  bool _rescueRemoteHardwareKey(KeyEvent event) {
    if (_television || event is! KeyDownEvent) return false;
    if (!_rescueRemote(event.logicalKey)) return false;
    // 硬件键分发会调全部 handler：不 claim 的话后注册的
    // 平板播放页还会处理同一键（方向键调音量/快进、空格
    // 暂停、回车翻全屏），与切形态双重动作。
    PlayerKeyClaim.claim(event);
    return true;
  }

  bool _windowMaximizeShortcut(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    if (defaultTargetPlatform != TargetPlatform.windows &&
        defaultTargetPlatform != TargetPlatform.macOS) {
      return false;
    }
    if (PictureInPicture.instance.shown || focusedTextField() != null) {
      return false;
    }
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) {
      return false;
    }
    if (!windowMaximizeShortcutMatches(event)) return false;
    PlayerKeyClaim.claim(event);
    unawaited(toggleWindowMaximized());
    return true;
  }

  bool _rescueRemote(LogicalKeyboardKey key) {
    if (desktopPlatform || isTelevisionFlavor || widget.television) {
      return false;
    }
    final view = WidgetsBinding.instance.platformDispatcher.implicitView;
    final size = view == null
        ? Size.zero
        : view.physicalSize / view.devicePixelRatio;
    if (!remoteRescueKey(
      key,
      touchscreen: widget.touchscreen,
      logicalSize: size,
      textFieldFocused: focusedTextField() != null,
      emulator: widget.emulator,
    )) {
      return false;
    }
    // 内存先行：先置自救标记，形态判据直接读它（见 build 的
    // displayMode 覆盖），不依赖落盘完成、也不读 store 的
    // 旧 displayMode 决定要不要持久化——旧值可能是上次
    // 落盘失败/同步来的 pad，读它会跳过这次持久化，
    // 下次启动又误判。setDisplayMode 本身同步改内存再
    // 排队落盘，这里无条件调用保证存档最终一致；
    // 落盘失败本会话仍靠 _remoteRescued 保持电视形态。
    _remoteRescued = true;
    final store = widget.store;
    if (store != null) {
      unawaited(store.setDisplayMode('television').catchError((_) {}));
    }
    if (mounted) setState(() {});
    return true;
  }

  KeyEventResult _leaveTextField(KeyEvent event) {
    if ((!_television && !_pcTvLayout) || event is KeyUpEvent) {
      return KeyEventResult.ignored;
    }
    final focus = FocusManager.instance.primaryFocus;
    if (focus == null ||
        focusedTextField() == null ||
        // 扫码字段显式键处理+页面段表接管方向键（310），
        // 全局几何离开让位，不抢站源弹窗头部下键落错签。
        isScanFieldFocus(focus) ||
        textFieldKeepsKey(event.logicalKey)) {
      return KeyEventResult.ignored;
    }
    final direction = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => TraversalDirection.up,
      LogicalKeyboardKey.arrowDown => TraversalDirection.down,
      LogicalKeyboardKey.arrowLeft => TraversalDirection.left,
      LogicalKeyboardKey.arrowRight => TraversalDirection.right,
      _ => null,
    };
    return direction != null && focus.focusInDirection(direction)
        ? KeyEventResult.handled
        : KeyEventResult.ignored;
  }

  KeyEventResult _scrollPage(KeyEvent event) {
    final key = event.logicalKey;
    final keyboard = HardwareKeyboard.instance;
    if (_television ||
        PlayerKeyClaim.isClaimed(event) ||
        event is KeyUpEvent ||
        (key != LogicalKeyboardKey.pageUp &&
            key != LogicalKeyboardKey.pageDown) ||
        keyboard.isShiftPressed ||
        keyboard.isControlPressed ||
        keyboard.isAltPressed ||
        keyboard.isMetaPressed ||
        keyboardControlsFocused(event) ||
        (focusedTextField()?.widget.maxLines ?? 1) != 1) {
      return KeyEventResult.ignored;
    }
    final position = _centerScrollPosition();
    if (position == null) return KeyEventResult.ignored;
    final forward =
        (key == LogicalKeyboardKey.pageDown) !=
        (position.axisDirection == AxisDirection.up);
    final step = 0.8 * position.viewportDimension * (forward ? 1 : -1);
    position.moveTo(
      (position.pixels + step).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      ),
      duration: Motion.short,
      curve: Motion.standard,
    );
    return KeyEventResult.handled;
  }

  static ScrollPosition? _centerScrollPosition() {
    final view = WidgetsBinding.instance.platformDispatcher.implicitView;
    if (view == null) return null;
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(
      result,
      view.physicalSize.center(Offset.zero) / view.devicePixelRatio,
      view.viewId,
    );
    for (final entry in result.path) {
      if (entry.target
          case RenderViewportBase(offset: final ScrollPosition position)
          when position.axis == Axis.vertical &&
              position.hasContentDimensions &&
              position.maxScrollExtent > position.minScrollExtent) {
        return position;
      }
    }
    return null;
  }

  KeyEventResult _escape(KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isAltPressed ||
        keyboard.isControlPressed ||
        keyboard.isMetaPressed ||
        keyboard.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    // 输入框聚焦时 Esc 先退出编辑，不退页；连按不连退，
    // 一次 Esc 只退一页（与壳层 EscapePopGate 同口径）。
    if (focusedTextField() != null) {
      FocusManager.instance.primaryFocus?.unfocus();
      return KeyEventResult.handled;
    }
    final now = DateTime.now();
    final last = _lastEscapePopAt;
    if (last != null &&
        now.difference(last) < const Duration(milliseconds: 350)) {
      return KeyEventResult.handled;
    }
    if (!_navigateBack()) return KeyEventResult.ignored;
    _lastEscapePopAt = now;
    return KeyEventResult.handled;
  }

  /// PC 双模白边（305 P1）：框架 automatic 只在触摸时切
  /// touch、键盘时切 traditional，鼠标点击不切——Windows
  /// 上点卡落焦后白边+放大常驻，hover 另一张双高亮。
  /// 鼠标按下/移动/滚轮时切 alwaysTouch 隐白边，键盘按下
  /// 时切回 automatic（框架随即按键盘切 traditional 显
  /// 白边）。只管桌面非电视：TV/平板遥控常显口径不动，
  /// 播放页自有双模（_pcKeyboardFocus）不动、与此同向。
  bool get _mouseModalityApplies => desktopPlatform && !_television;

  void _useMouseModality() {
    if (!_mouseModalityApplies) return;
    if (FocusManager.instance.highlightStrategy !=
        FocusHighlightStrategy.alwaysTouch) {
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.alwaysTouch;
    }
  }

  KeyEventResult _keyboardModality(KeyEvent event) {
    if (_mouseModalityApplies && event is KeyDownEvent) {
      // 纯修饰键（按住 Ctrl 还没选键）不算键盘导航，
      // 不把刚用鼠标隐掉的白边闪回来。
      final modifiers = {
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.controlRight,
        LogicalKeyboardKey.altLeft,
        LogicalKeyboardKey.altRight,
        LogicalKeyboardKey.metaLeft,
        LogicalKeyboardKey.metaRight,
        LogicalKeyboardKey.shiftLeft,
        LogicalKeyboardKey.shiftRight,
      };
      if (!modifiers.contains(event.logicalKey) &&
          FocusManager.instance.highlightStrategy ==
              FocusHighlightStrategy.alwaysTouch) {
        FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.automatic;
      }
    }
    return KeyEventResult.ignored;
  }

  void _pointerHover(PointerHoverEvent event) {
    // 只认真移动：键盘滚动时内容滑过停住的鼠标也会发
    // hover（delta 为零），那时隐白边会让键盘游标消失。
    // trackpad 同鼠标（305 F2）：此前只认 mouse，触控板
    // hover 高亮与键盘白边同屏双高亮。
    if ((event.kind == PointerDeviceKind.mouse ||
            event.kind == PointerDeviceKind.trackpad) &&
        event.delta != Offset.zero) {
      _useMouseModality();
    }
  }

  void _pointerSignal(PointerSignalEvent event) {
    // 滚轮滚动后键盘游标停在屏外：先隐白边（鼠标模态），
    // 下次方向键框架切回 traditional 并由段表 reveal
    // 把游标滚回可见，不双高亮（305 P2 滚轮脱节）。
    if (event is PointerScrollEvent) _useMouseModality();
  }

  void _pointerDown(PointerDownEvent event) {
    if (event.kind == PointerDeviceKind.mouse ||
        event.kind == PointerDeviceKind.trackpad) {
      _useMouseModality();
    }
    if (!desktopPlatform ||
        event.buttons != kBackMouseButton ||
        PlayerPointerClaim.isClaimed(event)) {
      return;
    }
    _navigateBack();
  }

  /// Esc/鼠标后退键只退最上层（305 P1）：根 Navigator
  /// 有页盖住壳层（设置/详情/播放/弹窗）时先退它，走
  /// maybePop 尊重 PopScope（设置未保存确认、播放先关
  /// 面板）；不能按焦点所在 Navigator 退——焦点可能还
  /// 停在底下被盖住的详情里，退错栈。根栈只剩壳层时
  /// 才退当前 tab 子页。手机系统返回/TV BACK 走各自
  /// PopScope 链，不经这里，口径不变。
  bool _navigateBack() {
    final root = _navigator.currentState;
    if (root != null && root.canPop()) {
      unawaited(root.maybePop());
      return true;
    }
    final context =
        focusedTextField()?.context ??
        FocusManager.instance.primaryFocus?.context;
    if (context != null) {
      // DismissIntent 只给弹窗：普通页上它 invoke 成功却
      // 什么都不退（根栈只剩壳层时 maybePop 无页可退），
      // 会把 Esc 吞掉、底下 tab 详情退不掉。
      if (ModalRoute.of(context) is PopupRoute) {
        const intent = DismissIntent();
        final action = Actions.maybeFind<DismissIntent>(
          context,
          intent: intent,
        );
        if (action != null &&
            Actions.of(
              context,
            ).invokeActionIfEnabled(action, intent, context).$1) {
          return true;
        }
      }
      final navigator = Navigator.maybeOf(context);
      if (navigator != null && navigator.canPop()) {
        unawaited(navigator.maybePop());
        return true;
      }
    }
    final shell = _shell?.currentState;
    if (shell != null && shell.canPopCurrentTab) {
      unawaited(shell.popCurrentTab());
      return true;
    }
    return false;
  }

  static final _noListenable = Listenable.merge(const []);

  @override
  Widget build(BuildContext context) {
    final store = widget.store;
    return ListenableBuilder(
      listenable: store?.appConfig ?? _noListenable,
      builder: (_, _) => _application(store),
    );
  }

  GlobalKey<AppShellState> _shellKey(int epoch) {
    if (_shell == null || _shellEpoch != epoch) {
      _shellEpoch = epoch;
      _shell = GlobalKey<AppShellState>();
    }
    return _shell!;
  }

  void _resetRoutes(LocalStore? store) {
    final epoch = store?.profileEpoch;
    if (epoch == _profileEpoch) return;
    final previous = _profileEpoch;
    _profileEpoch = epoch;
    if (previous == null) return;
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _navigator.currentState?.popUntil((route) => route.isFirst),
    );
  }

  Widget _application(LocalStore? store) {
    final language = store?.language ?? 'zh';
    if (applyLanguage(language)) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _rebuildAll());
    }
    if (store != null && language != _syncedLanguage) {
      _syncedLanguage = language;
      unawaited(BackgroundDownloads.syncLanguage(language));
    }
    if (store != null) {
      final incognito = (
        store.locked ? 'off' : store.incognitoBrowse,
        store.profileEpoch,
      );
      if (incognito != _syncedIncognito) {
        final previous = _syncedIncognito;
        _syncedIncognito = incognito;
        final clear =
            previous != null &&
            (previous.$2 != incognito.$2 ||
                (previous.$1 != 'off' && previous.$1 != incognito.$1));
        unawaited(
          widget.repository
              .syncIncognito(incognito.$1, clear: clear)
              .catchError((Object _) {}),
        );
      }
    }
    final translating =
        englishActive &&
        ContentTranslation.supported &&
        (store?.translateContent ?? false);
    if (translating != _syncedTranslating) {
      _syncedTranslating = translating;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => contentTranslation.sync(
          translating,
          onMissingModel: store == null
              ? null
              : () {
                  // 模型被删/同步来的开关无模型：自动关掉要出声，
                  // 不能让用户对着自己没动过的开关猜。
                  unawaited(
                    store.setTranslateContent(false).catchError((_) {}),
                  );
                  final context = _navigator.currentContext;
                  if (context != null) {
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                      SnackBar(
                        content: Text(tr('翻译模型不存在，已关闭「翻译站源内容」，可在设置中重新开启下载')),
                      ),
                    );
                  }
                },
        ),
      );
    }
    _resetRoutes(store);
    final formFactor = resolveFormFactor(
      televisionFlavor: isTelevisionFlavor,
      deviceTelevision: widget.television || _remoteRescued,
      // 自救后内存标记优先于 store 存档值：落盘未完成/失败
      // 时 store.displayMode 可能仍是 pad，不能把刚切回的
      // 电视形态又判回去。
      displayMode: _remoteRescued ? 'television' : store?.displayMode,
      desktop: desktopPlatform,
    );
    _formFactor = formFactor;
    final television = formFactor == FormFactor.television;
    if (television != _television) {
      unawaited(AppDevice.setTelevisionMode(television));
    }
    _television = television;
    // 扫码推送接收：电视模式自动开启（扫码推送页可关）。
    // 旧手机遥控配对/推剧已删，旧令牌在 sync 里清除作废。
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => unawaited(
        RemoteReceiver.instance.sync(
          store: store,
          television: television,
          // 扫码推送影视接口：与配置页手输同口径载入，
          // 非管理员/锁定不载入，结果回手机页并在电视提示。
          onConfigUrl: store == null
              ? null
              : (String url) async {
                  if (store.locked || !store.profile.admin) {
                    throw AppFailure(tr('本机当前不能载入接口（需管理员未锁定）'));
                  }
                  final message = await loadVodConfigUrl(
                    widget.repository,
                    store,
                    url,
                  );
                  final context = _navigator.currentContext;
                  if (context != null && context.mounted) {
                    ScaffoldMessenger.maybeOf(
                      context,
                    )?.showSnackBar(SnackBar(content: Text(message)));
                  }
                  return message;
                },
          // 手机扫码一键同步：默认合并管理员记录（保留电视
          // 形态与本机设置），整包覆盖显式选；接口配置本机
          // 为空才载入对方的，不同保留本机。
          onSync: store == null
              ? null
              : ({
                  String? vodConfig,
                  String? backup,
                  RecordImportMode mode = RecordImportMode.merge,
                  FullSyncPayload? fullSync,
                }) async {
                  if (store.locked || !store.profile.admin) {
                    throw AppFailure(tr('本机当前不能同步（需管理员未锁定）'));
                  }
                  // 先校验备份、再载接口、最后导入记录：接口载入
                  // 失败（最常见）时电视原记录原样不动，不半套；
                  // 备份导入自带快照回滚。反序会先覆盖记录再报
                  // 接口失败，手机以为没同步、电视却已换了记录。
                  if (backup != null) store.validateBackup(backup);
                  final parts = <String>[];
                  if (vodConfig != null) {
                    // 合并模式配置地址规则：本机已有不同接口
                    // 保留本机不载入；本机为空（或整包覆盖/
                    // 只推接口）才载入对方的。
                    final keepLocalConfig =
                        fullSync == null &&
                        mode == RecordImportMode.merge &&
                        backup != null &&
                        mergeConfigAddress(store.vodConfigAddress, vodConfig) !=
                            vodConfig.trim();
                    if (keepLocalConfig) {
                      parts.add(tr('本机已有接口，已保留本机接口'));
                    } else {
                      parts.add(
                        await loadVodConfigUrl(
                          widget.repository,
                          store,
                          vodConfig,
                        ),
                      );
                    }
                  }
                  if (backup != null) {
                    try {
                      await store.importBackup(
                        preserveDisplayModeInBackup(
                          backup,
                          // 用当前有效形态：设备是电视/遥控自救
                          // 后即使存档 displayMode 还是 pad/phone
                          // 也写 television，不把错误形态写回
                          // 备份导入结果；非电视保留存档值（含
                          // auto，不把自动钉死成 phone/pad）。
                          television ? 'television' : store.displayMode,
                        ),
                        mode: mode,
                      );
                    } catch (failure) {
                      if (parts.isEmpty) rethrow;
                      throw AppFailure(tr('接口已载入，但播放记录同步失败：{0}', [failure]));
                    }
                    parts.add(
                      mode == RecordImportMode.merge
                          ? tr('播放记录与收藏已合并')
                          : tr('播放记录与设置已同步'),
                    );
                  }
                  if (fullSync != null) {
                    // 312完全同步扫码镜像最后应用: 先载接口合
                    // 记录, 成功才镜像脚本/mihomo(独有脚本删除
                    // 前自动备份), 失败不半套删脚本。
                    parts.add(
                      await applyFullSync(store, widget.repository, fullSync),
                    );
                  }
                  final message = parts.join(tr('；'));
                  final context = _navigator.currentContext;
                  if (context != null && context.mounted) {
                    ScaffoldMessenger.maybeOf(
                      context,
                    )?.showSnackBar(SnackBar(content: Text(message)));
                  }
                  return message;
                },
          // 智能互联双向合并（310 路 G）：合并对方管理员
          // 记录后现导出回传，对方再合并即两端收敛。接口
          // 地址本机为空才载入对方的，不同保留本机；本机
          // 用户/设置/形态保留。模块清单读不到先报错，
          // 不回传缺模块清单的备份让对方以为没模块要装。
          onLanMerge: store == null
              ? null
              : ({
                  required String backup,
                  required String vodConfig,
                  FullSyncPayload? fullSync,
                }) async {
                  if (store.locked || !store.profile.admin) {
                    throw AppFailure(tr('本机当前不能合并（需管理员未锁定）'));
                  }
                  store.validateBackup(backup);
                  final modules = [
                    for (final module in await widget.repository.modules())
                      module.id,
                  ];
                  final parts = <String>[];
                  // 312完全同步: 本机与对方载荷合并(配置/mihomo
                  // 新者胜, 脚本三方合并含删除传播), 应用合并
                  // 结果并回传, 发起端再应用即两端一模一样。
                  FullSyncPayload? mergedFull;
                  if (fullSync != null) {
                    final localFull = await collectFullSync(
                      store,
                      widget.repository,
                    );
                    mergedFull = mergeFullSync(localFull, fullSync);
                  }
                  final targetConfig =
                      mergedFull?.vodConfig ?? vodConfig.trim();
                  if (targetConfig.isNotEmpty &&
                      targetConfig != store.vodConfigAddress) {
                    try {
                      parts.add(
                        await loadVodConfigUrl(
                          widget.repository,
                          store,
                          targetConfig,
                        ),
                      );
                      await store.setVodConfigAddress(
                        targetConfig,
                        updatedAt: mergedFull?.vodConfigUpdatedAt,
                      );
                    } catch (failure) {
                      parts.add(tr('接口载入失败，已保留本机现状：{0}', [failure]));
                    }
                  } else if (targetConfig.isEmpty &&
                      store.vodConfigAddress.isNotEmpty) {
                    // 空不传播清空: 对方无接口保留本机接口。
                    parts.add(tr('对方无影视配置，已保留本机接口'));
                  }
                  final summary = await store.importBackup(
                    preserveDisplayModeInBackup(
                      backup,
                      television ? 'television' : store.displayMode,
                    ),
                    mode: RecordImportMode.merge,
                    remoteConfigAddress: targetConfig,
                  );
                  parts.add(
                    tr('双向合并完成：观看记录 {0} 条、收藏 {1} 部', [
                      summary?.history ?? 0,
                      summary?.favorites ?? 0,
                    ]),
                  );
                  if (mergedFull != null) {
                    // 最后镜像脚本/mihomo: 前面失败不删脚本。
                    parts.add(
                      await applyFullSync(store, widget.repository, mergedFull),
                    );
                  }
                  final message = parts.join(tr('；'));
                  final context = _navigator.currentContext;
                  if (context != null && context.mounted) {
                    ScaffoldMessenger.maybeOf(
                      context,
                    )?.showSnackBar(SnackBar(content: Text(message)));
                  }
                  return LanMergeOutcome(
                    backup: await store.exportBackup(modules: modules),
                    vodConfig: store.vodConfigAddress,
                    message: message,
                    fullSync: mergedFull,
                  );
                },
          // 智能互联首次确认：陌生设备弹窗明示来源与后果，
          // 确认后记住免确认；无界面上下文直接拒绝不放行。
          onLanMergeConfirm: store == null
              ? null
              : ({required String deviceName, required String host}) async {
                  final context = _navigator.currentContext;
                  if (context == null || !context.mounted) return false;
                  final accepted = await showDialog<bool>(
                    context: context,
                    builder: (context) => AlertDialog(
                      title: Text(tr('智能互联')),
                      content: Text(
                        tr(
                          '「{0}」（{1}）想与本机完全同步：'
                          '观看记录/收藏按剧合并，影视配置、mihomo订阅、Python/JS脚本两边同步成一模一样（单边删除的脚本会同步删除），'
                          '本机用户、设置、显示形态和管理员密码不变（设置保留本机）；删除的脚本应用前自动备份。'
                          '允许后会记住这台设备，以后同 Wi-Fi 点选直接合并、不再弹窗；'
                          '可在「设置 › 数据中心」忘记已记住的设备。'
                          '只允许自己的设备。',
                          [deviceName, host],
                        ),
                      ),
                      actions: [
                        FocusRing(
                          radius: 20,
                          child: FilledButton(
                            autofocus: true,
                            onPressed: () => Navigator.pop(context, false),
                            child: Text(tr('拒绝')),
                          ),
                        ),
                        FocusRing(
                          radius: 20,
                          child: TextButton(
                            style: TextButton.styleFrom(
                              foregroundColor: Theme.of(
                                context,
                              ).colorScheme.error,
                            ),
                            onPressed: () => Navigator.pop(context, true),
                            child: Text(tr('允许并记住')),
                          ),
                        ),
                      ],
                    ),
                  );
                  return accepted ?? false;
                },
          // 手机扫码推脚本：落 Candy/py|js 后刷新本地资源。
          // 同名未确认先抛 ScriptAlreadyExists 让手机明示
          // 确认；当前接口是本地资源时重载使新站立即出现，
          // 否则不自动换接口（影视配置页本地资源列表可见，
          // 点「本地资源」载入），不悄悄丢旧接口站点。
          onScript: store == null
              ? null
              : ({
                  required String name,
                  required List<int> bytes,
                  required bool overwrite,
                }) async {
                  if (store.locked || !store.profile.admin) {
                    throw AppFailure(tr('本机当前不能接收脚本（需管理员未锁定）'));
                  }
                  final isPython = scriptPushIsPython(name);
                  if (isPython == null) {
                    throw AppFailure(tr('脚本文件不对，只收 .py 或 .js 文件'));
                  }
                  final rootPaths = await localResourceRootPaths();
                  final rootPath = rootPaths.first;
                  // 同名查全部扫描目录（305 P2-5）：旧目录
                  // 同名脚本被主目录遮蔽，只查主目录会漏报
                  // 覆盖、删主目录后旧脚本复活。
                  final copies = localScriptCopies(
                    rootPaths,
                    isPython: isPython,
                    name: name,
                  );
                  if (!overwrite && copies.isNotEmpty) {
                    throw ScriptAlreadyExists(name);
                  }
                  await writeLocalResourceFile(
                    rootPath: rootPath,
                    isPython: isPython,
                    fileName: name,
                    bytes: bytes,
                  );
                  final scan = await refreshLocalResources();
                  // 落盘后校验真进扫描（305 F1）：没进就报错，
                  // 服务端不作废令牌，手机可改了重推，不报
                  // 假成功让用户在站源里找不到。
                  if (!scanContainsLocalScript(
                    scan,
                    isPython: isPython,
                    name: name,
                  )) {
                    throw AppFailure(
                      tr(
                        '脚本 {0} 已保存但本地资源扫描未确认到它（目录可能不可读），未报成功；请在接收设备影视配置页点「本地资源」刷新确认后重试',
                        [name],
                      ),
                    );
                  }
                  final String message;
                  if (isLocalConfigUrl(store.vodConfigAddress) &&
                      scan.sites.isNotEmpty) {
                    message = await loadVodConfigUrl(
                      widget.repository,
                      store,
                      scan.configUrl,
                    );
                  } else {
                    message = tr('脚本 {0} 已保存到 {1}/{2}，在影视配置页点「本地资源」即可载入', [
                      name,
                      rootPath,
                      isPython ? 'py' : 'js',
                    ]);
                  }
                  final context = _navigator.currentContext;
                  if (context != null && context.mounted) {
                    ScaffoldMessenger.maybeOf(
                      context,
                    )?.showSnackBar(SnackBar(content: Text(message)));
                  }
                  return message;
                },
        ),
      ),
    );
    if (_backgroundPlayback.active) {
      final locked =
          store == null || store.locked || store.acceptedTerms < termsVersion;
      final profileEpoch = store?.profileEpoch;
      // 听书模式开关变化时 store 通知触发重建，这里把最新
      // 开关状态同步给停靠控制器：关掉立即停小条续播。
      final listenMode = store?.playbackPreferences.listenMode ?? false;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _backgroundPlayback.syncEnvironment(
          locked: locked,
          television: television,
          profileEpoch: profileEpoch,
          listenMode: listenMode,
        ),
      );
    }
    if (store != null) {
      // 关掉「显示模糊按钮」即清掉当前模糊态，重新打开按开屏设置
      // 起步；否则旧的手动模糊会在重开按钮时无声复活。换用户同理。
      final key = (store.blurCoversButton, store.profileEpoch);
      if (key != _coverBlurKey) {
        _coverBlurKey = key;
        _coverBlur = store.blurCoversButton
            ? CoverBlur.values.byName(store.blurCoversLaunch)
            : CoverBlur.off;
      }
    }
    final coverBlur = _coverBlur ?? CoverBlur.off;
    final systemColor = (store?.followSystemColor ?? true)
        ? _systemColor
        : null;
    final v3 = store?.v3Ui ?? true;
    final seed = v3
        ? V3.accentSolid
        : systemColor ?? Color((store?.themeColor ?? ThemeColor.orange).seed);
    final pureBlack = store?.pureBlack ?? false;
    // 宽屏 SnackBar 限宽居中（308 审计）；auto 形态按
    // 实际尺寸判。读 View 不挂 MediaQuery 依赖：sizeOf
    // 会让根组件随窗口缩放每帧重建级联到海报格
    // （window_resize 冻结用例实测）；跨档后下一次
    // 任意重建即按新尺寸判，主题键随之更新。
    final snackView = View.of(context);
    final viewSize = snackView.physicalSize / snackView.devicePixelRatio;
    final wideSnackBar =
        television ||
        formFactor == FormFactor.pad ||
        formFactor == FormFactor.window ||
        (formFactor == null &&
            (desktopPlatform
                ? viewSize.width >= 900
                : viewSize.shortestSide >= 600));
    if ((seed, television, pureBlack, v3, wideSnackBar) != _themeKey) {
      _themeKey = (seed, television, pureBlack, v3, wideSnackBar);
      _themes = (
        AppTheme.build(
          seed,
          Brightness.light,
          television: television,
          wideSnackBar: wideSnackBar,
        ),
        v3
            ? AppTheme.buildV3(television, wideSnackBar: wideSnackBar)
            : AppTheme.build(
                seed,
                Brightness.dark,
                television: television,
                pureBlack: pureBlack,
                wideSnackBar: wideSnackBar,
              ),
      );
    }
    // 平板遥控形态同样常显焦点环：automatic 下触摸模式环
    // 不显形，方向键移动了也看不见，像焦点卡死。
    // auto 形态 formFactor 为 null、按尺寸分 pad：模拟器
    // auto-pad 时旧判据漏掉，鼠标点过后焦点环全不画。
    final view = View.of(context);
    final logicalSize = view.physicalSize / view.devicePixelRatio;
    // PC 双模白边键盘显鼠标隐（automatic），auto 大窗不误判常显。
    final remoteHighlight =
        television ||
        (!desktopPlatform &&
            (formFactor == FormFactor.pad ||
                (formFactor == null && logicalSize.shortestSide >= 600)));
    if (remoteHighlight != _syncedHighlightTelevision) {
      _syncedHighlightTelevision = remoteHighlight;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => FocusManager.instance.highlightStrategy = remoteHighlight
            ? FocusHighlightStrategy.alwaysTraditional
            : FocusHighlightStrategy.automatic,
      );
    }
    return MaterialApp(
      navigatorKey: _navigator,
      title: appName,
      debugShowCheckedModeBanner: false,
      scrollBehavior: const FocusOutlineScrollBehavior(),
      locale: appLocale,
      supportedLocales: const [Locale('zh', 'CN'), Locale('en', 'US')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: _themes.$1,
      darkTheme: _themes.$2,
      themeMode: v3
          ? ThemeMode.dark
          : AppTheme.mode(store?.themeMode ?? 'system'),
      builder: (context, child) {
        final theme = Theme.of(context);
        // PC 标题栏跟随应用主题，不再系统浅色一条白压暖黑界面。
        syncWindowTitleBar(
          theme.brightness,
          theme.scaffoldBackgroundColor,
          theme.colorScheme.onSurface,
        );
        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: AppTheme.systemBars(theme.brightness),
          child: Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: _pointerDown,
            onPointerHover: _pointerHover,
            onPointerSignal: _pointerSignal,
            child: Shortcuts(
              shortcuts: const {
                SingleActivator(
                  LogicalKeyboardKey.select,
                  includeRepeats: false,
                ): ActivateIntent(),
                SingleActivator(
                  LogicalKeyboardKey.gameButtonA,
                  includeRepeats: false,
                ): ActivateIntent(),
                // ENTER 型遥控长按不连发激活（select 型同口径）。
                SingleActivator(
                  LogicalKeyboardKey.enter,
                  includeRepeats: false,
                ): ActivateIntent(),
                SingleActivator(
                  LogicalKeyboardKey.numpadEnter,
                  includeRepeats: false,
                ): ActivateIntent(),
                SingleActivator(
                  LogicalKeyboardKey.space,
                  includeRepeats: false,
                ): ActivateIntent(),
              },
              child: AppScope(
                repository: widget.repository,
                backgroundPlayback: _backgroundPlayback,
                formFactor: formFactor,
                // PC A 方案全套照 TV：window 形态默认 TV 同族版式，
                // 设置里旧形态保险开关可切回（保留一版）。
                pcTvLayout:
                    desktopPlatform &&
                    !(store?.pcLegacyLayout ?? false) &&
                    (formFactor == FormFactor.window ||
                        (formFactor == null &&
                            MediaQuery.sizeOf(context).width >= 600)),
                deviceTelevision: widget.television,
                systemColorAvailable: _systemColor != null,
                version: widget.version,
                child: CoverBlurScope(
                  mode: coverBlur,
                  enabled: !television && (store?.blurCoversButton ?? false),
                  everywhere: store?.blurAllCovers ?? false,
                  onToggle: () => setState(
                    () => _coverBlur = coverBlur == CoverBlur.off
                        ? CoverBlur.all
                        : CoverBlur.off,
                  ),
                  child: WindowBreakpoints(
                    child: Builder(
                      builder: (context) {
                        final phone =
                            AppScope.formFactorOf(context) == FormFactor.phone;
                        if (phone != _phone) {
                          _phone = phone;
                          unawaited(AppDevice.setPhoneMode(phone));
                        }
                        return BusyFocusGuard(
                          child: FocusOutlineMotion(
                            child: FocusOutlineLayer(
                              child: FocusTraversalGroup(
                                policy: _traversalPolicy,
                                // PC 拖放导入：配置/py/js 拖入窗口即导入，
                                // 仅桌面且 store 就绪时挂原生拖放目标。
                                child: desktopPlatform && store != null
                                    ? DropTarget(
                                        onDragEntered: (_) =>
                                            _dropImport.setDragging(true),
                                        onDragExited: (_) =>
                                            _dropImport.setDragging(false),
                                        onDragDone: (details) =>
                                            _dropImport.drop([
                                              for (final file in details.files)
                                                file.path,
                                            ]),
                                        child: DesktopDropImport(
                                          store: store,
                                          controller: _dropImport,
                                          // 组件在 Navigator 之上，
                                          // 覆盖弹窗挂根 Navigator。
                                          navigatorKey: _navigator,
                                          child: child!,
                                        ),
                                      )
                                    : child!,
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
      themeAnimationDuration: Motion.long,
      themeAnimationCurve: Motion.standard,
      home: switch (store) {
        null => _BootScreen(
          error: widget.bootstrapError,
          onRetry: widget.onRetry,
        ),
        LocalStore(acceptedTerms: < termsVersion) => TermsPage(store: store),
        LocalStore(locked: true) => UnlockPage(store: store),
        _ => DeviceRegistrationGate(
          store: store,
          child: AppShell(key: _shellKey(store.profileEpoch), store: store),
        ),
      },
    );
  }
}

/// 初始化等待占位：底色与原生启动主题 #0E1014 统一，避免闪烁；
/// 转圈 + 文案让慢启动时不像卡死。仅启动失败时显示错误与重试。
class _BootScreen extends StatelessWidget {
  const _BootScreen({this.error, this.onRetry});
  final String? error;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final error = this.error;
    return ColoredBox(
      color: const Color(0xFF0E1014),
      child: error == null
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CircularProgressIndicator(color: V3.textSecondary),
                  const SizedBox(height: 16),
                  Text(
                    tr('正在加载'),
                    style: const TextStyle(
                      fontSize: 12,
                      color: V3.textSecondary,
                    ),
                  ),
                ],
              ),
            )
          : Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 48),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      error,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 14,
                        height: 1.5,
                        color: V3.textSecondary,
                      ),
                    ),
                    if (onRetry != null) ...[
                      const SizedBox(height: 16),
                      TextButton(
                        autofocus: true,
                        onPressed: onRetry,
                        child: Text(tr('重新打开')),
                      ),
                    ],
                  ],
                ),
              ),
            ),
    );
  }
}
