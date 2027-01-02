import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import '../../app_language.dart';
import '../../desktop_player_bindings.dart';
import '../../drama_skip_range.dart';
import '../../models.dart';
import '../../playback_preferences.dart';
import '../../picture_in_picture.dart';
import '../../playback_session.dart';
import '../../wide_window.dart';
import '../app_scope.dart';
import '../theme/motion.dart';
import '../v3/v3_tokens.dart';
import '../widgets/focus_ring.dart';
import '../widgets/motion/motion_widgets.dart';
import 'cast_page.dart';
import 'chip_reveal.dart';
import 'danmaku_overlay.dart';
import 'danmaku_settings.dart';
import 'episode_order.dart';
import 'fade_presence.dart';
import 'mini_player.dart';
import 'playback_handle.dart';
import 'playback_sheets.dart';
import 'playback_state_badge.dart';
import 'player_input.dart';
import 'player_status.dart';
import 'player_surface.dart';
import 'player_video.dart';
import 'skip_settings.dart';
import 'window_fullscreen.dart';

/// 菜单初始焦点：当前值不在档位表（自定义倍速/音量）时
/// 落数值最近的档位下标。
int nearestMenuIndex(List<Object> values, num selected) {
  var best = 0;
  var bestDiff = double.infinity;
  for (final (index, value) in values.indexed) {
    if (value is! num) continue;
    final diff = (value - selected).abs().toDouble();
    if (diff < bestDiff) {
      bestDiff = diff;
      best = index;
    }
  }
  return best;
}

/// 底栏浮层锚定：卡片中心对齐来源钮中心，钳进屏内边距；
/// 来源钮位置未知时贴左（倍速/清晰度）或贴右（设置/音量）。
/// 308 前直开子菜单一律贴左下 420 宽，右下音量钮弹出的
/// 档位面板与钮脱节占屏（Jordan PC 截图），故按来源锚定。
double anchoredPopoverLeft({
  required double screenWidth,
  required double inset,
  required double cardWidth,
  double? originCenterX,
  bool alignRight = false,
}) {
  final maxLeft = math.max(inset, screenWidth - inset - cardWidth);
  final left = originCenterX == null
      ? (alignRight ? maxLeft : inset)
      : originCenterX - cardWidth / 2;
  return left.clamp(inset, maxLeft).toDouble();
}

/// 竖向音量滑杆落点：轨道顶=max、底=0，拖/点位置换算音量。
double volumeFromSliderDy({
  required double dy,
  required double height,
  required double max,
}) {
  if (height <= 0 || max <= 0) return 0;
  return ((1 - dy / height) * max).clamp(0.0, max).toDouble();
}

/// TV 播放设置卡的行（弹幕设置、片头尾、倍速、清晰度、
/// 比例、音量、定时）。弹幕开关只留右侧「弹」钮与底栏
/// 弹幕钮（糖葫芦图），设置卡不再放第三个开关入口。
enum TvPlaybackSetting {
  danmakuSettings,
  skip,
  speed,
  quality,
  fit,
  volume,
  sleep,
}

class TvPlaybackSettingRow {
  const TvPlaybackSettingRow(this.setting, {required this.enabled});
  final TvPlaybackSetting setting;
  final bool enabled;
}

/// 设置行清单：弹幕设置仅站源支持弹幕时出现，比例仅非音频
/// 出现；倍速未就绪、清晰度未就绪/本地文件时禁用（同旧
/// 底栏口径）。
List<TvPlaybackSettingRow> tvPlaybackSettingRows({
  required bool danmakuSupported,
  required bool audio,
  required bool ready,
  required bool local,
}) => [
  if (danmakuSupported)
    const TvPlaybackSettingRow(
      TvPlaybackSetting.danmakuSettings,
      enabled: true,
    ),
  const TvPlaybackSettingRow(TvPlaybackSetting.skip, enabled: true),
  TvPlaybackSettingRow(TvPlaybackSetting.speed, enabled: ready),
  TvPlaybackSettingRow(TvPlaybackSetting.quality, enabled: ready && !local),
  if (!audio) const TvPlaybackSettingRow(TvPlaybackSetting.fit, enabled: true),
  const TvPlaybackSettingRow(TvPlaybackSetting.volume, enabled: true),
  const TvPlaybackSettingRow(TvPlaybackSetting.sleep, enabled: true),
];

/// 开卡落焦：记忆行仍可见且启用就落它，否则钳制到首个
/// 启用行（记忆行被条件隐藏/变禁用时不落空）。
int tvPlaybackSettingFocusIndex(
  List<TvPlaybackSettingRow> rows,
  TvPlaybackSetting? remembered,
) {
  final index = rows.indexWhere(
    (row) => row.setting == remembered && row.enabled,
  );
  if (index >= 0) return index;
  final first = rows.indexWhere((row) => row.enabled);
  return first < 0 ? 0 : first;
}

/// 卡内上下移动：钳制在首尾、跳过禁用行；无可达行时原地。
int tvPlaybackSettingMove(
  List<TvPlaybackSettingRow> rows,
  int from,
  int direction,
) {
  for (
    var index = from + direction;
    index >= 0 && index < rows.length;
    index += direction
  ) {
    if (rows[index].enabled) return index;
  }
  return from.clamp(0, rows.length - 1).toInt();
}

/// 聚焦行中途变禁用时移最近启用行（同距优先下方）。
int tvPlaybackSettingNearestEnabled(List<TvPlaybackSettingRow> rows, int from) {
  for (var distance = 1; distance < rows.length; distance++) {
    final down = from + distance;
    if (down < rows.length && rows[down].enabled) return down;
    final up = from - distance;
    if (up >= 0 && rows[up].enabled) return up;
  }
  return tvPlaybackSettingFocusIndex(rows, null);
}

enum _Menu { speed, quality, fit, skip, sleep, volume }

enum _SkipItem { intro, outro, clear }

final _arrows = {
  LogicalKeyboardKey.arrowUp,
  LogicalKeyboardKey.arrowDown,
  LogicalKeyboardKey.arrowLeft,
  LogicalKeyboardKey.arrowRight,
};

// TV 遥控只有确认/返回/上下左右：空格按确认键处理（部分
// 盒子 OK 发空格），不再无条件暂停——焦点在选集/设置钮或
// 菜单档位上按空格应激活该项，不是暂停（Jordan 定版）。
final _confirms = {
  LogicalKeyboardKey.enter,
  LogicalKeyboardKey.numpadEnter,
  LogicalKeyboardKey.select,
  LogicalKeyboardKey.gameButtonA,
  LogicalKeyboardKey.space,
};

class TelevisionPlayerPage extends StatefulWidget {
  const TelevisionPlayerPage({
    super.key,
    required this.handle,
    this.onMiniWindow,
    this.pcMode = false,
    this.pcFullscreen = false,
    this.onPcFullscreenChanged,
  });
  final PlaybackHandle handle;

  /// 小窗（PiP）入口：playback_page 持有 PictureInPicture，
  /// 可用时传入；不支持的设备传 null、不摆假钮。
  final VoidCallback? onMiniWindow;

  /// PC A 方案（window+pcTvLayout）：版式骨架与 TV 完全同族，
  /// 输入层换 PC 双模（鼠标移动显播控/单击显隐/双击全屏或
  /// 中间暂停/滚轮音量或滚动面板/右键菜单/空格暂停/F 全屏/
  /// M 静音/Esc 分层/方向键段表/焦点白边键盘显鼠标隐）。
  /// 遥控专属逻辑（六键/菜单键落下一集/overscan 边距）只在
  /// pcMode=false 时生效，TV 行为零改动。
  final bool pcMode;

  /// PC 入页即全屏（startFullscreen）时的初始全屏态。
  final bool pcFullscreen;
  final ValueChanged<bool>? onPcFullscreenChanged;

  @override
  State<TelevisionPlayerPage> createState() => _TelevisionPlayerPageState();
}

class _TelevisionPlayerPageState extends State<TelevisionPlayerPage>
    with WidgetsBindingObserver {
  final _surface = FocusNode(debugLabel: 'tv-player');
  final _bar = FocusNode(debugLabel: 'tv-player-bar');
  final _previous = FocusNode();
  final _play = FocusNode();
  final _next = FocusNode();
  final _speed = FocusNode();
  final _quality = FocusNode();
  final _fit = FocusNode();
  final _skip = FocusNode();
  final _danmakuSettings = FocusNode();
  final _sleep = FocusNode();
  final _volume = FocusNode();
  final _episodesButton = FocusNode();
  final _settingsButton = FocusNode();
  // 糖葫芦版式分区节点：顶栏/右侧弹幕/底栏左组/底栏右组。
  // 与设置卡行节点分开，同一 FocusNode 不能挂两个控件。
  final _backButton = FocusNode();
  final _castButton = FocusNode();
  final _danmakuToggle = FocusNode();
  final _danmakuTune = FocusNode();
  final _speedButton = FocusNode();
  final _qualityButton = FocusNode();
  final _danmakuButton = FocusNode();
  final _listenButton = FocusNode();
  final _immersiveButton = FocusNode();
  final _volumeButton = FocusNode();
  // 音量浮层滑杆单焦点：上下/左右调值、确认静音、返回关，
  // 不再是档位列表逐格移焦（308 紧凑竖滑杆）。
  final _volumeSlider = FocusNode(debugLabel: 'tv-player-volume');
  final _volumePopoverKey = GlobalKey<_VolumePopoverState>();
  final _fullscreenButton = FocusNode();
  final _miniButton = FocusNode(debugLabel: 'tv-player-mini');
  final _sourceButton = FocusNode();
  final _panelFocus = FocusNode(debugLabel: 'tv-player-episodes');
  final _retry = FocusNode();
  final _options = <FocusNode>[];
  final _menuScroll = ScrollController();
  final _settingsScroll = ScrollController();
  StreamSubscription<bool>? _playing;
  Player? _bound;
  Timer? _hideTimer;
  Timer? _seekCommit;
  Timer? _seekDisplay;
  Timer? _noticeTimer;
  String _notice = '';
  bool _visible = true;
  // 312定版(Jordan选B): TV OK纯暂停只显中心播放图标,
  // 不出顶/底菜单; 上下/菜单键呼全菜单, 左右仍快进退。
  bool _pausedCenterOnly = false;
  bool _failed = false;
  _Menu? _menu;
  // 子菜单上次渲染的档位表：开着时档位变多/变少（自动连播
  // 换集、自动换线后清晰度表变化）靠它把焦点跟随到同一档，
  // 不能只按下标认档位（新档插队会把焦点顶到别的档上）。
  List<Object>? _menuValues;
  bool _panel = false;
  // 选集面板打开时锚定的集表签名：面板开着时集表被换掉
  // （自动换线/换站/跨季）靠它察觉并把游标重锚到当前集，
  // 否则游标/分组停在旧表下标上越界崩或网格空白无高亮。
  List<Episode>? _panelTable;
  String? _panelDramaId;
  String? _panelLineId;
  // 播放设置卡与子菜单两级：_menu 开时卡仍在（子菜单卡内
  // 渲染），关子菜单回卡还焦该行，可连调多项。
  bool _settings = false;
  int _settingsIndex = 0;
  TvPlaybackSetting? _settingsMemory;
  bool _danmakuDialog = false;
  int _panelZone = 0; // 0 选集网格 / 1 片源线路 / 2 正倒序 / 3 选集分组 / 4 其他季（清晰度只在播放设置卡）
  int _groupIndex = 0;
  final _groupKeys = <GlobalKey>[];
  int _groupChipRevealed = -1;
  int _seasonIndex = 0;
  final _seasonKeys = <GlobalKey>[];
  int _seasonChipRevealed = -1;
  bool _switchingSeason = false;
  // 子菜单/弹幕弹窗来源钮：底栏直开回底栏钮，设置卡开回行。
  FocusNode? _menuOrigin;
  FocusNode? _danmakuOrigin;
  bool _exiting = false;
  bool _backGuard = false;
  Timer? _backGuardTimer;
  // 换线路浮钮防抢焦：记上一个真实焦点，浮钮 autofocus 抢
  // 焦时还回；用户主动上键进浮钮时 _allowSwitchLine 放行。
  FocusNode? _lastFocus;
  bool _allowSwitchLine = false;
  int _panelEpoch = 0;
  FocusNode? _barReturn;
  int _lineIndex = 0;
  int _panelIndex = 0;
  int _panelTop = 0;
  int _panelRows = 5;
  // 拖动/连按只动进度指示：目标走 ValueNotifier 局部刷新，
  // _seekShown 显隐翻转才 setState，不再每帧整页重建。
  final _seekTarget = ValueNotifier<Duration?>(null);
  Duration _seekFrom = Duration.zero;
  int _seekOffset = 0;
  bool _seekShown = false;
  // PC 双模状态（pcMode=false 时全程不参与，TV 零回归）。
  late bool _pcFullscreen = widget.pcFullscreen;
  bool _pcKeyboardFocus = true;
  bool _pcOverPanel = false;
  bool _pcOverCard = false;
  bool _pcProgressHover = false;
  bool _pcContextMenuOpen = false;
  Offset? _pcDoubleTapAt;
  int? _pcSecondaryPointer;
  Offset? _pcSecondaryDown;
  late final _pcInputs = PlayerInputController(
    session: () => _session,
    scope: PlayerInputScope.video,
    onFullscreen: _togglePcFullscreen,
    onHint: _sayNotice,
    forceDesktop: true,
  );

  bool get _pc => widget.pcMode;

  /// PC 窗口边距按窗口宽钳制（小窗不吃 TV overscan 58），
  /// TV 保持 televisionInset 不变。
  double get _inset {
    if (!_pc) return televisionInset;
    final width = MediaQuery.sizeOf(context).width;
    return width < 760
        ? 16
        : width < 1100
        ? 28
        : 40;
  }

  /// 焦点白边：TV 恒显；PC 键盘操作时显、鼠标操作时隐
  /// （hover 另有微亮高亮，不抢键盘焦点）。
  bool get _focusRingVisible => !_pc || _pcKeyboardFocus;

  PlaybackSession get _session => widget.handle.session;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _session.addListener(_changed);
    _session.skipNotice.addListener(_onSkipNotice);
    EpisodeOrder.reversed.addListener(_orderChanged);
    FocusManager.instance.addListener(_onFocusLost);
    _changed();
    _scheduleHide();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _play.requestFocus();
      _onSkipNotice();
    });
  }

  @override
  void didUpdateWidget(TelevisionPlayerPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.pcFullscreen != oldWidget.pcFullscreen &&
        widget.pcFullscreen != _pcFullscreen) {
      _pcFullscreen = widget.pcFullscreen;
    }
    if (!identical(oldWidget.handle.session, _session)) {
      oldWidget.handle.session.removeListener(_changed);
      oldWidget.handle.session.skipNotice.removeListener(_onSkipNotice);
      _session.addListener(_changed);
      _session.skipNotice.addListener(_onSkipNotice);
      _changed();
      WidgetsBinding.instance.addPostFrameCallback((_) => _onSkipNotice());
    }
  }

  /// 焦点掉回 scope 时收回：菜单显着落播放钮，藏着落画面
  /// 主体——否则 _key 根本收不到菜单键/方向键，遥控失联。
  /// 弹窗/换线路钮等真实焦点变化不触发（primary 非 scope）。
  void _onFocusLost() {
    final node = FocusManager.instance.primaryFocus;
    if (node?.debugLabel == switchLineFocusLabel) {
      // 换线路浮钮 autofocus 不抢焦：菜单/面板/设置开着且
      // 上一个焦点是真实控件时还焦原控件，六键入口是中央
      // 三钮上键（_allowSwitchLine 放行）。菜单藏着时浮钮
      // 是救援入口，照常拿焦。
      final previous = _lastFocus;
      if (!_allowSwitchLine &&
          (_visible || _panel || _settings || _menu != null) &&
          previous != null &&
          previous is! FocusScopeNode &&
          previous != _surface &&
          previous != _bar) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          if (FocusManager.instance.primaryFocus?.debugLabel !=
              switchLineFocusLabel) {
            return;
          }
          if (focusNodeAttached(previous) && previous.canRequestFocus) {
            previous.requestFocus();
          }
        });
      }
      _allowSwitchLine = false;
      return;
    }
    if (node != null && node is! FocusScopeNode) {
      _lastFocus = node;
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
      // 关子菜单/面板/设置卡的还焦 requestFocus 只排队微任务，
      // 同帧 postframe 里 primaryFocus 仍是 null：不先落待处理
      // 焦点，修复会误判掉焦并抢落播放钮，覆盖还焦目标
      // （倍速菜单 Esc 回倍速钮实测飞到中央播放钮）。
      FocusManager.instance.applyFocusChangesIfNeeded();
      final primary = FocusManager.instance.primaryFocus;
      if (primary != null && primary is! FocusScopeNode) return;
      if (_menu != null) {
        _repairMenuFocus();
      } else if (_panel) {
        _panelFocus.requestFocus();
      } else if (_settings) {
        _repairSettingsFocus();
      } else if (_visible) {
        _repairRowFocus();
      } else if (!_visible && _session.error == null) {
        _surface.requestFocus();
      }
    });
  }

  void _onSkipNotice() {
    if (!mounted) return;
    final message = _session.takePendingSkipNotice();
    if (message != null) _sayNotice(message);
  }

  void _sayNotice(String text) {
    _noticeTimer?.cancel();
    setState(() => _notice = text);
    _noticeTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _notice = '');
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_pc && _pcFullscreen) {
      // 退页不留窗口全屏（小窗中退页由 playback_page 还原，
      // 此处只在非小窗时退出，避免与迷你贴边还原打架）。
      if (!PictureInPicture.instance.window) {
        unawaited(
          WideWindow.instance.transition(
            () => setWindowFullScreen(false, waitForTransition: true),
          ),
        );
      }
      widget.onPcFullscreenChanged?.call(false);
    }
    _session.removeListener(_changed);
    _session.skipNotice.removeListener(_onSkipNotice);
    EpisodeOrder.reversed.removeListener(_orderChanged);
    FocusManager.instance.removeListener(_onFocusLost);
    unawaited(_playing?.cancel());
    _hideTimer?.cancel();
    _backGuardTimer?.cancel();
    _seekCommit?.cancel();
    _seekDisplay?.cancel();
    _seekTarget.dispose();
    _menuScroll.dispose();
    _settingsScroll.dispose();
    _noticeTimer?.cancel();
    for (final node in [
      _surface,
      _bar,
      _previous,
      _play,
      _next,
      _speed,
      _quality,
      _fit,
      _skip,
      _danmakuSettings,
      _sleep,
      _volume,
      _episodesButton,
      _settingsButton,
      _backButton,
      _castButton,
      _danmakuToggle,
      _danmakuTune,
      _speedButton,
      _qualityButton,
      _danmakuButton,
      _listenButton,
      _immersiveButton,
      _volumeButton,
      _volumeSlider,
      _fullscreenButton,
      _miniButton,
      _sourceButton,
      _panelFocus,
      _retry,
      ..._options,
    ]) {
      node.dispose();
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _session.setForeground(
      widget.pcMode ? playerVisible(state) : state == AppLifecycleState.resumed,
    );
  }

  void _changed() {
    final player = _session.player;
    if (!identical(player, _bound)) {
      _bound = player;
      unawaited(_playing?.cancel());
      _playing = player.stream.playing.listen((playing) {
        if (!mounted) return;
        if (playing) {
          _scheduleHide();
        } else if ((_session.paused && !_pausedCenterOnly) ||
            !_session.hasNextOrSeason) {
          // 纯暂停中心图标态不被playing流呼回全菜单(312定版);
          // 外部暂停/播完无下一集仍呼菜单给恢复入口。
          _reveal();
        }
        setState(() {});
      });
    }
    final failed = _session.error != null;
    if (failed == _failed) return;
    _failed = failed;
    // 报错先关弹幕弹窗，否则焦点被偷到弹窗后面的重试钮。
    if (failed && _danmakuDialog && mounted) {
      Navigator.of(context).pop();
    }
    // 报错清全部浮层状态（选集/设置卡/子菜单），焦点交重试钮。
    if (failed && (_panel || _settings || _menu != null)) {
      setState(() {
        _panel = false;
        _panelTable = null;
        _settings = false;
        _menu = null;
        _menuValues = null;
      });
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (failed) {
        _retry.requestFocus();
      } else {
        _reveal(force: true);
      }
    });
  }

  void _scheduleHide({Duration? delay}) {
    _hideTimer?.cancel();
    // PC 鼠标静止隐播控（2.5 秒）；TV 遥控 8 秒不变。
    _hideTimer = Timer(
      delay ?? Duration(seconds: _pc ? 2 : 8, milliseconds: _pc ? 500 : 0),
      () {
        if (!mounted ||
            !_visible ||
            _menu != null ||
            _settings ||
            _panel ||
            _pcContextMenuOpen ||
            !_session.player.state.playing ||
            _session.error != null) {
          return;
        }
        _hide();
      },
    );
  }

  void _hide() {
    _hideTimer?.cancel();
    _surface.requestFocus();
    setState(() {
      _visible = false;
      _pausedCenterOnly = !_pc && _session.paused;
      _panel = false;
      _panelTable = null;
      _settings = false;
      _menu = null;
      _menuValues = null;
    });
  }

  void _reveal({
    bool force = false,
    bool landingNext = false,
    bool focus = true,
  }) {
    _pausedCenterOnly = false;
    if (_visible && !force) {
      if (!focus) return _scheduleHide();
      if (landingNext && _menu == null && !_settings && !_panel) {
        // 菜单键定版：呼菜单不暂停、焦点落下一集再左右移；
        // 末集下一集禁用落播放钮。
        (_enabled(_next) ? _next : _play).requestFocus();
        return _scheduleHide();
      }
      // 菜单已显但焦点丢失（掉 scope/停画面）时菜单键/下键
      // 必须补落点：旧口径只续计时，方向键无处落、焦点
      // 不能动（Jordan 播放菜单键反馈）。
      _repairRowFocus();
      return _scheduleHide();
    }
    setState(() => _visible = true);
    if (focus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _visible && _menu == null && !_settings && !_panel) {
          final last = _lastFocus;
          final target = landingNext && _enabled(_next)
              ? _next
              : (last != null &&
                        _allControls.contains(last) &&
                        _enabled(last) &&
                        focusNodeAttached(last)
                    ? last
                    : _play);
          target.requestFocus();
        }
      });
    }
    _scheduleHide();
  }

  /// 播控焦点修复：菜单显着但焦点掉回 scope/画面时落回
  /// 上次控件（变禁用则落播放钮）。换线路钮、弹窗等真实
  /// 焦点不抢；设置卡/子菜单/选集面板开着时各有落点修复。
  void _repairRowFocus() {
    // 同 _onFocusLost：先落排队中的还焦请求再判掉焦。
    FocusManager.instance.applyFocusChangesIfNeeded();
    if (!mounted ||
        !_visible ||
        _menu != null ||
        _settings ||
        _panel ||
        _danmakuDialog ||
        _session.error != null) {
      return;
    }
    final node = FocusManager.instance.primaryFocus;
    if (_pc && !_pcKeyboardFocus) {
      // 鼠标显播控不抢焦点：焦点只兜底回画面主体保证键盘
      // 入口不断，白边保持隐藏，方向键按下再走段表。
      if (node == null || node is FocusScopeNode) _surface.requestFocus();
      return;
    }
    if (node == null || node is FocusScopeNode || node == _surface) {
      final last = _lastFocus;
      if (last != null &&
          _allControls.contains(last) &&
          _enabled(last) &&
          focusNodeAttached(last)) {
        last.requestFocus();
      } else {
        _play.requestFocus();
      }
    }
  }

  /// 播控行当前移焦起点：焦点真在播控钮上用它；焦点掉在
  /// 画面/scope/换线路浮钮（无高亮死焦）时用上次控件
  /// （变禁用/已卸载落播放钮）。方向键以它为起点同键移焦，
  /// 不先花一键修复焦点、第二键才动（豆包 P2-6）。
  FocusNode _rowOrigin() {
    final node = FocusManager.instance.primaryFocus;
    if (node != null && _allControls.contains(node) && _enabled(node)) {
      return node;
    }
    final last = _lastFocus;
    if (last != null &&
        _allControls.contains(last) &&
        _enabled(last) &&
        focusNodeAttached(last)) {
      return last;
    }
    return _play;
  }

  /// 暂停/继续统一入口（OK/媒体键/播放钮/双击）。
  /// TV 312定版(Jordan选B): 暂停纯暂停只显中心播放图标,
  /// 不出顶/底菜单; 上下/菜单键呼全菜单(呼出后暂停常显
  /// 可操作), 左右快进退, OK继续后中心图标消失菜单保持藏。
  /// PC不变: 暂停呼出播控, 继续按计时自动藏。
  void _togglePause() {
    _session.togglePlayback();
    if (_pc) {
      if (_session.paused) {
        _reveal();
      } else if (_visible) {
        _scheduleHide();
      }
      return;
    }
    if (_session.paused && (_panel || _settings || _menu != null)) {
      // 子菜单/选集/设置卡开着暂停保留层与焦点，不清上下文。
      _hideTimer?.cancel();
      return;
    }
    if (_session.paused) {
      _hideTimer?.cancel();
      _surface.requestFocus();
      setState(() {
        _visible = false;
        _pausedCenterOnly = true;
        _panel = false;
        _panelTable = null;
        _settings = false;
        _menu = null;
        _menuValues = null;
      });
    } else {
      if (_pausedCenterOnly) setState(() => _pausedCenterOnly = false);
      if (_visible) _scheduleHide();
    }
  }

  /// 返回（312定版，取代301直接退页）：子菜单/选集面板/
  /// 设置卡开着先关层；TV全菜单显示期间按返回只关菜单
  /// 不回详情（暂停时回中心图标态）；菜单藏着再按返回
  /// 才退页。顶栏返回钮是明确退出入口，不走此两段。
  void _back() {
    // 313真机路径：遥控返回=系统back(PopScope)且可能同帧
    // 送goBack键，旧口径键先关菜单、系统back再pop进详情。
    // 现goBack键不处理只走PopScope，并记关菜单时刻吞同帧
    // 重复pop；700ms后真按返回正常退页。
    _backGuard = true;
    _backGuardTimer?.cancel();
    _backGuardTimer = Timer(const Duration(milliseconds: 700), () {
      if (mounted) setState(() => _backGuard = false);
    });
    if (_menu != null) {
      _closeMenu();
    } else if (_panel) {
      _closePanel();
    } else if (_settings) {
      _closeSettings();
    } else if (!_pc && _visible) {
      _hide();
    }
  }

  /// TV 点按画面只显/隐菜单不暂停；纯暂停中心图标态点按
  /// 呼全菜单；菜单已呼出且暂停/报错/卡住时点按不藏。
  void _tapSurface() {
    if (_menu != null) {
      _closeMenu();
    } else if (_panel) {
      _closePanel();
    } else if (_settings) {
      _closeSettings();
    } else if (_visible &&
        !_session.paused &&
        !_session.stalled &&
        _session.ready) {
      _hide();
    } else {
      _reveal();
    }
  }

  void _doubleTapSurface() {
    // 菜单/选集面板开着时点面板外只关面板，不暂停、不翻转显隐；
    // 无面板时双击暂停/继续（TV 面单击只显隐菜单，遥控 OK 暂停不走这里）。
    if (_menu != null) return _closeMenu();
    if (_panel) return _closePanel();
    if (_settings) return _closeSettings();
    if (_pc) {
      // PC 双击：中间暂停/继续，其余区域进/出全屏
      // （单击只显隐播控不暂停，定版不变）。
      final at = _pcDoubleTapAt;
      final width = MediaQuery.sizeOf(context).width;
      if (at != null && at.dx > width / 3 && at.dx < width * 2 / 3) {
        _togglePause();
      } else {
        _togglePcFullscreen();
      }
      return;
    }
    _togglePause();
  }

  // ---- PC 双模（pcMode 专属，TV 不走这里） ----

  void _setPcFullscreen(bool value) {
    if (!_pc || _pcFullscreen == value) return;
    setState(() => _pcFullscreen = value);
    widget.onPcFullscreenChanged?.call(value);
    unawaited(
      WideWindow.instance.transition(
        () => setWindowFullScreen(value, waitForTransition: true),
      ),
    );
    _reveal(focus: _pcKeyboardFocus);
  }

  void _togglePcFullscreen() => _setPcFullscreen(!_pcFullscreen);

  /// 鼠标移动显播控、静止隐：移动不抢键盘焦点、白边隐藏；
  /// 面板/设置卡/子菜单/右键菜单开着时只续计时不藏层。
  void _pcHover(PointerHoverEvent event) {
    if (!_pc || _session.error != null) return;
    if (_pcKeyboardFocus) {
      setState(() => _pcKeyboardFocus = false);
    }
    if (!_visible) {
      setState(() => _visible = true);
      final node = FocusManager.instance.primaryFocus;
      if (node == null || node is FocusScopeNode) _surface.requestFocus();
    }
    _scheduleHide();
  }

  void _pcExit() {
    if (!_pc) return;
    // 移出窗口尽快隐播控（面板开着时 _scheduleHide 守卫不藏）。
    _scheduleHide(delay: const Duration(milliseconds: 300));
  }

  /// 滚轮：面板/设置卡上滚动面板，其余按桌面键位绑定
  /// （默认音量，可自定义，与旧 PC 面同口径）。
  void _pcWheel(PointerSignalEvent event) {
    if (!_pc || event is! PointerScrollEvent || event.scrollDelta.dy == 0) {
      return;
    }
    final down = event.scrollDelta.dy > 0;
    if (_panel && _pcOverPanel) {
      // 面板是游标分页（非滚动列表）：滚轮逐行移游标，
      // 可见行随游标滚动，与方向键上下同口径。
      final size = _groupEnd - _groupStart;
      if (size <= 0) return;
      final offset = (_offsetOf(_panelIndex) + (down ? 2 : -2))
          .clamp(0, size - 1)
          .toInt();
      setState(() {
        _panelZone = 0;
        _panelIndex = _indexAt(offset);
      });
      return;
    }
    if (_menu == _Menu.volume && _pcOverCard) {
      // 音量浮层上滚轮 ±5（与悬停音量钮同口径），不滚列表。
      _session.changeVolume(down ? -5 : 5);
      _volumePopoverKey.currentState?.refresh();
      return;
    }
    if ((_settings || _menu != null) && _pcOverCard) {
      final controller = _menu != null ? _menuScroll : _settingsScroll;
      if (controller.hasClients) {
        final position = controller.position;
        controller.jumpTo(
          (position.pixels + event.scrollDelta.dy).clamp(
            position.minScrollExtent,
            position.maxScrollExtent,
          ),
        );
      }
      return;
    }
    if (_panel || _settings || _menu != null) return;
    _pcInputs.wheel(event, context);
    _reveal(focus: false);
  }

  void _pcPointerDown(PointerDownEvent event) {
    if (!_pc) return;
    if (event.buttons == kSecondaryMouseButton) {
      _pcSecondaryPointer = event.pointer;
      _pcSecondaryDown = event.position;
      return;
    }
    // 中键/侧键走桌面键位绑定（默认未绑）；面板开着不触发。
    if (_panel || _settings || _menu != null) return;
    _pcInputs.pointerDown(event, context);
  }

  void _pcPointerUp(PointerUpEvent event) {
    if (!_pc || event.pointer != _pcSecondaryPointer) return;
    final down = _pcSecondaryDown;
    _pcSecondaryPointer = null;
    _pcSecondaryDown = null;
    if (down == null || (event.position - down).distance > kTouchSlop) {
      return;
    }
    unawaited(_showPcContextMenu(event.position));
  }

  void _pcPointerCancel(PointerCancelEvent event) {
    if (event.pointer == _pcSecondaryPointer) {
      _pcSecondaryPointer = null;
      _pcSecondaryDown = null;
    }
  }

  /// 右键菜单：复用已有动作（暂停/上下集/倍速/清晰度/选集/
  /// 弹幕/听剧/小窗/静音/全屏），不新造功能。面板开着时
  /// 右键先关层，与单击面板外同口径。
  PopupMenuItem<String> _pcMenuItem(
    String value,
    String label, {
    bool enabled = true,
  }) => PopupMenuItem(
    value: value,
    enabled: enabled,
    height: 40,
    child: Text(label, style: const TextStyle(fontSize: 15)),
  );

  Future<void> _showPcContextMenu(Offset position) async {
    if (!_pc || _pcContextMenuOpen || _session.error != null) return;
    if (_menu != null) return _closeMenu();
    if (_panel) return _closePanel();
    if (_settings) return _closeSettings();
    _reveal(focus: false);
    _hideTimer?.cancel();
    _pcContextMenuOpen = true;
    final size = MediaQuery.sizeOf(context);
    // 菜单项多：锚点钳进屏内并限高滚动，右键点在下半屏
    // 时末项（全屏）不能落到屏外点不到。
    final menuHeight = math.min(460.0, math.max(240.0, size.height - 24));
    final anchor = Offset(
      position.dx.clamp(12.0, math.max(12.0, size.width - 292)),
      position.dy.clamp(12.0, math.max(12.0, size.height - menuHeight - 12)),
    );
    String? picked;
    try {
      picked = await showMenu<String>(
        context: context,
        constraints: BoxConstraints(maxWidth: 280, maxHeight: menuHeight),
        position: RelativeRect.fromRect(
          Rect.fromPoints(anchor, anchor),
          Offset.zero & size,
        ),
        items: [
          _pcMenuItem('toggle', _session.paused ? tr('播放') : tr('暂停')),
          _pcMenuItem('previous', tr('上一集'), enabled: _session.hasPrevious),
          _pcMenuItem('next', tr('下一集'), enabled: _session.hasNextOrSeason),
          const PopupMenuDivider(height: 9),
          _pcMenuItem('speed', tr('倍速'), enabled: _session.ready),
          _pcMenuItem(
            'quality',
            tr('清晰度'),
            enabled: _session.ready && !_session.local,
          ),
          _pcMenuItem(
            'episodes',
            tr('选集'),
            enabled: _session.detail.episodes.isNotEmpty,
          ),
          _pcMenuItem('danmaku', tr('弹幕开关')),
          _pcMenuItem('listen', tr('听剧')),
          const PopupMenuDivider(height: 9),
          _pcMenuItem(
            'mute',
            _session.player.state.volume == 0 ? tr('取消静音') : tr('静音'),
          ),
          if (widget.onMiniWindow != null) _pcMenuItem('mini', tr('小窗播放')),
          _pcMenuItem('fullscreen', _pcFullscreen ? tr('退出全屏') : tr('全屏')),
        ],
      );
    } finally {
      _pcContextMenuOpen = false;
    }
    if (!mounted || picked == null) {
      if (mounted) _scheduleHide();
      return;
    }
    switch (picked) {
      case 'toggle':
        _togglePause();
      case 'previous':
        _episode(-1);
      case 'next':
        _episode(1);
      case 'speed':
        _openMenu(_Menu.speed, origin: _speedButton);
      case 'quality':
        _openMenu(_Menu.quality, origin: _qualityButton);
      case 'episodes':
        _openPanel();
      case 'danmaku':
        _toggleDanmaku();
        _scheduleHide();
      case 'listen':
        _toggleListen();
      case 'mute':
        _pcInputs.invoke(PlayerInputAction.mute);
        _scheduleHide();
      case 'mini':
        widget.onMiniWindow?.call();
      case 'fullscreen':
        _togglePcFullscreen();
    }
  }

  Duration? _seekFraction(double dx, double width) {
    final duration = _session.player.state.duration;
    if (!_session.ready || duration <= Duration.zero || width <= 0) return null;
    final fraction = (dx / width).clamp(0.0, 1.0);
    return Duration(milliseconds: (duration.inMilliseconds * fraction).round());
  }

  void _previewSeekAt(double dx, double width) {
    final target = _seekFraction(dx, width);
    if (target == null) return;
    _seekDisplay?.cancel();
    _seekCommit?.cancel();
    _scheduleHide();
    _seekTarget.value = target;
    if (!_seekShown) setState(() => _seekShown = true);
  }

  void _commitPointerSeek([Duration? target]) {
    final resolved = target ?? _seekTarget.value;
    if (resolved == null) return;
    _seekDisplay?.cancel();
    _seekCommit?.cancel();
    _scheduleHide();
    _seekTarget.value = resolved;
    if (_seekShown) setState(() => _seekShown = false);
    unawaited(_session.seekTo(resolved));
    _seekDisplay = Timer(const Duration(milliseconds: 250), () {
      if (mounted) _seekTarget.value = null;
    });
  }

  void _step(int seconds) {
    final state = _session.player.state;
    final duration = state.duration;
    if (!_session.ready || duration <= Duration.zero) return;
    if (!(_seekCommit?.isActive ?? false)) {
      _seekFrom = _seekTarget.value ?? state.position;
      _seekOffset = 0;
    }
    _seekOffset += seconds;
    final target = _seekFrom.inMilliseconds + _seekOffset * 1000;
    _seekDisplay?.cancel();
    _seekCommit?.cancel();
    _seekCommit = Timer(const Duration(milliseconds: 500), _commitSeek);
    _seekTarget.value = Duration(
      milliseconds: target.clamp(0, duration.inMilliseconds),
    );
    if (!_seekShown) setState(() => _seekShown = true);
    if (_visible) _scheduleHide();
  }

  void _commitSeek() {
    final target = _seekTarget.value;
    if (target == null) return;
    unawaited(_session.seekTo(target));
    _seekDisplay = Timer(const Duration(milliseconds: 1500), () {
      if (!mounted) return;
      _seekTarget.value = null;
      if (_seekShown) setState(() => _seekShown = false);
    });
  }

  void _episode(int direction) {
    if (direction < 0) {
      unawaited(_session.previous());
    } else {
      unawaited(_session.next());
    }
    _reveal();
  }

  void _toggleDanmaku() {
    if (_session.danmakuSupported) {
      unawaited(_change(_session.toggleDanmaku));
    } else {
      _sayNotice(tr('当前站源没有弹幕'));
    }
  }

  void _toggleListen() {
    final next = !_session.listenOnly;
    _session.setListenOnly(next);
    _sayNotice(next ? tr('听剧开 · 只留声音') : tr('听剧关'));
    _reveal();
  }

  void _startCast() {
    _hideTimer?.cancel();
    unawaited(
      startCast(context, _session).whenComplete(() {
        if (!mounted || _session.error != null) return;
        _reveal();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _visible && focusNodeAttached(_castButton)) {
            _castButton.requestFocus();
          }
        });
      }),
    );
  }

  /// 顶栏返回钮：浮层开着先关层，无浮层直接退出播放页
  /// （明确退出入口；遥控返回键先关菜单见 _back）。
  void _exitPage() {
    if (_menu != null || _panel || _settings) {
      _back();
      return;
    }
    setState(() => _exiting = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).maybePop();
    });
  }

  Future<void> _change(Future<void> Function() change) async {
    try {
      await change();
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('播放偏好未能保存，请重试'))));
    }
  }

  // 糖葫芦版式显式分区（方向键只走此表，不做几何猜测）：
  // 顶栏[返回,投屏] / 右侧弹幕[弹,弹幕设置] /
  // 中央[上一集,播放,下一集] / 底栏左[倍速,清晰度,弹幕] /
  // 底栏右[选集,听剧,小窗?,设置,沉浸观看] / 进度条。
  List<FocusNode> get _topRow => [_backButton, _castButton];
  List<FocusNode> get _danmakuSide => [_danmakuToggle, _danmakuTune];
  List<FocusNode> get _centerRow => [_previous, _play, _next];
  List<FocusNode> get _bottomLeft => [
    _speedButton,
    _qualityButton,
    _danmakuButton,
  ];
  List<FocusNode> get _bottomRight => [
    _episodesButton,
    _listenButton,
    if (widget.onMiniWindow != null) _miniButton,
    _settingsButton,
    // PC 底栏补音量/全屏钮（Jordan 2026-12-22 截图反馈缺失）；
    // TV 音量在设置卡、全屏本满屏，不摆重复钮。
    if (_pc) _volumeButton,
    if (_pc) _fullscreenButton,
    _immersiveButton,
  ];
  List<FocusNode> get _allControls => [
    ..._topRow,
    ..._danmakuSide,
    ..._centerRow,
    ..._bottomLeft,
    ..._bottomRight,
  ];

  bool _enabled(FocusNode node) =>
      node == _previous && _session.hasPrevious ||
      node == _next && _session.hasNextOrSeason ||
      node == _speed && _session.ready ||
      node == _speedButton && _session.ready ||
      node == _quality && _session.ready && !_session.local ||
      node == _qualityButton && _session.ready && !_session.local ||
      node == _castButton && castSupported ||
      node == _danmakuTune && _session.danmakuSupported ||
      node == _play ||
      node == _fit ||
      node == _skip ||
      node == _danmakuToggle ||
      node == _danmakuButton ||
      node == _danmakuSettings ||
      node == _sleep ||
      node == _volume ||
      node == _backButton ||
      node == _listenButton ||
      node == _miniButton && widget.onMiniWindow != null ||
      node == _immersiveButton ||
      node == _volumeButton && _pc ||
      node == _fullscreenButton && _pc ||
      node == _sourceButton && _session.canSwitchSourceManually ||
      node == _settingsButton ||
      node == _episodesButton && _session.detail.episodes.isNotEmpty;

  bool _focusFirstEnabled(List<FocusNode> candidates) {
    for (final node in candidates) {
      if (_enabled(node) && focusNodeAttached(node)) {
        node.requestFocus();
        return true;
      }
    }
    return false;
  }

  /// 分区边表：横向在组内顺序走（底栏左右组跨组相连，
  /// 中央下一集右进右侧弹幕、弹左回下一集），纵向按列
  /// 对应跨区；边缘停住不回绕。中央上键先给换线路浮钮
  /// （浮现时），否则进顶栏。底栏下键进进度条，进度条
  /// 上/下键回原钮（见 _key）。
  void _moveZone(FocusNode from, LogicalKeyboardKey key) {
    final left = key == LogicalKeyboardKey.arrowLeft;
    final right = key == LogicalKeyboardKey.arrowRight;
    final up = key == LogicalKeyboardKey.arrowUp;
    final down = key == LogicalKeyboardKey.arrowDown;
    if (left || right) {
      final direction = right ? 1 : -1;
      // 横向链：顶栏、右侧弹幕、中央、底栏整链各自成链；
      // 中央右端接右侧弹幕左端，底栏左组右端接右组左端。
      final chains = <List<FocusNode>>[
        _topRow,
        [..._centerRow, ..._danmakuSide],
        [..._bottomLeft, ..._bottomRight],
      ];
      for (final chain in chains) {
        final index = chain.indexOf(from);
        if (index < 0) continue;
        for (
          var i = index + direction;
          i >= 0 && i < chain.length;
          i += direction
        ) {
          if (_enabled(chain[i])) {
            chain[i].requestFocus();
            return;
          }
        }
        return; // 链端停住
      }
      return;
    }
    if (up) {
      if (_centerRow.contains(from)) {
        final line = _switchLineNode();
        if (line != null) {
          _allowSwitchLine = true;
          line.requestFocus();
          return;
        }
        _focusFirstEnabled(
          from == _next ? [_castButton, _backButton] : [_backButton],
        );
      } else if (_danmakuSide.contains(from)) {
        _focusFirstEnabled([_castButton, _backButton]);
      } else if (from == _speedButton) {
        _focusFirstEnabled([_previous, _play]);
      } else if (from == _qualityButton || from == _listenButton) {
        _play.requestFocus();
      } else if (_bottomLeft.contains(from) || _bottomRight.contains(from)) {
        _focusFirstEnabled([_next, _play]);
      }
      // 顶栏上键停住。
      return;
    }
    if (down) {
      if (from == _backButton) {
        _focusFirstEnabled([_previous, _play]);
      } else if (from == _castButton) {
        _focusFirstEnabled([_danmakuToggle, _next, _play]);
      } else if (_danmakuSide.contains(from)) {
        _focusFirstEnabled([..._bottomRight, _next]);
      } else if (from == _previous) {
        _focusFirstEnabled([_speedButton, _qualityButton, _danmakuButton]);
      } else if (from == _play) {
        _focusFirstEnabled([_qualityButton, _danmakuButton, _speedButton]);
      } else if (from == _next) {
        _focusFirstEnabled([..._bottomRight, _danmakuButton]);
      } else if (_bottomLeft.contains(from) || _bottomRight.contains(from)) {
        _barReturn = from;
        _bar.requestFocus();
      }
    }
  }

  /// 当前浮现的换线路钮节点（player_surface 内部节点，
  /// 靠 debugLabel 在焦点树里找）；没浮现返回 null。
  FocusNode? _switchLineNode() {
    for (final node in FocusManager.instance.rootScope.descendants) {
      if (node.debugLabel == switchLineFocusLabel && node.canRequestFocus) {
        return node;
      }
    }
    return null;
  }

  List<Object> _values(_Menu menu) => switch (menu) {
    _Menu.speed => playbackSpeeds.reversed.toList(),
    _Menu.quality => [..._session.qualities, 0],
    _Menu.fit => VideoFit.values,
    _Menu.skip => [
      _SkipItem.intro,
      _SkipItem.outro,
      if (_session.skipRange.enabled) _SkipItem.clear,
    ],
    _Menu.sleep => const [0, -1, 15, 30, 60, 90],
    // 未开音量增强时不摆 150/200 假档（选了会被钳回 100）。
    _Menu.volume => [
      for (final value in const [0, 30, 50, 80, 100, 150, 200])
        if (value <= _session.volumeMax) value,
    ],
  };

  Object? _selected(_Menu menu) => switch (menu) {
    _Menu.speed => _session.speed,
    _Menu.quality => _session.quality,
    _Menu.fit => _session.videoFit,
    _Menu.skip => null,
    _Menu.sleep => _session.sleepAtEpisodeEnd ? -1 : _session.sleepMinutes,
    _Menu.volume => _session.player.state.volume.round(),
  };

  FocusNode _button(_Menu menu) => switch (menu) {
    _Menu.speed => _speed,
    _Menu.quality => _quality,
    _Menu.fit => _fit,
    _Menu.skip => _skip,
    _Menu.sleep => _sleep,
    _Menu.volume => _volume,
  };

  List<TvPlaybackSettingRow> get _settingRows => tvPlaybackSettingRows(
    danmakuSupported: _session.danmakuSupported,
    audio: _session.audio,
    ready: _session.ready,
    local: _session.local,
  );

  FocusNode _settingNode(TvPlaybackSetting setting) => switch (setting) {
    TvPlaybackSetting.danmakuSettings => _danmakuSettings,
    TvPlaybackSetting.skip => _skip,
    TvPlaybackSetting.speed => _speed,
    TvPlaybackSetting.quality => _quality,
    TvPlaybackSetting.fit => _fit,
    TvPlaybackSetting.volume => _volume,
    TvPlaybackSetting.sleep => _sleep,
  };

  void _focusSettingRow(int index) {
    final rows = _settingRows;
    if (rows.isEmpty) return;
    final target = index.clamp(0, rows.length - 1).toInt();
    _settingsIndex = target;
    _settingsMemory = rows[target].setting;
    final node = _settingNode(rows[target].setting);
    if (focusNodeAttached(node)) node.requestFocus();
  }

  /// 打开播放设置卡：落记忆行，记忆行不可见/禁用钳制首个
  /// 启用行（见 tvPlaybackSettingFocusIndex）。
  void _openSettings() {
    _pcOverCard = false;
    _hideTimer?.cancel();
    setState(() {
      _settings = true;
      _visible = true;
      _menu = null;
      _menuValues = null;
      _panel = false;
      _panelTable = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_settings || _menu != null) return;
      _focusSettingRow(
        tvPlaybackSettingFocusIndex(_settingRows, _settingsMemory),
      );
    });
  }

  /// 关设置卡回底栏：还焦播放设置钮并恢复自动藏计时。
  void _closeSettings() {
    _pcOverCard = false;
    if (!_settings && _menu == null) return;
    setState(() {
      _settings = false;
      _menu = null;
      _menuValues = null;
    });
    if (_visible && focusNodeAttached(_settingsButton)) {
      _settingsButton.requestFocus();
    }
    _scheduleHide();
  }

  /// 设置行激活（搬旧底栏 pill onPressed）：弹幕设置开
  /// 现有 Dialog 还焦回行，其余开子菜单。
  void _pressSetting(TvPlaybackSetting setting) {
    final rows = _settingRows;
    final index = rows.indexWhere((row) => row.setting == setting);
    if (index >= 0) {
      _settingsIndex = index;
      _settingsMemory = setting;
    }
    switch (setting) {
      case TvPlaybackSetting.danmakuSettings:
        _openDanmakuSettings(origin: _danmakuSettings);
      case TvPlaybackSetting.skip:
        _openMenu(_Menu.skip);
      case TvPlaybackSetting.speed:
        _openMenu(_Menu.speed);
      case TvPlaybackSetting.quality:
        _openMenu(_Menu.quality);
      case TvPlaybackSetting.fit:
        _openMenu(_Menu.fit);
      case TvPlaybackSetting.volume:
        _openMenu(_Menu.volume);
      case TvPlaybackSetting.sleep:
        _openMenu(_Menu.sleep);
    }
  }

  /// 设置卡开时焦点修复：聚焦行变禁用移最近启用行，焦点
  /// 掉到 scope/画面/主行时落回记忆行。Dialog 与换线路钮
  /// 的焦点不抢。
  void _repairSettingsFocus() {
    FocusManager.instance.applyFocusChangesIfNeeded();
    if (!mounted ||
        !_settings ||
        _menu != null ||
        _danmakuDialog ||
        !_visible ||
        _session.error != null) {
      return;
    }
    final rows = _settingRows;
    if (rows.isEmpty) return;
    final node = FocusManager.instance.primaryFocus;
    final focused = rows.indexWhere((row) => _settingNode(row.setting) == node);
    if (focused >= 0) {
      if (rows[focused].enabled) {
        _settingsIndex = focused;
      } else {
        _focusSettingRow(tvPlaybackSettingNearestEnabled(rows, focused));
      }
      return;
    }
    if (node != null &&
        node is! FocusScopeNode &&
        node != _surface &&
        node != _bar &&
        !_allControls.contains(node)) {
      return;
    }
    final last = _settingsIndex.clamp(0, rows.length - 1).toInt();
    final memory = rows.indexWhere((row) => row.setting == _settingsMemory);
    // 记忆行还在且启用落它；变禁用落其最近启用行；已消失
    // 落原位置行（启用时）或其最近启用行，不跳回首行。
    _focusSettingRow(
      memory >= 0 && rows[memory].enabled
          ? memory
          : memory >= 0
          ? tvPlaybackSettingNearestEnabled(rows, memory)
          : rows[last].enabled
          ? last
          : tvPlaybackSettingNearestEnabled(rows, last),
    );
  }

  void _openDanmakuSettings({FocusNode? origin}) {
    _danmakuOrigin = origin;
    _hideTimer?.cancel();
    _danmakuDialog = true;
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(tr('弹幕设置')),
        content: SizedBox(
          width: 520,
          height: math.min(
            420.0,
            math.max(200.0, MediaQuery.sizeOf(dialogContext).height - 160),
          ),
          child: DanmakuSettingsList(
            session: _session,
            onFailure: () => _sayNotice(tr('播放偏好未能保存，请重试')),
          ),
        ),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(tr('关闭')),
            ),
          ),
        ],
      ),
    ).whenComplete(() {
      _danmakuDialog = false;
      if (mounted && _session.error == null) {
        // 还焦回来路钮：右侧弹钮或设置卡弹幕设置行。
        final origin = _danmakuOrigin;
        _danmakuOrigin = null;
        if (origin != null && focusNodeAttached(origin)) {
          origin.requestFocus();
        } else if (_settings && focusNodeAttached(_danmakuSettings)) {
          _danmakuSettings.requestFocus();
        }
        _scheduleHide();
      }
    });
  }

  /// 档位焦点节点按需补齐：菜单开着时档位可能变多（自动
  /// 连播/换线后清晰度表变长），只在开菜单时按当时档位数
  /// 分配会在 build 时下标越界红屏。
  void _ensureOptionNodes(int count) {
    while (_options.length < count) {
      _options.add(FocusNode());
    }
  }

  /// 当前档在档位表中的落点：不在表内（自定义倍速/音量）
  /// 落数值最近档，无选中概念（片头尾）落首项。
  int _menuSelectedIndex(_Menu menu, List<Object> values) {
    final selected = _selected(menu);
    var index = selected == null ? 0 : values.indexOf(selected);
    if (index < 0 && selected is num) {
      index = nearestMenuIndex(values, selected);
    }
    return index < 0 ? 0 : index;
  }

  /// 子菜单渲染前同步档位表：补齐焦点节点防越界；档位表
  /// 变了（变多/变少/插队）时焦点跟随原来那一档归位，原档
  /// 消失落当前档。焦点在别处（换线路钮/弹窗）时不抢焦，
  /// 只补节点。build/按键期调用，只改字段不 setState；
  /// 档位表变了且焦点在菜单内时返回归位后的焦点下标，
  /// 按键处理以它为移动起点，不拿旧表下标。
  int? _syncMenuValues(_Menu menu, List<Object> values) {
    _ensureOptionNodes(
      menu == _Menu.skip ? _SkipItem.values.length : values.length,
    );
    final previous = _menuValues;
    _menuValues = List<Object>.of(values);
    if (previous == null ||
        previous.length == values.length &&
            previous.indexed.every((entry) => entry.$2 == values[entry.$1])) {
      return null;
    }
    if (values.isEmpty) return null;
    final focused = _options.indexWhere((node) => node.hasPrimaryFocus);
    final node = FocusManager.instance.primaryFocus;
    if (focused < 0 &&
        node != null &&
        node is! FocusScopeNode &&
        node != _surface) {
      return null;
    }
    final focusedValue = focused >= 0 && focused < previous.length
        ? previous[focused]
        : null;
    var target = focusedValue == null ? -1 : values.indexOf(focusedValue);
    if (target < 0) {
      // 原档消失或焦点已丢：落当前档；片头尾无当前档概念，
      // 钳制到原位置的最近合法项。
      target = _selected(menu) == null
          ? focused.clamp(0, values.length - 1).toInt()
          : _menuSelectedIndex(menu, values);
    }
    if (target == focused) return target;
    final targetValue = values[target];
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _menu != menu) return;
      // 期间用户已用方向键移焦就别把焦点拽回原档。
      final primary = FocusManager.instance.primaryFocus;
      if (primary != node && _options.contains(primary)) return;
      // 回调时档位表可能又变了：按档位值重新定位，不认旧下标。
      final current = _values(menu);
      final index = current.indexOf(targetValue);
      if (index < 0) return;
      _ensureOptionNodes(current.length);
      if (focusNodeAttached(_options[index])) {
        _options[index].requestFocus();
      }
    });
    return target;
  }

  /// 子菜单焦点修复：聚焦档位卸载/列表缩短掉 scope 时落回
  /// 当前档（与 _openMenu 落点同口径），方向键不失联。
  void _repairMenuFocus() {
    FocusManager.instance.applyFocusChangesIfNeeded();
    final menu = _menu;
    if (!mounted || menu == null || _danmakuDialog) return;
    final node = FocusManager.instance.primaryFocus;
    if (node != null && node is! FocusScopeNode && node != _surface) return;
    if (menu == _Menu.volume) {
      if (focusNodeAttached(_volumeSlider)) _volumeSlider.requestFocus();
      return;
    }
    final values = _values(menu);
    if (values.isEmpty) return;
    _ensureOptionNodes(values.length);
    _options[_menuSelectedIndex(menu, values)].requestFocus();
  }

  /// 底栏直开钮再点一次关浮层（点外/Esc 之外同钮切换，
  /// 与设置钮 toggle 同口径）；设置卡内开子菜单不走这里。
  void _toggleMenu(_Menu menu, {required FocusNode origin}) {
    if (_menu == menu) {
      // 设置卡内开的同名子菜单点底栏钮也关回卡，不重开。
      _closeMenu();
    } else {
      // 底栏直开与设置卡互斥：不清 _settings 卡会锚到
      // 设置钮、关菜单又跳回卡，与点按的钮脱节。
      if (_settings) setState(() => _settings = false);
      _openMenu(menu, origin: origin);
    }
  }

  void _openMenu(_Menu menu, {FocusNode? origin}) {
    _menuOrigin = origin;
    final values = _values(menu);
    _ensureOptionNodes(
      menu == _Menu.skip ? _SkipItem.values.length : values.length,
    );
    _menuValues = List<Object>.of(values);
    _hideTimer?.cancel();
    // 子菜单卡渲染：设置卡开着时卡内替换行列表，底栏直开
    // 时独立小卡（_settings 保持 false，关菜单回底栏钮）。
    // 只清选集面板。
    setState(() {
      _menu = menu;
      _panel = false;
      _panelTable = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _menu == menu) {
        if (menu == _Menu.volume) {
          // 滑杆落当前值：焦点在滑杆上，上下直接调值。
          if (focusNodeAttached(_volumeSlider)) {
            _volumeSlider.requestFocus();
          }
          return;
        }
        // 上个菜单的滚动位置不带过来；落焦后 onFocusChange
        // 会把选中档滚入可见区。落点按回调时的档位表算，
        // 开菜单到首帧之间档位变了也不落错档/越界。
        if (_menuScroll.hasClients) _menuScroll.jumpTo(0);
        final current = _values(menu);
        if (current.isEmpty) return;
        _ensureOptionNodes(current.length);
        _options[_menuSelectedIndex(menu, current)].requestFocus();
      }
    });
  }

  /// 只关子菜单回设置卡：行在子菜单期间未挂载，还焦须等
  /// 下一帧行重挂载后验 attached 再落（值已刷新，可连调）。
  void _closeMenu({bool refocus = true}) {
    final menu = _menu;
    if (menu == null) return;
    setState(() {
      _menu = null;
      _menuValues = null;
    });
    if (refocus) {
      // 还焦回来路：底栏直开回底栏钮，设置卡开回该行。
      final node = _menuOrigin ?? _button(menu);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _menu == null && focusNodeAttached(node)) {
          node.requestFocus();
        }
      });
    }
    _menuOrigin = null;
    _scheduleHide();
  }

  void _pick(_Menu menu, Object value) {
    if (menu == _Menu.skip) {
      unawaited(_applySkipItem(value as _SkipItem));
      return;
    }
    _closeMenu();
    unawaited(
      _change(
        () => switch (menu) {
          _Menu.speed => _session.setSpeed(value as double),
          _Menu.quality => _session.setQuality(value as int),
          _Menu.fit => _session.setVideoFit(value as VideoFit),
          _Menu.skip => Future<void>.value(),
          _Menu.sleep => Future<void>.sync(
            () => _session.setSleepTimer(
              minutes: (value as int) > 0 ? value : 0,
              episodeEnd: value == -1,
            ),
          ),
          _Menu.volume => Future<void>.sync(
            () => _session.setVolume((value as int).toDouble()),
          ),
        },
      ),
    );
  }

  // 选集面板底部只放片源：多线路时接真实片源切换（detail.playLines +
  // session.switchLine），单线路只展示片源名。清晰度已在播放设置卡有带
  // 当前值的入口，面板内不重复。

  bool get _hasSeasons => _session.detail.seasons.length > 1;
  int get _currentSeasonIndex => math.max(
    0,
    _session.detail.seasons.indexWhere(
      (season) => season.drama.id == _session.detail.drama.id,
    ),
  );

  // 区间与 TV 详情页共用 tvEpisodeRangeSize=50（1-50、51-100…），
  // 不再是手机/PC 的 20 一组；两处同常量，改一处两处同步。
  bool get _grouped => _session.detail.episodes.length > tvEpisodeRangeSize;
  int get _groupCount => episodeGroupCount(
    _session.detail.episodes.length,
    size: tvEpisodeRangeSize,
  );
  int get _groupStart => _grouped ? _groupIndex * tvEpisodeRangeSize : 0;
  int get _groupEnd => math.min(
    _groupStart + tvEpisodeRangeSize,
    _session.detail.episodes.length,
  );

  bool get _reversed => EpisodeOrder.reversed.value;

  int _offsetOf(int index) => episodeOffsetOfIndex(
    _session.detail.episodes.length,
    index,
    _reversed,
    size: tvEpisodeRangeSize,
  );

  int _indexAt(int offset) => episodeIndexAtOffset(
    _session.detail.episodes.length,
    _groupIndex,
    offset,
    _reversed,
    size: tvEpisodeRangeSize,
  );

  /// 选集面板下标归位：面板开着时集表被换掉（自动换线/换站/
  /// 跨季连播，集数可能更少）游标/分组/线路/季全部重锚到
  /// 当前集，焦点高亮可见；集表没换只钳制陈旧下标（季表
  /// 异步到达、线路变单条等），不打扰正在浏览的游标。
  /// build/按键期调用，只改字段不 setState。
  void _reconcilePanel() {
    if (!_panel) return;
    final detail = _session.detail;
    final episodes = detail.episodes;
    final tableChanged =
        !identical(_panelTable, episodes) ||
        _panelDramaId != detail.drama.id ||
        _panelLineId != detail.lineId;
    _panelTable = episodes;
    _panelDramaId = detail.drama.id;
    _panelLineId = detail.lineId;
    if (episodes.isEmpty) {
      _panelIndex = 0;
      _groupIndex = 0;
      _panelTop = 0;
      _lineIndex = 0;
      _seasonIndex = 0;
      _panelZone = 0;
      return;
    }
    if (tableChanged) {
      _panelIndex = _session.index;
      _groupIndex = _panelIndex ~/ tvEpisodeRangeSize;
      _lineIndex = math.max(
        0,
        detail.playLines.indexWhere((line) => line.id == detail.lineId),
      );
      _seasonIndex = _currentSeasonIndex;
      _groupChipRevealed = -1;
      _seasonChipRevealed = -1;
      final row = _offsetOf(_panelIndex) ~/ 2;
      final maxTop = math.max(
        0,
        ((_groupEnd - _groupStart) + 1) ~/ 2 - _panelRows,
      );
      _panelTop = (row - _panelRows ~/ 2).clamp(0, maxTop).toInt();
    } else {
      _panelIndex = _panelIndex.clamp(0, episodes.length - 1).toInt();
      if (_panelIndex < _groupStart || _panelIndex >= _groupEnd) {
        _groupIndex = _panelIndex ~/ tvEpisodeRangeSize;
      }
      _groupIndex = _groupIndex.clamp(0, math.max(0, _groupCount - 1)).toInt();
      _lineIndex = detail.playLines.isEmpty
          ? 0
          : _lineIndex.clamp(0, detail.playLines.length - 1).toInt();
      _seasonIndex = detail.seasons.isEmpty
          ? 0
          : _seasonIndex.clamp(0, detail.seasons.length - 1).toInt();
      final rows = ((_groupEnd - _groupStart) + 1) ~/ 2;
      _panelTop = _panelTop.clamp(0, math.max(0, rows - 1)).toInt();
    }
    // 不存在的区不许停留：焦点会落在没渲染的控件上看不见。
    if ((_panelZone == 1 && !_hasLines) ||
        (_panelZone == 2 && episodes.length <= 1) ||
        (_panelZone == 3 && !_grouped) ||
        (_panelZone == 4 && !_hasSeasons)) {
      _panelZone = 0;
    }
  }

  void _orderChanged() {
    if (!mounted || _session.detail.episodes.isEmpty) return;
    // 集表刚换掉又切正倒序时先归位，分组/行数才算得对。
    _reconcilePanel();
    setState(() {
      _groupChipRevealed = -1;
      _panelIndex = _panelIndex.clamp(0, _session.detail.episodes.length - 1);
      // 焦点集展示行变了，把它滚回面板可见行内。
      final row = _offsetOf(_panelIndex) ~/ 2;
      _panelTop = (row - _panelRows ~/ 2)
          .clamp(
            0,
            math.max(0, ((_groupEnd - _groupStart) + 1) ~/ 2 - _panelRows),
          )
          .toInt();
    });
  }

  void _openPanel() {
    _pcOverPanel = false;
    final episodes = _session.detail.episodes;
    if (episodes.isEmpty) return;
    _hideTimer?.cancel();
    _groupIndex = (_session.index ~/ tvEpisodeRangeSize).clamp(
      0,
      math.max(0, _groupCount - 1),
    );
    // 面板重开胶囊行滚动位置已重置，当前组重新滚入可见。
    _groupChipRevealed = -1;
    _seasonChipRevealed = -1;
    _seasonIndex = _currentSeasonIndex;
    final row = _offsetOf(_session.index) ~/ 2;
    final maxTop = math.max(
      0,
      ((_groupEnd - _groupStart) + 1) ~/ 2 - _panelRows,
    );
    _panelEpoch++;
    setState(() {
      _panel = true;
      _panelTable = episodes;
      _panelDramaId = _session.detail.drama.id;
      _panelLineId = _session.detail.lineId;
      _visible = true;
      _menu = null;
      _menuValues = null;
      _settings = false;
      _panelZone = 0;
      _lineIndex = math.max(
        0,
        _session.detail.playLines.indexWhere(
          (line) => line.id == _session.detail.lineId,
        ),
      );
      _panelIndex = _session.index;
      _panelTop = (row - _panelRows ~/ 2).clamp(0, maxTop).toInt();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _panel) _panelFocus.requestFocus();
    });
  }

  /// 关闭面板并还焦：默认回「选集」按钮，选集播放后回播放键。
  void _closePanel({FocusNode? target}) {
    _pcOverPanel = false;
    if (!_panel) return;
    setState(() {
      _panel = false;
      _panelTable = null;
    });
    (target ?? _episodesButton).requestFocus();
    _scheduleHide();
  }

  void _pickEpisode(int index) {
    // 集表刚换掉的确认键不能拿旧下标播错集/越界：越界时
    // 落归位后的游标集；点按的合法集号照常播那一集。
    _reconcilePanel();
    var target = index;
    if (target < 0 || target >= _session.detail.episodes.length) {
      target = _panelIndex;
    }
    if (target < 0 || target >= _session.detail.episodes.length) return;
    if (target != _session.index) unawaited(_session.play(target));
    _closePanel(target: _play);
  }

  bool get _hasLines => _session.detail.playLines.length > 1;

  void _pickLine(int index) {
    final lines = _session.detail.playLines;
    if (index < 0 || index >= lines.length) return;
    _session.switchLine(lines[index].id);
    setState(() {
      _lineIndex = index;
      _panelIndex = _session.index
          .clamp(0, _session.detail.episodes.length - 1)
          .toInt();
      _groupIndex = (_panelIndex ~/ tvEpisodeRangeSize).clamp(
        0,
        math.max(0, _groupCount - 1),
      );
      _panelTop = 0;
    });
  }

  /// 选集面板里切其他季：与手机/平板播放页同口径走
  /// session.playSeason（续播该季进度）。当前季确认回网格，
  /// 待上线季只提示不切；切换成功关面板回播放键直接播，
  /// 失败留面板提示，不把人扔回底栏。
  void _pickSeason(int index) {
    final seasons = _session.detail.seasons;
    if (index < 0 || index >= seasons.length || _switchingSeason) return;
    final season = seasons[index];
    if (season.drama.id == _session.detail.drama.id) {
      setState(() => _panelZone = 0);
      return;
    }
    if (season.upcoming) {
      _sayNotice(tr('{0} · 待上线', [season.label]));
      return;
    }
    _switchingSeason = true;
    final epoch = _panelEpoch;
    unawaited(
      _session.playSeason(season).then((ok) {
        _switchingSeason = false;
        if (!mounted) return;
        if (ok) {
          _seasonIndex = _currentSeasonIndex;
          // 只关同一次打开的面板：切换中关掉重开的新面板
          // 不能被异步成功关掉抢焦。
          if (_panel && epoch == _panelEpoch) {
            _closePanel(target: _play);
          }
        } else if (_panel && epoch == _panelEpoch) {
          _sayNotice(tr('{0}切换失败，请稍后重试', [season.label]));
          _panelFocus.requestFocus();
        }
      }),
    );
  }

  void _selectGroup(int group) {
    final next = group.clamp(0, math.max(0, _groupCount - 1)).toInt();
    if (next == _groupIndex) return;
    _groupIndex = next;
    _panelTop = 0;
    // 落点：当前播放集在本组则停它，否则停本组第一集。
    _panelIndex = _session.index >= _groupStart && _session.index < _groupEnd
        ? _session.index
        : _indexAt(0);
  }

  KeyEventResult _panelKey(LogicalKeyboardKey key, bool down) {
    // 按键可能赶在集表变化后的重建之前：先归位再处理，
    // 确认/方向键都不能拿旧表下标。
    _reconcilePanel();
    if (key == LogicalKeyboardKey.escape) {
      if (down) _closePanel();
      return KeyEventResult.handled;
    }
    if (_session.detail.episodes.isEmpty) return KeyEventResult.handled;
    if (_confirms.contains(key)) {
      if (down) {
        switch (_panelZone) {
          case 2:
            // 单集没有正倒序切换钮（不渲染）：绝不能盲切顺序，
            // 焦点回选集网格。
            if (_session.detail.episodes.length > 1) {
              EpisodeOrder.toggle();
            } else {
              setState(() => _panelZone = 0);
            }
          case 3:
            setState(() => _panelZone = 0);
          case 4:
            _pickSeason(_seasonIndex);
          case 1:
            _pickLine(_lineIndex);
          default:
            _pickEpisode(_panelIndex);
        }
      }
      return KeyEventResult.handled;
    }
    if (!_arrows.contains(key)) return KeyEventResult.ignored;
    final count = _session.detail.episodes.length;
    setState(() {
      // 不存在的区（单集的正倒序、未分组的分组行）不许停留：
      // 焦点会落在没渲染的控件上看不见。先归位到选集网格，
      // 再按本次方向键正常移动。
      if ((_panelZone == 1 && !_hasLines) ||
          (_panelZone == 2 && count <= 1) ||
          (_panelZone == 3 && !_grouped) ||
          (_panelZone == 4 && !_hasSeasons)) {
        _panelZone = 0;
      }
      if (_panelZone == 2) {
        if (key == LogicalKeyboardKey.arrowDown) {
          _panelZone = _hasSeasons ? 4 : (_grouped ? 3 : 0);
        }
        return;
      }
      if (_panelZone == 4) {
        switch (key) {
          case LogicalKeyboardKey.arrowLeft:
            _seasonIndex = math.max(0, _seasonIndex - 1);
          case LogicalKeyboardKey.arrowRight:
            _seasonIndex = math.min(
              _session.detail.seasons.length - 1,
              _seasonIndex + 1,
            );
          case LogicalKeyboardKey.arrowUp:
            if (count > 1) _panelZone = 2;
          case LogicalKeyboardKey.arrowDown:
            _panelZone = _grouped ? 3 : 0;
          default:
            break;
        }
        return;
      }
      if (_panelZone == 3) {
        switch (key) {
          case LogicalKeyboardKey.arrowLeft:
            _selectGroup(_groupIndex + (_reversed ? 1 : -1));
          case LogicalKeyboardKey.arrowRight:
            _selectGroup(_groupIndex + (_reversed ? -1 : 1));
          case LogicalKeyboardKey.arrowUp:
            _panelZone = _hasSeasons ? 4 : 2;
          case LogicalKeyboardKey.arrowDown:
            _panelZone = 0;
          default:
            break;
        }
        return;
      }
      if (_panelZone == 1) {
        switch (key) {
          case LogicalKeyboardKey.arrowLeft:
            _lineIndex = math.max(0, _lineIndex - 1);
          case LogicalKeyboardKey.arrowRight:
            _lineIndex = math.min(
              _session.detail.playLines.length - 1,
              _lineIndex + 1,
            );
          case LogicalKeyboardKey.arrowUp:
            _panelZone = 0;
          default:
            break;
        }
        return;
      }
      final offset = _offsetOf(_panelIndex);
      final size = _groupEnd - _groupStart;
      switch (key) {
        case LogicalKeyboardKey.arrowLeft:
          _panelIndex = (_panelIndex + (_reversed ? 1 : -1)).clamp(
            0,
            count - 1,
          );
        case LogicalKeyboardKey.arrowRight:
          _panelIndex = (_panelIndex + (_reversed ? -1 : 1)).clamp(
            0,
            count - 1,
          );
        case LogicalKeyboardKey.arrowUp:
          if (offset >= 2) {
            _panelIndex = _indexAt(offset - 2);
          } else if (_grouped) {
            _panelZone = 3;
          } else if (_hasSeasons) {
            _panelZone = 4;
          } else if (count > 1) {
            _panelZone = 2;
          }
        // 单集：上方没有正倒序区，焦点原地留在这一集上可见。
        case LogicalKeyboardKey.arrowDown:
          if (offset + 2 < size) {
            _panelIndex = _indexAt(offset + 2);
          } else if (offset ~/ 2 < (size - 1) ~/ 2) {
            _panelIndex = _indexAt(size - 1);
          } else if (_hasLines) {
            _panelZone = 1;
            _lineIndex = math.max(
              0,
              _session.detail.playLines.indexWhere(
                (line) => line.id == _session.detail.lineId,
              ),
            );
          }
        default:
          break;
      }
      _groupIndex = (_panelIndex ~/ tvEpisodeRangeSize).clamp(
        0,
        math.max(0, _groupCount - 1),
      );
      final row = _offsetOf(_panelIndex) ~/ 2;
      if (row < _panelTop) _panelTop = row;
      if (row >= _panelTop + _panelRows) {
        _panelTop = row - _panelRows + 1;
      }
    });
    return KeyEventResult.handled;
  }

  Future<void> _stepSkip({required bool intro, required int delta}) async {
    final range = _session.skipRange;
    final current = intro ? range.introSeconds : range.outroSeconds;
    final next = (current + delta).clamp(0, dramaSkipMaxSeconds);
    if (next == current) return;
    await _change(() async {
      if (intro) {
        await _session.setIntroSeconds(next);
        _sayNotice(
          next > 0 ? tr('已设片头 {0}', [formatSkipClock(next)]) : tr('已关闭跳过片头'),
        );
      } else {
        await _session.setOutroSeconds(next);
        _sayNotice(
          next > 0 ? tr('已设片尾 {0}', [formatSkipClock(next)]) : tr('已关闭跳过片尾'),
        );
      }
    });
  }

  Future<void> _applySkipItem(_SkipItem item) async {
    switch (item) {
      case _SkipItem.intro:
        final seconds = _session.captureIntroSeconds();
        await _change(() async {
          await _session.setIntroSeconds(seconds);
          _sayNotice(
            seconds > 0
                ? tr('已设片头 {0}', [formatSkipClock(seconds)])
                : tr('已关闭跳过片头'),
          );
        });
      case _SkipItem.outro:
        final seconds = _session.captureOutroSeconds();
        if (seconds == null) {
          _sayNotice(tr('暂未获取到视频时长'));
          return;
        }
        await _change(() async {
          await _session.setOutroSeconds(seconds);
          _sayNotice(
            seconds > 0
                ? tr('已设片尾 {0}', [formatSkipClock(seconds)])
                : tr('已关闭跳过片尾'),
          );
        });
      case _SkipItem.clear:
        _closeMenu();
        await _change(() async {
          await _session.clearSkipRange();
          _sayNotice(tr('已关闭跳过片头片尾'));
        });
    }
  }

  /// 失败层显式段表：层内可聚焦钮按渲染位置（先行后列）
  /// 排序，左右/上下在表内钳制移动，不走几何遍历猜测；
  /// 确认放行给钮，返回退出（PopScope canPop）。候选只认
  /// 本页子树内当前路由可见节点（与 focus_ring 同口径：
  /// 非当前 ModalRoute/ExcludeFocus/Offstage/Visibility
  /// 隐藏/屏外/整屏容器全过滤），失败层钮优先成表——
  /// 此前全树收集会落到下层路由/屏外节点。方向 repeat
  /// 与面板一致连续移焦（调用方 down 含 repeat）。
  KeyEventResult _failureKey(LogicalKeyboardKey key, bool down) {
    if (!_arrows.contains(key)) return KeyEventResult.ignored;
    if (!down) return KeyEventResult.handled;
    final failureNodes = <FocusNode>[];
    final pageNodes = <FocusNode>[];
    for (final node in FocusManager.instance.rootScope.descendants) {
      if (node is FocusScopeNode ||
          !node.canRequestFocus ||
          node.skipTraversal ||
          node == _surface ||
          node == _bar ||
          node == _panelFocus ||
          _allControls.contains(node)) {
        continue;
      }
      final nodeContext = node.context;
      if (nodeContext == null || !nodeContext.mounted) continue;
      var insidePage = false;
      var insideFailure = false;
      var hidden = false;
      nodeContext.visitAncestorElements((element) {
        if (element == context) insidePage = true;
        final widget = element.widget;
        if (widget is PlaybackFailure) insideFailure = true;
        if ((widget is ExcludeFocus && widget.excluding) ||
            (widget is Offstage && widget.offstage) ||
            (widget is Visibility && !widget.visible)) {
          hidden = true;
        }
        return element != context;
      });
      if (!insidePage || hidden) continue;
      final route = ModalRoute.of(nodeContext);
      if (route != null && !route.isCurrent) continue;
      final box = nodeContext.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) continue;
      if (box.size.isEmpty) continue;
      final rect = box.localToGlobal(Offset.zero) & box.size;
      final view = View.of(nodeContext);
      final viewport =
          Offset.zero & (view.physicalSize / view.devicePixelRatio);
      if (!rect.overlaps(viewport.inflate(4))) continue;
      if (rect.width > viewport.width * .9 &&
          rect.height > viewport.height * .9) {
        continue;
      }
      (insideFailure ? failureNodes : pageNodes).add(node);
    }
    final nodes = (failureNodes.isNotEmpty ? failureNodes : pageNodes)
      ..sort((a, b) {
        final dy = a.rect.top.compareTo(b.rect.top);
        return dy != 0 && (a.rect.top - b.rect.top).abs() > 8
            ? dy
            : a.rect.left.compareTo(b.rect.left);
      });
    if (nodes.isEmpty) return KeyEventResult.handled;
    final primary = FocusManager.instance.primaryFocus;
    final current = primary == null ? -1 : nodes.indexOf(primary);
    final step =
        key == LogicalKeyboardKey.arrowRight ||
            key == LogicalKeyboardKey.arrowDown
        ? 1
        : -1;
    final target = current < 0
        ? 0
        : (current + step).clamp(0, nodes.length - 1).toInt();
    nodes[target].requestFocus();
    return KeyEventResult.handled;
  }

  /// PC 键盘层：空格暂停（面板/菜单/设置开着时空格=确认，
  /// 与 TV 同口径）、F 全屏、M 静音及其余桌面键位绑定
  /// （可自定义，与旧 PC 面同表）；方向键走 TV 段表
  /// （播控显移焦、隐左右快进快退）、回车=确认、Esc 先关
  /// 面板/退全屏再退页。返回 null 表示交回 TV 段表逻辑。
  KeyEventResult? _pcKey(KeyEvent event) {
    final key = event.logicalKey;
    final down = event is KeyDownEvent;
    final keyboard = HardwareKeyboard.instance;
    final modified =
        keyboard.isControlPressed ||
        keyboard.isAltPressed ||
        keyboard.isMetaPressed;
    if (down && !_pcKeyboardFocus) {
      setState(() => _pcKeyboardFocus = true);
    }
    final layered = _menu != null || _panel || _settings;
    if (key == LogicalKeyboardKey.escape &&
        !modified &&
        !keyboard.isShiftPressed) {
      if (layered) return null; // 交面板/菜单/设置卡逐层关
      if (down) {
        if (_pcFullscreen) {
          _setPcFullscreen(false);
        } else {
          _exitPage();
        }
      }
      return KeyEventResult.handled;
    }
    if (_arrows.contains(key)) {
      // Ctrl/Alt/Win+方向键不抢（老板键/系统快捷键不冲突）。
      if (modified) return KeyEventResult.ignored;
      // PC 播控隐藏时 ↑↓ 调音量（快捷键表口径）；播控显时
      // 方向键移焦，TV 上下呼菜单口径不变（本层仅 PC）。
      if (!_visible &&
          !layered &&
          (key == LogicalKeyboardKey.arrowUp ||
              key == LogicalKeyboardKey.arrowDown)) {
        if (down || event is KeyRepeatEvent) {
          _pcInputs.invoke(
            key == LogicalKeyboardKey.arrowUp
                ? PlayerInputAction.volumeUp
                : PlayerInputAction.volumeDown,
          );
        }
        return KeyEventResult.handled;
      }
      return null;
    }
    if (key == LogicalKeyboardKey.space && !layered && !modified) {
      // 用户把空格自定义给别的功能时尊重自定义，否则空格暂停
      // （焦点停在底栏钮上也暂停，不激活该钮，PC 习惯）。
      final action = _pcInputs.bindings.resolveKey(
        event,
        PlayerInputScope.video,
      );
      if (down) {
        if (action != null &&
            action != PlayerInputAction.playPause &&
            _pcInputs.bindings.isCustomized(action)) {
          _pcInputs.invoke(action);
        } else {
          _togglePause();
        }
      }
      return KeyEventResult.handled;
    }
    final reserved = {
      LogicalKeyboardKey.enter,
      LogicalKeyboardKey.numpadEnter,
      LogicalKeyboardKey.select,
      LogicalKeyboardKey.gameButtonA,
      LogicalKeyboardKey.space,
      LogicalKeyboardKey.contextMenu,
      LogicalKeyboardKey.tab,
      LogicalKeyboardKey.mediaPlayPause,
      LogicalKeyboardKey.mediaPlay,
      LogicalKeyboardKey.mediaPause,
      LogicalKeyboardKey.mediaTrackNext,
      LogicalKeyboardKey.mediaTrackPrevious,
      LogicalKeyboardKey.mediaFastForward,
      LogicalKeyboardKey.mediaRewind,
    };
    if (reserved.contains(key)) return null;
    final action = _pcInputs.bindings.resolveKey(event, PlayerInputScope.video);
    if (action == null) return null;
    final repeat =
        action.repeats ||
        action == PlayerInputAction.seekForward ||
        action == PlayerInputAction.seekBackward;
    if (down || repeat && event is KeyRepeatEvent) {
      switch (action) {
        case PlayerInputAction.playPause:
          _togglePause();
        case PlayerInputAction.nextEpisode:
          _episode(1);
        case PlayerInputAction.previousEpisode:
          _episode(-1);
        case PlayerInputAction.fullscreen:
          _togglePcFullscreen();
        case PlayerInputAction.danmakuToggle:
          _toggleDanmaku();
          if (_visible) _scheduleHide();
        default:
          _pcInputs.invoke(action);
          if (_visible) _scheduleHide();
      }
    }
    return KeyEventResult.handled;
  }

  KeyEventResult _key(FocusNode _, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final down = event is KeyDownEvent;
    if (_pc) {
      final result = _pcKey(event);
      if (result != null) return result;
    }
    // 方向 repeat 连续移焦与面板/菜单/设置卡一致；确认
    // repeat 防抖在下面单独拦，不受影响。
    if (_session.error != null) {
      return _failureKey(key, down || event is KeyRepeatEvent);
    }
    // 长按确认不重复激活：底栏/设置行/子菜单确认放行给
    // InkWell，KeyRepeat 同样激活会反复暂停/开关/重开子菜单。
    if (_confirms.contains(key) && event is KeyRepeatEvent) {
      return KeyEventResult.handled;
    }
    // 焦点在浮现的「换线路」按钮上：确认键/空格放行给按钮
    // 本身激活，不呼出菜单/不暂停；方向键先呼出播控（焦点
    // 留在按钮），再按方向键才进播控行。
    if (_menu == null &&
        !_panel &&
        !_settings &&
        FocusManager.instance.primaryFocus?.debugLabel ==
            switchLineFocusLabel) {
      if (_confirms.contains(key)) {
        return KeyEventResult.ignored;
      }
      if (_arrows.contains(key)) {
        if (down) {
          if (!_visible) {
            setState(() => _visible = true);
            _scheduleHide();
          } else {
            // 控制条已显：同键从上次控件/播放钮移焦，
            // 不先花一键回播控行。
            _moveZone(_rowOrigin(), key);
          }
        }
        return KeyEventResult.handled;
      }
    }
    switch (key) {
      case LogicalKeyboardKey.mediaPlayPause:
        if (down) _togglePause();
        return KeyEventResult.handled;
      case LogicalKeyboardKey.mediaPlay || LogicalKeyboardKey.mediaPause:
        if (down && !_session.paused != (key == LogicalKeyboardKey.mediaPlay)) {
          _togglePause();
        }
        return KeyEventResult.handled;
      case LogicalKeyboardKey.mediaTrackNext:
        if (down) _episode(1);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.mediaTrackPrevious:
        if (down) _episode(-1);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.mediaFastForward:
        _step(10);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.mediaRewind:
        _step(-10);
        return KeyEventResult.handled;
    }
    // 菜单键呼出播控菜单（Jordan 2026-12-17 定版），不暂停；
    // 选集走底栏「选集」钮。子菜单/设置卡/选集面板开着时
    // 菜单键逐层先关它。
    if (key == LogicalKeyboardKey.contextMenu) {
      if (down) {
        if (_menu != null) {
          _closeMenu();
        } else if (_panel) {
          _closePanel();
        } else if (_settings) {
          _closeSettings();
        } else {
          _reveal(landingNext: true);
        }
      }
      return KeyEventResult.handled;
    }
    if (_menu case final menu?) return _menuKey(menu, key, down);
    if (_panel) return _panelKey(key, down);
    if (_settings) return _settingsKey(key, down);
    // TV返回键(模拟器Esc同口径)：全菜单显着只关菜单不退页；
    // 菜单藏着放行给PopScope退回详情。PC Esc已在_pcKey处理。
    if (!_pc && key == LogicalKeyboardKey.escape) {
      if (!_visible) return KeyEventResult.ignored;
      if (down) _hide();
      return KeyEventResult.handled;
    }
    final horizontal = key == LogicalKeyboardKey.arrowLeft
        ? -1
        : key == LogicalKeyboardKey.arrowRight
        ? 1
        : 0;
    if (!_visible) {
      if (horizontal != 0) {
        _step(horizontal * 10);
        return KeyEventResult.handled;
      }
      // 菜单藏着时 OK 纯暂停/继续（只中心图标不出菜单）；
      // 下键/上键/菜单键呼出全菜单，画面不暂停；左右快进退。
      if (_confirms.contains(key)) {
        if (down) _togglePause();
        return KeyEventResult.handled;
      }
      if (_arrows.contains(key)) {
        if (down) _reveal();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    _scheduleHide();
    final node = FocusManager.instance.primaryFocus;
    if (node == _bar) {
      if (horizontal != 0) {
        _step(horizontal * 10);
      } else if (key == LogicalKeyboardKey.arrowDown ||
          key == LogicalKeyboardKey.arrowUp) {
        // 进度条在底栏下方：上/下键都回进条前的原钮。
        final back = _barReturn;
        (back != null && _enabled(back) ? back : _play).requestFocus();
      } else if (_confirms.contains(key)) {
        if (down) _togglePause();
      } else {
        return KeyEventResult.ignored;
      }
      return KeyEventResult.handled;
    }
    if (_confirms.contains(key)) {
      // 焦点在播控钮上 OK 激活聚焦项（放行给按钮）；焦点丢在
      // 画面上时 OK 暂停/继续，不能是死键。
      if (node == null || !_allControls.contains(node)) {
        if (down) _togglePause();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (!_arrows.contains(key)) return KeyEventResult.ignored;
    // 控制条显着时方向键必须同键移焦：焦点在播控钮上逐格
    // 走；焦点掉在画面/scope（无高亮）时从上次控件/播放钮
    // 起步同键移动，不吞第一键只修复落点（豆包 P2-6：
    // 右键移下一集方向、上下跨区，底栏下键进进度条）。
    if (down || event is KeyRepeatEvent) _moveZone(_rowOrigin(), key);
    return KeyEventResult.handled;
  }

  /// 设置卡开时方向键全拦截：上下在可见启用行间钳制移动
  /// （跳禁用），左右吞键防 seek；OK 在行上放行激活，焦点
  /// 丢失时吞掉不落暂停分支。Esc/返回关卡回底栏。
  KeyEventResult _settingsKey(LogicalKeyboardKey key, bool down) {
    if (key == LogicalKeyboardKey.escape) {
      if (down) _closeSettings();
      return KeyEventResult.handled;
    }
    final node = FocusManager.instance.primaryFocus;
    if (_confirms.contains(key)) {
      final onRow =
          node == _sourceButton ||
          _settingRows.any(
            (row) => row.enabled && _settingNode(row.setting) == node,
          );
      if (onRow || node?.debugLabel == switchLineFocusLabel) {
        return KeyEventResult.ignored;
      }
      return KeyEventResult.handled;
    }
    if (!_arrows.contains(key)) return KeyEventResult.ignored;
    if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight) {
      return KeyEventResult.handled;
    }
    final rows = _settingRows;
    if (rows.isEmpty) return KeyEventResult.handled;
    if (node == _sourceButton) {
      if (key == LogicalKeyboardKey.arrowUp) {
        _focusSettingRow(tvPlaybackSettingMove(rows, rows.length, -1));
      }
      return KeyEventResult.handled;
    }
    final focused = rows.indexWhere((row) => _settingNode(row.setting) == node);
    final from = focused >= 0
        ? focused
        : _settingsIndex.clamp(0, rows.length - 1).toInt();
    final target = tvPlaybackSettingMove(
      rows,
      from,
      key == LogicalKeyboardKey.arrowUp ? -1 : 1,
    );
    // 末行再下进换源行（可用时），其余钳制停住。
    if (key == LogicalKeyboardKey.arrowDown &&
        target == from &&
        _session.canSwitchSourceManually &&
        focusNodeAttached(_sourceButton)) {
      _sourceButton.requestFocus();
      return KeyEventResult.handled;
    }
    _focusSettingRow(target);
    return KeyEventResult.handled;
  }

  KeyEventResult _menuKey(_Menu menu, LogicalKeyboardKey key, bool down) {
    if (key == LogicalKeyboardKey.escape) {
      if (down) _closeMenu();
      return KeyEventResult.handled;
    }
    if (menu == _Menu.volume) {
      // 六键闭环：上下/左右 ±5 实时生效不移焦（焦点恒在
      // 滑杆，不陷档位列表），确认静音切换，返回/Esc 关
      // 并还焦来源钮；长按方向 repeat 连调。
      if (_arrows.contains(key)) {
        _session.changeVolume(
          key == LogicalKeyboardKey.arrowUp ||
                  key == LogicalKeyboardKey.arrowRight
              ? 5
              : -5,
        );
        _volumePopoverKey.currentState?.refresh();
        return KeyEventResult.handled;
      }
      if (_confirms.contains(key)) {
        if (down) {
          _session.toggleMute();
          _volumePopoverKey.currentState?.refresh();
        }
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (!_arrows.contains(key)) return KeyEventResult.ignored;
    // 按键可能赶在档位表变化后的重建之前：先同步档位表，
    // 移动起点用归位后的下标，不拿旧表下标越界/落错档。
    final values = _values(menu);
    if (values.isEmpty) return KeyEventResult.handled;
    final reconciled = _syncMenuValues(menu, values);
    // 倍速菜单左右键自定义倍速（0.01 微调，菜单不关，实时生效）。
    if (menu == _Menu.speed &&
        (key == LogicalKeyboardKey.arrowLeft ||
            key == LogicalKeyboardKey.arrowRight)) {
      final delta = key == LogicalKeyboardKey.arrowRight
          ? customSpeedStep
          : -customSpeedStep;
      final next = clampCustomSpeed(_session.speed + delta);
      unawaited(_change(() => _session.setSpeed(next)));
      // 焦点跟随到与新倍速最近的档位：微调跨过档位中点后
      // 焦点还停在旧档，误按确认会跳回旧档倍速。
      _options[nearestMenuIndex(values, next)].requestFocus();
      return KeyEventResult.handled;
    }
    final count = values.length;
    final index =
        reconciled ?? _options.indexWhere((node) => node.hasPrimaryFocus);
    if (menu == _Menu.skip &&
        (key == LogicalKeyboardKey.arrowLeft ||
            key == LogicalKeyboardKey.arrowRight)) {
      if (index >= 0 && index < count) {
        final item = values[index] as _SkipItem;
        if (item == _SkipItem.intro || item == _SkipItem.outro) {
          unawaited(
            _stepSkip(
              intro: item == _SkipItem.intro,
              delta: key == LogicalKeyboardKey.arrowLeft ? -5 : 5,
            ),
          );
        }
      }
      return KeyEventResult.handled;
    }
    final step = key == LogicalKeyboardKey.arrowUp
        ? -1
        : key == LogicalKeyboardKey.arrowDown
        ? 1
        : 0;
    final target = index < 0 ? 0 : (index + step).clamp(0, count - 1).toInt();
    _options[target].requestFocus();
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final dark = playerTheme(context, television: true);
    return Theme(
      data: dark,
      child: ListenableBuilder(
        listenable: _session,
        builder: (context, _) {
          final failed = _session.error != null;
          final body = Stack(
            fit: StackFit.expand,
            children: [
              PlayerVideo(
                key: ValueKey(_session.player),
                handle: widget.handle,
                player: _session.player,
                fit: _session.videoFit,
              ),
              DanmakuOverlay(
                controller: _session.danmaku,
                video: _session.videoSize,
                fit: _session.videoFit,
                style: _session.danmakuStyle,
              ),
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTap: failed ? null : _tapSurface,
                  onDoubleTapDown: _pc
                      ? (details) => _pcDoubleTapAt = details.localPosition
                      : null,
                  onDoubleTap: failed ? null : _doubleTapSurface,
                ),
              ),
              FadePresence(
                child: !_visible && _seekShown
                    ? const _Shade(top: false)
                    : null,
              ),
              FadePresence(
                child: !_visible && _seekShown
                    ? ValueListenableBuilder<Duration?>(
                        valueListenable: _seekTarget,
                        builder: (context, _, _) => _bubble(),
                      )
                    : null,
              ),
              FadePresence(child: _notice.isNotEmpty ? _noticeBubble() : null),
              if (!_visible && _seekShown)
                _progress(bottom: 27, focusable: false),
              if (_pausedCenterOnly && !_visible && _session.paused && !failed)
                Center(
                  child: Container(
                    key: const Key('tv-paused-center-only'),
                    width: 74,
                    height: 74,
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: .45),
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white, width: 2),
                    ),
                    child: const Icon(
                      Icons.play_arrow_rounded,
                      color: Colors.white,
                      size: 40,
                    ),
                  ),
                ),
              ExcludeFocus(
                excluding: !_visible || failed,
                child: Visibility(
                  visible: _visible,
                  maintainState: true,
                  child: _controls(context),
                ),
              ),
              // 加载/卡住层在播控之上：换线路按钮浮现即
              // autofocus，遥控确认键直接可达（见 _key 守卫）。
              FadePresence(
                duration: Motion.medium,
                child: _session.loading
                    ? PlaybackLoading(session: _session)
                    : null,
              ),
              FadePresence(
                duration: Motion.medium,
                child: _session.ready && _session.stalled
                    ? Center(child: PlaybackStalled(session: _session))
                    : null,
              ),
              if (_panel && !failed) _episodePanel(),
              if (_session.saveWarning case final warning?)
                _saveWarning(warning),
              if (_session.error case final error?)
                PlaybackFailure(
                  session: _session,
                  error: error,
                  retryFocus: _retry,
                ),
            ],
          );
          return PopScope(
            // 312定版：TV全菜单显着返回只关菜单不回详情，
            // 菜单藏着才退；子菜单/选集/设置卡先关层。
            // PC 全屏时先退全屏再退页（Esc 同口径），PC不变。
            canPop:
                _exiting ||
                ((failed ||
                        (_menu == null &&
                            !_settings &&
                            !_panel &&
                            (_pc || !_visible))) &&
                    !(_pc && _pcFullscreen) &&
                    !_backGuard),
            onPopInvokedWithResult: (didPop, _) {
              if (didPop) return;
              if (_backGuard &&
                  _menu == null &&
                  !_panel &&
                  !_settings &&
                  !_visible) {
                return;
              }
              if (!_pc &&
                  _menu == null &&
                  !_panel &&
                  !_settings &&
                  !_visible &&
                  !failed) {
                _exitPage();
                return;
              }
              if (_pc &&
                  _pcFullscreen &&
                  _menu == null &&
                  !_settings &&
                  !_panel) {
                _setPcFullscreen(false);
              } else {
                _back();
              }
            },
            child: Focus(
              focusNode: _surface,
              autofocus: true,
              onKeyEvent: _key,
              child: Scaffold(
                backgroundColor: Colors.black,
                body: _pc
                    ? MouseRegion(
                        onHover: _pcHover,
                        onExit: (_) => _pcExit(),
                        cursor:
                            !_visible &&
                                !_panel &&
                                !_settings &&
                                _menu == null &&
                                !failed
                            ? SystemMouseCursors.none
                            : MouseCursor.defer,
                        child: Listener(
                          behavior: HitTestBehavior.translucent,
                          onPointerSignal: _pcWheel,
                          onPointerDown: _pcPointerDown,
                          onPointerUp: _pcPointerUp,
                          onPointerCancel: _pcPointerCancel,
                          child: body,
                        ),
                      )
                    : body,
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _controls(BuildContext context) {
    // 图标以播放意图为准，缓冲时内核 playing=false 不误画播放键。
    final playing = !_session.paused;
    final menu = _menu;
    final size = MediaQuery.sizeOf(context);
    final short = size.height < 600;
    if (_settings && menu == null && !_danmakuDialog) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _repairSettingsFocus(),
      );
    }
    if (_panel && !(_session.error != null)) {
      // 面板高亮=真实焦点：面板开着焦点必须在面板节点，
      // 被浮钮/掉 scope 偷走就收回（弹幕弹窗除外）。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_panel || _danmakuDialog) return;
        final node = FocusManager.instance.primaryFocus;
        if (node != _panelFocus && node?.debugLabel != switchLineFocusLabel) {
          _panelFocus.requestFocus();
        }
      });
    }
    if (_visible && !_settings && menu == null && !_panel) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _repairRowFocus());
    }
    final preferences = _session.preferences;
    final danmakuOn = _session.danmakuSupported && _session.danmakuEnabled;
    return Stack(
      fit: StackFit.expand,
      children: [
        const _Shade(top: true),
        const _Shade(top: false),
        // 顶栏：返回 + 剧名 · 第X集，右上投屏（网速/时钟
        // 偏好开时排在投屏左侧，不删功能）。
        Positioned(
          left: _inset,
          right: _inset,
          top: short ? 12 : 24,
          child: Row(
            spacing: 16,
            children: [
              _round(
                _backButton,
                Icons.arrow_back_rounded,
                tr('返回'),
                _exitPage,
                size: 48,
              ),
              Expanded(
                child: Text(
                  '${_session.detail.drama.title} · ${_session.episode.label}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 23,
                    fontWeight: FontWeight.w700,
                    height: 1.3,
                    shadows: [Shadow(color: Color(0x66000000), blurRadius: 3)],
                  ),
                ),
              ),
              if (preferences.showNetworkSpeed)
                NetworkSpeedText(session: _session, style: _statusStyle),
              if (preferences.showClock) const ClockText(style: _statusStyle),
              if (castSupported)
                _round(
                  _castButton,
                  Icons.cast_rounded,
                  tr('投屏'),
                  _startCast,
                  size: 48,
                ),
            ],
          ),
        ),
        // 右侧弹幕钮：红「弹」开关 + 弹幕设置（调参图标）。
        Positioned(
          right: _inset,
          top: size.height * (short ? .3 : .34),
          child: Container(
            padding: const EdgeInsets.all(4),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: .45),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: Colors.white.withValues(alpha: .18)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 2,
              children: [
                _danmakuPillButton(danmakuOn),
                _round(
                  _danmakuTune,
                  Icons.tune_rounded,
                  tr('弹幕设置'),
                  () => _openDanmakuSettings(origin: _danmakuTune),
                  size: 44,
                  bare: true,
                ),
              ],
            ),
          ),
        ),
        // 中央：上一集 / 暂停（大） / 下一集。下一集是菜单
        // 键落点。
        Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: short ? 20 : 28,
            children: [
              _round(
                _previous,
                Icons.skip_previous_rounded,
                tr('上一集'),
                () => _episode(-1),
                size: short ? 52 : 58,
              ),
              _round(
                _play,
                playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                playing ? tr('暂停') : tr('播放'),
                _togglePause,
                strong: true,
                size: short ? 64 : 74,
              ),
              _round(
                _next,
                Icons.skip_next_rounded,
                tr('下一集'),
                () => _episode(1),
                size: short ? 52 : 58,
              ),
            ],
          ),
        ),
        // 底栏：左 倍速/清晰度/弹幕，右 选集/听剧/小窗/
        // 设置/沉浸观看。小窗由 playback_page 传入 PiP 入口，
        // 不支持的设备不摆钮。设置钮开播放设置卡（片头尾/比例/音量/
        // 定时等图外功能安放处）。
        Positioned(
          left: _inset,
          right: _inset,
          bottom: short ? 52 : 62,
          height: 52,
          // PC 窗口可任意缩放：底栏整行等比缩进窄窗，
          // 功能钮一个不少；TV 宽度恒够不缩放。
          child: LayoutBuilder(
            builder: (context, constraints) => FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.center,
              child: SizedBox(
                width: _pc
                    ? math.max(constraints.maxWidth, 640)
                    : constraints.maxWidth,
                child: Row(
                  children: [
                    _pill(
                      _speedButton,
                      _speedText,
                      tr('倍速'),
                      () => _toggleMenu(_Menu.speed, origin: _speedButton),
                    ),
                    const SizedBox(width: 12),
                    _pill(
                      _qualityButton,
                      _session.actualQuality > 0
                          ? '${_session.actualQuality}P'
                          : _session.qualityLabel,
                      tr('清晰度'),
                      () => _toggleMenu(_Menu.quality, origin: _qualityButton),
                    ),
                    const SizedBox(width: 12),
                    _round(
                      _danmakuButton,
                      Icons.chat_bubble_outline_rounded,
                      tr('弹幕开关'),
                      _toggleDanmaku,
                      size: 48,
                      color: danmakuOn ? const Color(0xFFE5484D) : null,
                    ),
                    const Spacer(),
                    _pill(
                      _episodesButton,
                      tr('选集'),
                      tr('选集'),
                      () => _panel ? _closePanel() : _openPanel(),
                    ),
                    const SizedBox(width: 12),
                    _round(
                      _listenButton,
                      Icons.headphones_rounded,
                      tr('听剧'),
                      _toggleListen,
                      size: 48,
                      color: _session.listenOnly ? V3.switchOn : null,
                    ),
                    if (widget.onMiniWindow case final mini?) ...[
                      const SizedBox(width: 12),
                      _round(
                        _miniButton,
                        Icons.picture_in_picture_alt_rounded,
                        tr('小窗播放'),
                        mini,
                        size: 48,
                      ),
                    ],
                    const SizedBox(width: 12),
                    _round(
                      _settingsButton,
                      Icons.settings_rounded,
                      tr('播放设置'),
                      () => _settings ? _closeSettings() : _openSettings(),
                      size: 48,
                    ),
                    if (_pc) ...[
                      const SizedBox(width: 12),
                      // 音量钮：点开钮上方紧凑竖滑杆浮层（拖/滚轮
                      // ±5/静音/百分比，再点钮或点外/Esc 关），
                      // 滚轮悬停直接调，M 静音、上下键绑定见键盘层；
                      // 音量持久化在 session.setVolume，系统音量不动。
                      Listener(
                        onPointerSignal: (event) {
                          if (event is PointerScrollEvent) {
                            _session.changeVolume(
                              event.scrollDelta.dy < 0 ? 5 : -5,
                            );
                            _volumePopoverKey.currentState?.refresh();
                            _reveal();
                          }
                        },
                        // 图标/百分比随音量流刷新（滚轮/M 键改值
                        // 时 session 不发 notify，旧口径会 stale）。
                        child: StreamBuilder<double>(
                          stream: _session.player.stream.volume,
                          builder: (context, _) => _round(
                            _volumeButton,
                            _session.player.state.volume == 0
                                ? Icons.volume_off_rounded
                                : Icons.volume_up_rounded,
                            tr('音量 {0}%', [
                              _session.player.state.volume.round(),
                            ]),
                            () => _toggleMenu(
                              _Menu.volume,
                              origin: _volumeButton,
                            ),
                            size: 48,
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      _round(
                        _fullscreenButton,
                        _pcFullscreen
                            ? Icons.fullscreen_exit_rounded
                            : Icons.fullscreen_rounded,
                        _pcFullscreen ? tr('退出全屏') : tr('全屏'),
                        _togglePcFullscreen,
                        size: 48,
                      ),
                    ],
                    const SizedBox(width: 12),
                    // 名实一致：TV 画面本已满屏且电视模式已 immersiveSticky
                    // 隐藏系统栏，此钮实际只隐藏播控进沉浸观看（糖葫芦
                    // 「全屏观看」是收起常驻右栏，糖果面板是浮层不常驻，
                    // 不照搬右栏）。故不用全屏图标/文案，写明隐藏播控；
                    // 隐藏后上/下键呼回播控、左右快退快进、OK 暂停并呼出，
                    // 六键闭环不依赖菜单键。
                    _round(
                      _immersiveButton,
                      Icons.visibility_off_rounded,
                      tr('沉浸观看，隐藏播控'),
                      _hide,
                      size: 48,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        // 最底进度条 + 两端时间。
        _progress(bottom: short ? 12 : 16, focusable: true),
        if (_settings || menu != null) _settingsCard(menu),
      ],
    );
  }

  String get _speedText {
    final speed = _session.speed;
    final text = (speed * 100).round() % 10 == 0
        ? speed.toStringAsFixed(1)
        : speed.toStringAsFixed(2);
    return '${text}x';
  }

  /// 右侧红「弹」钮：开=红底白字，关=灰底；焦点白细边。
  Widget _danmakuPillButton(bool on) {
    const shape = CircleBorder();
    return _control(
      _danmakuToggle,
      tr('弹幕开关'),
      _toggleDanmaku,
      shape: shape,
      builder: (focused, enabled, hovered) => AnimatedContainer(
        duration: Motion.of(context, const Duration(milliseconds: 120)),
        width: 44,
        height: 44,
        alignment: Alignment.center,
        decoration: ShapeDecoration(
          shape: CircleBorder(
            side: focused
                ? const BorderSide(color: Colors.white, width: 2)
                : BorderSide.none,
          ),
          color: on
              ? const Color(0xFFE5484D)
              : Colors.white.withValues(alpha: .18),
        ),
        child: Text(
          tr('弹'),
          style: TextStyle(
            color: Colors.white.withValues(alpha: on ? 1 : .65),
            fontSize: 17,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }

  /// 来源钮中心横坐标（页面坐标系）：浮层锚定用。钮未
  /// 挂载/无尺寸返回 null，调用方贴边兜底。
  double? _originCenterX(FocusNode? node) {
    final box = node?.context?.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    final page = context.findRenderObject();
    final origin = page is RenderBox && page.attached
        ? page.localToGlobal(Offset.zero).dx
        : 0.0;
    return box.localToGlobal(box.size.center(Offset.zero)).dx - origin;
  }

  /// 播放设置卡（同树卡片非 Dialog）：底栏上方，子菜单
  /// 在卡内渲染替换行列表，关子菜单回卡连调多项。
  /// 锚定（308 排查）：浮层中心对齐来源钮——倍速/清晰度
  /// 直开贴各自钮上方收窄 248，音量紧凑 96 贴音量钮上方，
  /// 设置卡/卡内子菜单贴设置钮上方（PC 360/TV 420，片头尾
  /// 时间轴需宽）；此前一律 420 贴左下，音量与右下钮脱节。
  Widget _settingsCard(_Menu? menu) {
    final size = MediaQuery.sizeOf(context);
    final direct = menu != null && !_settings;
    final available = math.max(0.0, size.width - _inset * 2);
    final width = math.min(
      menu == _Menu.volume
          ? 96.0
          : direct
          ? 248.0
          : _pc
          ? 360.0
          : 420.0,
      available,
    );
    final origin = direct ? _menuOrigin : _settingsButton;
    return Positioned(
      left: anchoredPopoverLeft(
        screenWidth: size.width,
        inset: _inset,
        cardWidth: width,
        originCenterX: _originCenterX(origin),
        alignRight: !direct || menu == _Menu.volume,
      ),
      bottom: size.height < 600 ? 112 : 126,
      width: width,
      child: MouseRegion(
        onEnter: _pc ? (_) => _pcOverCard = true : null,
        onExit: _pc ? (_) => _pcOverCard = false : null,
        child: _MenuEnter(
          key: ValueKey<Object>(menu ?? 'settings'),
          child: Container(
            padding: menu == _Menu.volume
                ? const EdgeInsets.symmetric(horizontal: 10, vertical: 12)
                : const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: V3.bgCard.withValues(alpha: .95),
              borderRadius: BorderRadius.circular(V3.radiusCard),
              border: Border.all(color: V3.glassCardBorder),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x80000000),
                  blurRadius: 32,
                  offset: Offset(0, 12),
                ),
              ],
            ),
            // 矮屏（540）卡限高滚动，落焦行 showOnScreen 入可见。
            constraints: BoxConstraints(
              maxHeight: math.max(150.0, size.height - 150),
            ),
            child: menu != null ? _menuBody(menu) : _settingsRows(),
          ),
        ),
      ),
    );
  }

  Widget _settingsRows() {
    final rows = _settingRows;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
          child: Text(
            tr('播放设置'),
            style: const TextStyle(
              color: Colors.white,
              fontSize: 20,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        Flexible(
          child: SingleChildScrollView(
            controller: _settingsScroll,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 2,
              children: [
                for (final (index, row) in rows.indexed)
                  _settingRow(index, row),
                if (_session.canSwitchSourceManually) _sourceRow(),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// 设置行文案：左名称、右当前值；on 为开关开（值显绿）。
  (String, String, String, bool) _settingText(TvPlaybackSetting setting) =>
      switch (setting) {
        TvPlaybackSetting.danmakuSettings => (
          tr('弹幕设置'),
          tr('弹幕设置'),
          '',
          false,
        ),
        TvPlaybackSetting.skip => (
          tr('片头尾'),
          tr('跳过片头片尾'),
          _session.skipRange.enabled ? tr('开') : tr('关'),
          _session.skipRange.enabled,
        ),
        TvPlaybackSetting.speed => (
          tr('倍速'),
          tr('倍速'),
          speedLabel(_session.speed),
          false,
        ),
        TvPlaybackSetting.quality => (
          tr('清晰度'),
          tr('清晰度'),
          _session.qualityLabelWithInterpolation,
          false,
        ),
        TvPlaybackSetting.fit => (
          tr('比例'),
          tr('画面比例'),
          _session.videoFit.label,
          false,
        ),
        TvPlaybackSetting.volume => (
          tr('音量'),
          tr('音量'),
          '${_session.player.state.volume.round()}%',
          false,
        ),
        TvPlaybackSetting.sleep => (
          tr('定时'),
          tr('定时停止'),
          _session.sleepAtEpisodeEnd
              ? tr('播完本集')
              : _session.sleepMinutes > 0
              ? tr('{0} 分钟', [_session.sleepMinutes])
              : tr('关'),
          _session.sleepAtEpisodeEnd || _session.sleepMinutes > 0,
        ),
      };

  Widget _settingRow(int index, TvPlaybackSettingRow row) {
    final node = _settingNode(row.setting);
    final (name, label, value, on) = _settingText(row.setting);
    return ListenableBuilder(
      listenable: node,
      builder: (context, _) {
        final focused =
            row.enabled && node.hasPrimaryFocus && _focusRingVisible;
        final ink = Colors.white.withValues(alpha: row.enabled ? .92 : .3);
        final valueInk = !row.enabled
            ? Colors.white.withValues(alpha: .3)
            : on
            ? V3.switchOn
            : Colors.white.withValues(alpha: .72);
        return Semantics(
          label: value.isEmpty ? label : '$label，$value',
          button: true,
          enabled: row.enabled,
          excludeSemantics: true,
          child: InkWell(
            focusNode: node,
            canRequestFocus: row.enabled,
            onTap: row.enabled ? () => _pressSetting(row.setting) : null,
            onFocusChange: (focused) {
              if (!focused) return;
              _settingsIndex = index;
              _settingsMemory = row.setting;
              // 矮屏卡滚动时落焦行必须入可见区，最小滚动。
              WidgetsBinding.instance.addPostFrameCallback((_) {
                final box = node.context?.findRenderObject();
                if (box is RenderBox && box.hasSize) {
                  box.showOnScreen(rect: (Offset.zero & box.size).inflate(8));
                }
              });
            },
            borderRadius: BorderRadius.circular(10),
            focusColor: Colors.transparent,
            hoverColor: _pc
                ? Colors.white.withValues(alpha: .06)
                : Colors.transparent,
            highlightColor: Colors.transparent,
            splashColor: Colors.transparent,
            child: Container(
              height: 48,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                color: focused ? Colors.white.withValues(alpha: .1) : null,
                borderRadius: BorderRadius.circular(10),
                border: focused
                    ? Border.all(color: Colors.white, width: 2)
                    : null,
              ),
              child: Row(
                spacing: 8,
                children: [
                  Expanded(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: ink,
                        fontSize: 17,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (value.isNotEmpty)
                    Text(
                      value,
                      style: TextStyle(
                        color: valueInk,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 20,
                    color: valueInk.withValues(alpha: .65),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  /// 设置卡末行换源（图外功能安放）：末行下键到达，上键
  /// 回末行；本地/直连/需登录时不摆（canSwitchSourceManually）。
  Widget _sourceRow() => ListenableBuilder(
    listenable: _sourceButton,
    builder: (context, _) {
      final focused = _sourceButton.hasPrimaryFocus && _focusRingVisible;
      return Semantics(
        label: tr('换源播放'),
        button: true,
        excludeSemantics: true,
        child: InkWell(
          focusNode: _sourceButton,
          onTap: () {
            _closeSettings();
            unawaited(_session.switchSourceManually());
          },
          borderRadius: BorderRadius.circular(10),
          focusColor: Colors.transparent,
          hoverColor: Colors.transparent,
          highlightColor: Colors.transparent,
          splashColor: Colors.transparent,
          child: Container(
            height: 48,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: focused ? Colors.white.withValues(alpha: .1) : null,
              borderRadius: BorderRadius.circular(10),
              border: focused
                  ? Border.all(color: Colors.white, width: 2)
                  : null,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    tr('换源'),
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: .92),
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Icon(
                  Icons.swap_horiz_rounded,
                  size: 20,
                  color: Colors.white.withValues(alpha: .65),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );

  static const _statusStyle = TextStyle(
    color: Colors.white,
    fontSize: 18,
    fontWeight: FontWeight.w600,
    height: 1.3,
    fontFeatures: [FontFeature.tabularFigures()],
    shadows: [Shadow(color: Color(0x99000000), blurRadius: 3)],
  );

  Widget _noticeBubble() => IgnorePointer(
    child: Align(
      alignment: const Alignment(0, -.45),
      child: Container(
        height: 48,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: .68),
          borderRadius: BorderRadius.circular(24),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _notice,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 18,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _bubble() {
    final forward = _seekOffset >= 0;
    return Align(
      alignment: const Alignment(0, -.07),
      child: Container(
        height: 48,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: .55),
          borderRadius: BorderRadius.circular(24),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 8,
          children: [
            Icon(
              forward ? Icons.fast_forward_rounded : Icons.fast_rewind_rounded,
              size: 24,
              color: Colors.white,
            ),
            Text(
              tr('{0} {1} 秒', [
                forward ? tr('快进') : tr('快退'),
                _seekOffset.abs(),
              ]),
              style: const TextStyle(
                color: Colors.white,
                fontSize: 18,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _progress({required double bottom, required bool focusable}) =>
      Positioned(
        left: _inset,
        right: _inset,
        bottom: bottom,
        height: 28,
        child: PlaybackProgressBuilder(
          player: _session.player,
          active: !focusable || _visible,
          builder: (context) => ListenableBuilder(
            listenable: _bar,
            builder: (context, _) => ValueListenableBuilder<Duration?>(
              valueListenable: _seekTarget,
              builder: (context, _, _) => _progressRow(
                focused: focusable && _bar.hasPrimaryFocus && _focusRingVisible,
                focusable: focusable,
              ),
            ),
          ),
        ),
      );

  Widget _progressRow({required bool focused, required bool focusable}) {
    final state = _session.player.state;
    final duration = state.duration;
    final total = duration.inMilliseconds;
    final position = _seekTarget.value ?? state.position;
    double fraction(Duration value) =>
        total > 0 ? (value.inMilliseconds / total).clamp(0.0, 1.0) : 0.0;
    final played = fraction(position);
    final thickness = focused
        ? 8.0
        : _seekShown || _pc && _pcProgressHover
        ? 6.0
        : 4.0;
    final knob = focused
        ? 18.0
        : _seekShown || _pc && _pcProgressHover
        ? 14.0
        : 12.0;
    const clock = TextStyle(
      color: Colors.white,
      fontSize: 16,
      fontFeatures: [FontFeature.tabularFigures()],
    );
    final colors = Theme.of(context).colorScheme;
    final track = LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final x = width * played;
        final skip = skipTrackFractions(_session.skipRange, duration);
        final marker = colors.primaryFixedDim.withValues(alpha: .72);
        final bar = Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.centerLeft,
          children: [
            Container(
              height: thickness,
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: .22),
                borderRadius: BorderRadius.circular(thickness / 2),
              ),
            ),
            Container(
              width: width * fraction(state.buffer),
              height: thickness,
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: .38),
                borderRadius: BorderRadius.circular(thickness / 2),
              ),
            ),
            Container(
              width: x,
              height: thickness,
              decoration: BoxDecoration(
                color: const Color(0xFFE5484D),
                borderRadius: BorderRadius.circular(thickness / 2),
              ),
            ),
            if (skip.intro > 0)
              Positioned(
                left: 0,
                width: width * skip.intro,
                child: Container(
                  height: thickness,
                  decoration: BoxDecoration(
                    color: marker,
                    borderRadius: BorderRadius.circular(thickness / 2),
                  ),
                ),
              ),
            if (skip.outro > 0)
              Positioned(
                right: 0,
                width: width * skip.outro,
                child: Container(
                  height: thickness,
                  decoration: BoxDecoration(
                    color: marker,
                    borderRadius: BorderRadius.circular(thickness / 2),
                  ),
                ),
              ),
            if (knob > 0)
              Positioned(
                left: x - knob / 2,
                child: Container(
                  width: knob,
                  height: knob,
                  decoration: BoxDecoration(
                    color: const Color(0xFFE5484D),
                    shape: BoxShape.circle,
                    border: focused
                        ? Border.all(color: Colors.white, width: 2)
                        : null,
                  ),
                ),
              ),
            if (focused)
              Positioned(
                left: x,
                bottom: 24,
                child: FractionalTranslation(
                  translation: const Offset(-.5, 0),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(8),
                      boxShadow: const [
                        BoxShadow(
                          color: Color(0x59000000),
                          blurRadius: 14,
                          offset: Offset(0, 4),
                        ),
                      ],
                    ),
                    child: Text(
                      formatClock(position),
                      style: const TextStyle(
                        color: Color(0xFF111111),
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
        if (!focusable) return bar;
        return MouseRegion(
          onEnter: _pc
              ? (_) {
                  if (!_pcProgressHover) {
                    setState(() => _pcProgressHover = true);
                  }
                }
              : null,
          onExit: _pc
              ? (_) {
                  if (_pcProgressHover) {
                    setState(() => _pcProgressHover = false);
                  }
                }
              : null,
          cursor: _pc ? SystemMouseCursors.click : MouseCursor.defer,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (details) => _commitPointerSeek(
              _seekFraction(details.localPosition.dx, width),
            ),
            onHorizontalDragStart: (details) =>
                _previewSeekAt(details.localPosition.dx, width),
            onHorizontalDragUpdate: (details) =>
                _previewSeekAt(details.localPosition.dx, width),
            onHorizontalDragEnd: (_) => _commitPointerSeek(),
            onHorizontalDragCancel: () {
              _seekTarget.value = null;
              if (_seekShown) setState(() => _seekShown = false);
            },
            child: bar,
          ),
        );
      },
    );
    return Row(
      spacing: 16,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 48),
          child: Text(
            formatClock(position),
            style: clock.copyWith(fontWeight: FontWeight.w600),
          ),
        ),
        Expanded(
          child: focusable
              ? Semantics(
                  label: tr('播放进度'),
                  value: formatClock(position),
                  child: Focus(
                    focusNode: _bar,
                    skipTraversal: true,
                    child: track,
                  ),
                )
              : track,
        ),
        ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 48),
          child: Text(
            formatClock(duration),
            textAlign: TextAlign.right,
            style: clock.copyWith(color: Colors.white.withValues(alpha: .72)),
          ),
        ),
      ],
    );
  }

  Widget _control(
    FocusNode node,
    String label,
    VoidCallback onPressed, {
    required ShapeBorder shape,
    required Widget Function(bool focused, bool enabled, bool hovered) builder,
  }) {
    final enabled = _enabled(node);
    return Semantics(
      label: label,
      button: true,
      enabled: enabled,
      excludeSemantics: true,
      child: _ControlShell(
        node: node,
        enabled: enabled,
        shape: shape,
        hoverable: _pc,
        focusRingVisible: _focusRingVisible,
        onTap: enabled
            ? () {
                onPressed();
                if (_menu == null && _visible) _scheduleHide();
              }
            : null,
        builder: builder,
      ),
    );
  }

  /// 焦点=白色细边（定版），底色只微亮，不再白底黑字。
  Decoration _look(
    bool focused,
    bool enabled,
    ShapeBorder shape,
    double rest, {
    bool hovered = false,
  }) {
    final bordered = switch (shape) {
      CircleBorder() => const CircleBorder(
        side: BorderSide(color: Colors.white, width: 2),
      ),
      StadiumBorder() => const StadiumBorder(
        side: BorderSide(color: Colors.white, width: 2),
      ),
      _ => shape,
    };
    return ShapeDecoration(
      shape: focused ? bordered : shape,
      color: Colors.black.withValues(
        alpha: enabled
            ? (focused
                  ? .55
                  : hovered
                  ? .52
                  : .42)
            : .25,
      ),
    );
  }

  Color _ink(bool focused, bool enabled, [Color? color]) {
    if (!enabled) return Colors.white.withValues(alpha: .3);
    return color ?? Colors.white;
  }

  Widget _round(
    FocusNode node,
    IconData icon,
    String label,
    VoidCallback onPressed, {
    bool strong = false,
    double size = 52,
    bool bare = false,
    Color? color,
  }) {
    const shape = CircleBorder();
    return _control(
      node,
      label,
      onPressed,
      shape: shape,
      builder: (focused, enabled, hovered) => AnimatedContainer(
        duration: Motion.of(context, const Duration(milliseconds: 120)),
        width: size,
        height: size,
        decoration: bare && !focused && !hovered
            ? const ShapeDecoration(shape: shape, color: Colors.transparent)
            : _look(
                focused,
                enabled,
                shape,
                strong ? .22 : .14,
                hovered: hovered,
              ),
        child: ToggleIconSwitcher(
          child: Icon(
            icon,
            key: ValueKey(icon),
            size: strong ? size * .42 : size * .46,
            color: _ink(focused, enabled, color),
          ),
        ),
      ),
    );
  }

  Widget _pill(
    FocusNode node,
    String text,
    String label,
    VoidCallback onPressed, {
    Color? color,
    IconData? icon,
  }) {
    const shape = StadiumBorder();
    return _control(
      node,
      label,
      onPressed,
      shape: shape,
      builder: (focused, enabled, hovered) => AnimatedContainer(
        duration: Motion.of(context, const Duration(milliseconds: 120)),
        height: 48,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        alignment: Alignment.center,
        decoration: _look(focused, enabled, shape, .14, hovered: hovered),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 6,
          children: [
            if (icon != null)
              Icon(icon, size: 19, color: _ink(focused, enabled, color)),
            Text(
              text,
              style: TextStyle(
                color: _ink(focused, enabled, color),
                fontSize: 17,
                fontWeight: FontWeight.w700,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 音量浮层（308）：紧凑竖向滑杆，百分比在上、静音钮在
  /// 下。鼠标拖/点轨道设值、滚轮 ±5（_pcWheel 卡上分支）、
  /// 静音钮点按切换；TV 六键走 _menuKey（上下调值、确认
  /// 静音、返回关）。值经 session.setVolume 持久化（静音
  /// 保留静音前音量，与 M 键同口径）。点外/Esc 关闭由
  /// _tapSurface/_menuKey 既有分层处理，单击不暂停不变。
  /// 浮层自带状态订阅音量流：拖动只刷新浮层不整页重建
  /// （session 音量变更不发 notify，靠 player 音量流）。
  Widget _volumeBody() => _VolumePopover(
    key: _volumePopoverKey,
    session: _session,
    focusNode: _volumeSlider,
    focusRingVisible: _focusRingVisible,
  );

  Widget _menuBody(_Menu menu) {
    if (menu == _Menu.volume) return _volumeBody();
    if (menu == _Menu.skip) return _skipMenuBody();
    final values = _values(menu);
    // 档位开着变多时先补节点/归位焦点，下面的 _options[index]
    // 才不会越界红屏。
    _syncMenuValues(menu, values);
    final selected = _selected(menu);
    String label(Object value) => switch (menu) {
      _Menu.speed => speedLabel(value as double),
      _Menu.quality => value == 0 ? tr('自动') : '${value}P',
      _Menu.fit => (value as VideoFit).label,
      _Menu.skip => '',
      _Menu.sleep => switch (value as int) {
        0 => tr('关闭'),
        -1 => tr('播完本集'),
        final minutes => tr('{0} 分钟', [minutes]),
      },
      _Menu.volume => '$value%',
    };
    // 子菜单卡内渲染（外壳由播放设置卡提供）：档位多（清晰
    // 度/倍速）或矮屏时限高滚动，落焦档 onFocusChange 滚入
    // 可见区。限高为卡限高减卡内边距。
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: math.max(136.0, MediaQuery.sizeOf(context).height - 164),
      ),
      child: SingleChildScrollView(
        controller: _menuScroll,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 2,
          children: [
            for (final (index, value) in values.indexed)
              ListenableBuilder(
                listenable: _options[index],
                builder: (context, _) {
                  final focused =
                      _options[index].hasPrimaryFocus && _focusRingVisible;
                  final current = value == selected;
                  final mark = menu == _Menu.quality
                      ? qualityMark(
                          option: value as int,
                          selected: _session.quality,
                          actual: _session.actualQuality,
                        )
                      : PlaybackMark.none;
                  final color = current
                      ? V3.textPrimary
                      : Colors.white.withValues(alpha: .88);
                  return Semantics(
                    label: [
                      label(value),
                      if (playbackMarkLabel(mark).isNotEmpty)
                        playbackMarkLabel(mark),
                    ].join('，'),
                    selected: current,
                    button: true,
                    excludeSemantics: true,
                    child: InkWell(
                      focusNode: _options[index],
                      onTap: () => _pick(menu, value),
                      onFocusChange: (focused) {
                        if (!focused) return;
                        // 档位多时焦点档必须滚入菜单可见区，
                        // 最小滚动不居中，上下移动不整列跳。
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          final target = _options[index].context;
                          final box = target?.findRenderObject();
                          if (box is RenderBox && box.hasSize) {
                            box.showOnScreen(
                              rect: (Offset.zero & box.size).inflate(8),
                            );
                          }
                        });
                      },
                      borderRadius: BorderRadius.circular(10),
                      focusColor: Colors.transparent,
                      hoverColor: _pc
                          ? Colors.white.withValues(alpha: .06)
                          : Colors.transparent,
                      highlightColor: Colors.transparent,
                      splashColor: Colors.transparent,
                      child: Container(
                        height: 44,
                        padding: const EdgeInsets.fromLTRB(12, 0, 18, 0),
                        decoration: BoxDecoration(
                          color: focused
                              ? Colors.white.withValues(alpha: .1)
                              : null,
                          borderRadius: BorderRadius.circular(10),
                          border: focused
                              ? Border.all(color: Colors.white, width: 2)
                              : null,
                        ),
                        child: Row(
                          spacing: 8,
                          children: [
                            SizedBox(
                              width: 18,
                              child: current
                                  ? Icon(
                                      Icons.check_rounded,
                                      size: 18,
                                      color: color,
                                    )
                                  : null,
                            ),
                            Text(
                              label(value),
                              style: TextStyle(
                                color: color,
                                fontSize: 17,
                                fontWeight: current || focused
                                    ? FontWeight.w600
                                    : FontWeight.w600,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                            if (mark != PlaybackMark.none)
                              PlaybackMarkBadge(mark: mark, onLight: focused),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            if (menu == _Menu.speed)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
                child: Text(
                  tr('自定义 {0} · ←→ 调节', [speedLabel(_session.speed)]),
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: .72),
                    fontSize: 14,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _episodePanel() {
    // 集表开着被换掉时先归位游标/分组，下面的行数与格子
    // 下标才不会越界崩或空白无高亮。
    _reconcilePanel();
    final episodes = _session.detail.episodes;
    final named = episodesNamed(episodes);
    final rows = ((_groupEnd - _groupStart) + 1) ~/ 2;
    const cellHeight = 46.0;
    const gap = 8.0;
    final short = MediaQuery.sizeOf(context).height < 600;
    return Positioned(
      right: _pc ? _inset : 32,
      top: short ? 24 : 84,
      bottom: short ? 112 : 126,
      width: _pc
          ? math.min(356, MediaQuery.sizeOf(context).width - _inset * 2)
          : 356,
      child: MouseRegion(
        onEnter: _pc ? (_) => _pcOverPanel = true : null,
        onExit: _pc ? (_) => _pcOverPanel = false : null,
        child: _MenuEnter(
          key: const ValueKey('episodes'),
          child: Focus(
            focusNode: _panelFocus,
            child: Container(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
              decoration: BoxDecoration(
                color: V3.bgCard.withValues(alpha: .92),
                borderRadius: BorderRadius.circular(V3.radiusCard),
                border: Border.all(color: V3.glassCardBorder),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x80000000),
                    blurRadius: 32,
                    offset: Offset(0, 12),
                  ),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    spacing: 10,
                    children: [
                      Text(
                        tr('选集'),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 25,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const Spacer(),
                      if (episodes.length > 1)
                        EpisodeOrderToggle(
                          dark: true,
                          focused: _panelZone == 2,
                          focusable: false,
                          onTap: () {
                            setState(() => _panelZone = 2);
                            _panelFocus.requestFocus();
                            EpisodeOrder.toggle();
                          },
                        ),
                      if (_panelTop > 0)
                        const Text(
                          '▲',
                          style: TextStyle(color: Colors.white54, fontSize: 10),
                        ),
                      Text(
                        episodeCountLabel(episodes.length),
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: .65),
                          fontSize: 15,
                        ),
                      ),
                      if (_panelTop + _panelRows < rows)
                        const Text(
                          '▼',
                          style: TextStyle(color: Colors.white54, fontSize: 10),
                        ),
                    ],
                  ),
                  if (_hasSeasons) ...[
                    const SizedBox(height: 12),
                    _seasonChips(),
                  ],
                  if (_grouped) ...[
                    const SizedBox(height: 12),
                    _groupChips(episodes),
                  ],
                  const SizedBox(height: 14),
                  Expanded(
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        final visible = math.max(
                          1,
                          ((constraints.maxHeight + gap) / (cellHeight + gap))
                              .floor(),
                        );
                        _panelRows = visible;
                        var top = _panelTop
                            .clamp(0, math.max(0, rows - visible))
                            .toInt();
                        final focusRow = _offsetOf(_panelIndex) ~/ 2;
                        if (focusRow < top) top = focusRow;
                        if (focusRow >= top + visible) {
                          top = focusRow - visible + 1;
                        }
                        _panelTop = top;
                        return Column(
                          spacing: gap,
                          children: [
                            for (
                              var row = top;
                              row < math.min(rows, top + visible);
                              row++
                            )
                              Row(
                                spacing: 10,
                                children: [
                                  for (var column = 0; column < 2; column++)
                                    Expanded(
                                      child:
                                          row * 2 + column <
                                              _groupEnd - _groupStart
                                          ? _episodeCell(
                                              _indexAt(row * 2 + column),
                                              named: named,
                                              height: cellHeight,
                                            )
                                          : const SizedBox.shrink(),
                                    ),
                                ],
                              ),
                          ],
                        );
                      },
                    ),
                  ),
                  const SizedBox(height: 14),
                  Divider(height: 1, color: Colors.white.withValues(alpha: .1)),
                  const SizedBox(height: 12),
                  Row(
                    spacing: 10,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 5),
                        child: Text(
                          tr('片源'),
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: .65),
                            fontSize: 15,
                          ),
                        ),
                      ),
                      Expanded(
                        child: _hasLines
                            ? Wrap(
                                spacing: V3.chipGapTv,
                                runSpacing: V3.chipGapTv,
                                children: [
                                  for (final (index, line)
                                      in _session.detail.playLines.indexed)
                                    _panelChip(
                                      line.name,
                                      selected:
                                          line.id == _session.detail.lineId,
                                      mark: lineMark(
                                        id: line.id,
                                        selectedId: _session.store.playLineOf(
                                          _session.detail.drama.id,
                                        ),
                                        playingId: _session.ready
                                            ? _session.detail.lineId
                                            : null,
                                      ),
                                      focused:
                                          _panelZone == 1 &&
                                          _lineIndex == index,
                                      onHover: () => setState(() {
                                        _panelZone = 1;
                                        _lineIndex = index;
                                      }),
                                      onTap: () {
                                        setState(() => _panelZone = 1);
                                        _panelFocus.requestFocus();
                                        _pickLine(index);
                                      },
                                    ),
                                ],
                              )
                            : Align(
                                alignment: Alignment.centerLeft,
                                child: _panelChip(
                                  SourceSite.byId(
                                    _session.detail.drama.source,
                                  ).name,
                                  selected: true,
                                  focused: false,
                                ),
                              ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  GlobalKey _seasonKey(int index) {
    while (_seasonKeys.length <= index) {
      _seasonKeys.add(GlobalKey());
    }
    return _seasonKeys[index];
  }

  /// 其他季胶囊行：TV 播放页此前没有选季入口（手机/平板
  /// 播放页都有季条），多季剧在 TV 上只能等自动连播跨季。
  /// 遥控上到此行左右选季、OK 切换直接播，下回分组/网格；
  /// 点按同样切换。选中季自动滚入可见区。
  Widget _seasonChips() {
    final seasons = _session.detail.seasons;
    if (_seasonChipRevealed != _seasonIndex) {
      _seasonChipRevealed = _seasonIndex;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          revealChipMinimally(_seasonKey(_seasonIndex).currentContext);
        }
      });
    }
    return SizedBox(
      height: V3.chipRowHeightTv,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          spacing: V3.chipGapTv,
          children: [
            for (final (index, season) in seasons.indexed)
              KeyedSubtree(
                key: _seasonKey(index),
                child: _panelChip(
                  season.upcoming
                      ? tr('{0} · 待上线', [season.label])
                      : season.label,
                  selected: season.drama.id == _session.detail.drama.id,
                  focused: _panelZone == 4 && _seasonIndex == index,
                  onHover: () => setState(() {
                    _panelZone = 4;
                    _seasonIndex = index;
                  }),
                  onTap: () {
                    setState(() {
                      _panelZone = 4;
                      _seasonIndex = index;
                    });
                    _panelFocus.requestFocus();
                    _pickSeason(index);
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  GlobalKey _groupKey(int group) {
    while (_groupKeys.length <= group) {
      _groupKeys.add(GlobalKey());
    }
    return _groupKeys[group];
  }

  /// 选集分组胶囊行（1-50 / 51-100…，与 TV 详情区间同口径）：遥控上到此行左右切组，
  /// 确认/下回网格；点按同样切换。选中组自动滚入可见区。
  ///
  /// 全构建而非懒加载：当前集在远组时屏外胶囊也有 context，
  /// reveal 才能滚回来；reveal 最小滚动、不居中、首末钳制，
  /// 左右切组时胶囊行不整排跳动。
  Widget _groupChips(List<Episode> episodes) {
    if (_groupChipRevealed != _groupIndex) {
      _groupChipRevealed = _groupIndex;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          revealChipMinimally(_groupKey(_groupIndex).currentContext);
        }
      });
    }
    return SizedBox(
      height: V3.chipRowHeightTv,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          spacing: V3.chipGapTv,
          children: [
            for (var position = 0; position < _groupCount; position++)
              Builder(
                builder: (context) {
                  final group = episodeGroupAtDisplayPosition(
                    episodes.length,
                    position,
                    _reversed,
                    size: tvEpisodeRangeSize,
                  );
                  return KeyedSubtree(
                    key: _groupKey(group),
                    child: _panelChip(
                      episodeGroupLabelOrdered(
                        episodes,
                        group,
                        _reversed,
                        size: tvEpisodeRangeSize,
                      ),
                      selected: group == _groupIndex,
                      focused: _panelZone == 3 && _groupIndex == group,
                      onHover: () => setState(() {
                        _panelZone = 3;
                        _groupIndex = group;
                      }),
                      onTap: () {
                        setState(() {
                          _panelZone = 3;
                          _selectGroup(group);
                        });
                        _panelFocus.requestFocus();
                      },
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }

  /// 片源/分组胶囊：选中白底黑字，未选玻璃胶囊，焦点放大+描边。
  Widget _panelChip(
    String text, {
    required bool selected,
    required bool focused,
    VoidCallback? onTap,
    VoidCallback? onHover,
    PlaybackMark mark = PlaybackMark.none,
  }) => MouseRegion(
    onEnter: _pc && onHover != null ? (_) => onHover() : null,
    cursor: _pc && onTap != null ? SystemMouseCursors.click : MouseCursor.defer,
    child: GestureDetector(
      onTap: onTap,
      child: AnimatedScale(
        scale: focused ? V3.focusScale : 1,
        duration: V3.short,
        curve: V3.ease,
        child: Container(
          height: V3.chipHeightTv,
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: V3.chipPaddingHTv),
          decoration: BoxDecoration(
            color: selected ? V3.pillWhite : V3.glassCard,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: focused
                  ? selected
                        ? V3.onPillWhite
                        : Colors.white
                  : selected
                  ? Colors.transparent
                  : V3.glassCardBorder,
              width: focused ? V3.focusStroke : 1,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 6,
            children: [
              Text(
                text,
                style: TextStyle(
                  fontSize: V3.fontChipTv,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w600,
                  color: selected ? V3.onPillWhite : V3.textPrimary,
                ),
              ),
              if (mark != PlaybackMark.none)
                PlaybackMarkBadge(mark: mark, onLight: selected),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _episodeCell(
    int index, {
    required bool named,
    required double height,
  }) {
    final episode = _session.detail.episodes[index];
    final current = index == _session.index;
    // 区失效时（单集停在正倒序区等）按网格显示焦点，
    // 不能出现面板开着却哪儿都没焦点的状态。
    final zone =
        (_panelZone == 1 && !_hasLines) ||
            (_panelZone == 2 && _session.detail.episodes.length <= 1) ||
            (_panelZone == 3 && !_grouped) ||
            (_panelZone == 4 && !_hasSeasons)
        ? 0
        : _panelZone;
    final focused = zone == 0 && _panelIndex == index;
    final watched = index < _session.index;
    return Semantics(
      label: episode.label,
      selected: current,
      button: true,
      excludeSemantics: true,
      child: MouseRegion(
        onEnter: _pc
            ? (_) {
                if (_panelZone != 0 || _panelIndex != index) {
                  setState(() {
                    _panelZone = 0;
                    _panelIndex = index;
                  });
                }
              }
            : null,
        cursor: _pc ? SystemMouseCursors.click : MouseCursor.defer,
        child: GestureDetector(
          onTap: () => _pickEpisode(index),
          child: AnimatedScale(
            scale: focused ? 1.04 : 1,
            duration: Motion.of(context, const Duration(milliseconds: 120)),
            curve: Motion.enter,
            child: Container(
              height: height,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: current ? V3.pillWhite : V3.glassCard,
                borderRadius: BorderRadius.circular(14),
                border: focused
                    ? Border.all(
                        color: current ? V3.onPillWhite : Colors.white,
                        width: 2,
                      )
                    : current
                    ? null
                    : Border.all(color: V3.glassCardBorder),
                boxShadow: focused
                    ? const [
                        BoxShadow(
                          color: Color(0x73000000),
                          blurRadius: 18,
                          offset: Offset(0, 6),
                        ),
                      ]
                    : null,
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                spacing: 5,
                children: [
                  if (current)
                    const Icon(
                      Icons.play_arrow_rounded,
                      size: 18,
                      color: V3.onPillWhite,
                    ),
                  Flexible(
                    child: Text(
                      named ? episode.label : '${episode.number}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: current
                            ? V3.onPillWhite
                            : watched
                            ? Colors.white.withValues(alpha: .45)
                            : Colors.white.withValues(alpha: .88),
                        fontSize: named ? 15 : 17,
                        fontWeight: current || focused
                            ? FontWeight.w600
                            : FontWeight.w600,
                      ),
                    ),
                  ),
                  if (episode.vip)
                    const Text(
                      'VIP',
                      style: TextStyle(
                        color: V3.rating,
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _skipMenuBody() {
    final colors = Theme.of(context).colorScheme;
    final items = _values(_Menu.skip).cast<_SkipItem>();
    // 「重置全部」项随片头尾开关出现/消失，同样走档位同步。
    _syncMenuValues(_Menu.skip, items);
    return PlaybackProgressBuilder(
      player: _session.player,
      listenBuffer: false,
      minInterval: const Duration(milliseconds: 500),
      builder: (context) {
        final range = _session.skipRange;
        final state = _session.player.state;
        final duration = state.duration;
        final currentIntro = _session.captureIntroSeconds();
        final currentOutro = _session.captureOutroSeconds();
        final trigger = outroTriggerSeconds(
          introSeconds: range.introSeconds,
          outroSeconds: range.outroSeconds,
          durationSeconds: duration.inSeconds,
        );
        // 卡内渲染：随设置卡宽（TV 420/PC 360）减内边距，不自带外壳。
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 6,
                children: [
                  Row(
                    children: [
                      Text(
                        tr('跳过片头片尾'),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const Spacer(),
                      Text(
                        tr('仅对当前剧集生效'),
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: .56),
                          fontSize: 13,
                        ),
                      ),
                    ],
                  ),
                  SkipTimelineBar(
                    range: range,
                    position: state.position,
                    duration: duration,
                  ),
                ],
              ),
            ),
            for (final (index, item) in items.indexed)
              ListenableBuilder(
                listenable: _options[index],
                builder: (context, _) {
                  final focused =
                      _options[index].hasPrimaryFocus && _focusRingVisible;
                  final ink = Colors.white.withValues(alpha: .92);
                  final subInk = Colors.white.withValues(alpha: .56);
                  if (item == _SkipItem.clear) {
                    return Semantics(
                      label: tr('重置全部'),
                      button: true,
                      excludeSemantics: true,
                      child: InkWell(
                        focusNode: _options[index],
                        onTap: () => _pick(_Menu.skip, item),
                        borderRadius: BorderRadius.circular(10),
                        focusColor: Colors.transparent,
                        hoverColor: _pc
                            ? Colors.white.withValues(alpha: .06)
                            : Colors.transparent,
                        highlightColor: Colors.transparent,
                        splashColor: Colors.transparent,
                        child: Container(
                          height: 44,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(
                              alpha: focused ? .12 : .06,
                            ),
                            borderRadius: BorderRadius.circular(10),
                            border: focused
                                ? Border.all(color: Colors.white, width: 2)
                                : null,
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            spacing: 6,
                            children: [
                              Icon(
                                Icons.restart_alt_rounded,
                                size: 18,
                                color: ink,
                              ),
                              Text(
                                tr('重置全部'),
                                style: TextStyle(
                                  color: ink,
                                  fontSize: 15,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  }
                  final isIntro = item == _SkipItem.intro;
                  final seconds = isIntro
                      ? range.introSeconds
                      : range.outroSeconds;
                  final active = seconds > 0;
                  final title = isIntro ? tr('跳过片头') : tr('跳过片尾');
                  final subtitle = isIntro
                      ? tr('确认设为 {0} · 左右微调', [formatSkipClock(currentIntro)])
                      : currentOutro == null
                      ? tr('左右微调')
                      : trigger != null
                      ? tr('确认设为 {0} · 播至 {1}', [
                          formatSkipClock(currentOutro),
                          formatSkipClock(trigger),
                        ])
                      : tr('确认设为 {0} · 左右微调', [formatSkipClock(currentOutro)]);
                  final accent = isIntro ? colors.primary : colors.tertiary;
                  final valueColor = active
                      ? accent
                      : Colors.white.withValues(alpha: .56);
                  return Semantics(
                    label:
                        '$title ${active ? formatSkipClock(seconds) : tr('关闭')}',
                    button: true,
                    excludeSemantics: true,
                    child: InkWell(
                      focusNode: _options[index],
                      onTap: () => _pick(_Menu.skip, item),
                      borderRadius: BorderRadius.circular(10),
                      focusColor: Colors.transparent,
                      hoverColor: _pc
                          ? Colors.white.withValues(alpha: .06)
                          : Colors.transparent,
                      highlightColor: Colors.transparent,
                      splashColor: Colors.transparent,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(
                            alpha: focused ? .12 : .06,
                          ),
                          borderRadius: BorderRadius.circular(10),
                          border: focused
                              ? Border.all(color: Colors.white, width: 2)
                              : null,
                        ),
                        child: Row(
                          spacing: 10,
                          children: [
                            Icon(
                              isIntro
                                  ? Icons.first_page_rounded
                                  : Icons.last_page_rounded,
                              size: 22,
                              color: focused
                                  ? Colors.black
                                  : active
                                  ? accent
                                  : Colors.white.withValues(alpha: .6),
                            ),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                spacing: 2,
                                children: [
                                  Text(
                                    title,
                                    style: TextStyle(
                                      color: ink,
                                      fontSize: 16,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  Text(
                                    subtitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: subInk,
                                      fontSize: 12,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              spacing: 2,
                              children: [
                                Icon(
                                  Icons.chevron_left_rounded,
                                  size: 18,
                                  color: seconds > 0
                                      ? valueColor
                                      : valueColor.withValues(alpha: .28),
                                ),
                                Text(
                                  active ? formatSkipClock(seconds) : tr('关闭'),
                                  style: TextStyle(
                                    color: valueColor,
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                                Icon(
                                  Icons.chevron_right_rounded,
                                  size: 18,
                                  color: seconds < dramaSkipMaxSeconds
                                      ? valueColor
                                      : valueColor.withValues(alpha: .28),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
          ],
        );
      },
    );
  }

  Widget _saveWarning(String warning) => Positioned(
    top: 27,
    left: _inset,
    right: _inset,
    child: Align(
      alignment: Alignment.topCenter,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: BoxDecoration(
          color: const Color(0xE6322424),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Text(
          warning,
          style: const TextStyle(color: Colors.white, fontSize: 16),
        ),
      ),
    ),
  );
}

/// 播控钮壳：焦点白边（PC 键盘显/鼠标隐）+ PC hover 微亮
/// 放大，hover 不抢键盘焦点。TV hoverable=false 行为不变。
class _ControlShell extends StatefulWidget {
  const _ControlShell({
    required this.node,
    required this.enabled,
    required this.shape,
    required this.hoverable,
    required this.focusRingVisible,
    required this.onTap,
    required this.builder,
  });
  final FocusNode node;
  final bool enabled;
  final ShapeBorder shape;
  final bool hoverable;
  final bool focusRingVisible;
  final VoidCallback? onTap;
  final Widget Function(bool focused, bool enabled, bool hovered) builder;

  @override
  State<_ControlShell> createState() => _ControlShellState();
}

class _ControlShellState extends State<_ControlShell> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.node,
    builder: (context, _) {
      final focused =
          widget.enabled &&
          widget.node.hasPrimaryFocus &&
          widget.focusRingVisible;
      final hovered = widget.hoverable && widget.enabled && _hovered;
      return AnimatedScale(
        scale: focused
            ? 1.08
            : hovered
            ? 1.05
            : 1,
        duration: Motion.of(context, const Duration(milliseconds: 120)),
        curve: Motion.enter,
        child: InkWell(
          focusNode: widget.node,
          canRequestFocus: widget.enabled,
          onTap: widget.onTap,
          onHover: widget.hoverable
              ? (value) {
                  if (value != _hovered) setState(() => _hovered = value);
                }
              : null,
          mouseCursor: widget.hoverable && widget.enabled
              ? SystemMouseCursors.click
              : MouseCursor.defer,
          customBorder: widget.shape,
          focusColor: Colors.transparent,
          hoverColor: Colors.transparent,
          highlightColor: Colors.transparent,
          splashColor: Colors.transparent,
          child: widget.builder(focused, widget.enabled, hovered),
        ),
      );
    },
  );
}

class _Shade extends StatelessWidget {
  const _Shade({required this.top});
  final bool top;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: Align(
      alignment: top ? Alignment.topCenter : Alignment.bottomCenter,
      child: SizedBox(
        width: double.infinity,
        height: top ? 130 : 220,
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: top
                  ? const [Color(0xA6000000), Color(0x00000000)]
                  : const [Color(0x00000000), Color(0xB3000000)],
            ),
          ),
        ),
      ),
    ),
  );
}

/// 音量浮层本体：订阅 player 音量流自刷新（外部 M 键/滚轮
/// 改值也同步百分比与滑块），拖/点/静音后本地立即刷新，
/// 不等流事件。换线换 player 时重订阅。
class _VolumePopover extends StatefulWidget {
  const _VolumePopover({
    super.key,
    required this.session,
    required this.focusNode,
    required this.focusRingVisible,
  });
  final PlaybackSession session;
  final FocusNode focusNode;
  final bool focusRingVisible;

  @override
  State<_VolumePopover> createState() => _VolumePopoverState();
}

class _VolumePopoverState extends State<_VolumePopover> {
  StreamSubscription<double>? _volumeSub;
  Player? _bound;

  void refresh() {
    if (mounted) setState(() {});
  }

  void _subscribe() {
    final player = widget.session.player;
    if (identical(player, _bound)) return;
    _bound = player;
    unawaited(_volumeSub?.cancel());
    _volumeSub = player.stream.volume.listen((_) => refresh());
  }

  @override
  void initState() {
    super.initState();
    _subscribe();
  }

  @override
  void didUpdateWidget(_VolumePopover oldWidget) {
    super.didUpdateWidget(oldWidget);
    _subscribe();
  }

  @override
  void dispose() {
    unawaited(_volumeSub?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final volume = session.player.state.volume.clamp(0.0, session.volumeMax);
    final muted = volume == 0;
    void setFromDy(double dy, double height) {
      // 轨道上下各留 12（滑块半径），落点按轨道段换算，
      // 点轨道顶正好 max、底正好 0。
      session.setVolume(
        volumeFromSliderDy(
          dy: dy - 12,
          height: height - 24,
          max: session.volumeMax,
        ).roundToDouble(),
      );
      refresh();
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '${volume.round()}%',
          style: const TextStyle(
            color: Colors.white,
            fontSize: 15,
            fontWeight: FontWeight.w700,
            fontFeatures: [FontFeature.tabularFigures()],
          ),
        ),
        const SizedBox(height: 8),
        Semantics(
          label: tr('音量'),
          value: '${volume.round()}%',
          increasedValue:
              '${(volume + 5).clamp(0, session.volumeMax).round()}%',
          decreasedValue:
              '${(volume - 5).clamp(0, session.volumeMax).round()}%',
          onIncrease: () {
            session.changeVolume(5);
            refresh();
          },
          onDecrease: () {
            session.changeVolume(-5);
            refresh();
          },
          child: ListenableBuilder(
            listenable: widget.focusNode,
            builder: (context, _) {
              final focused =
                  widget.focusNode.hasPrimaryFocus && widget.focusRingVisible;
              return Focus(
                focusNode: widget.focusNode,
                child: Container(
                  width: 52,
                  height: 156,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(12),
                    border: focused
                        ? Border.all(color: Colors.white, width: 2)
                        : Border.all(color: Colors.transparent, width: 2),
                  ),
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final height = constraints.maxHeight;
                      return GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTapDown: (details) =>
                            setFromDy(details.localPosition.dy, height),
                        onVerticalDragStart: (details) =>
                            setFromDy(details.localPosition.dy, height),
                        onVerticalDragUpdate: (details) =>
                            setFromDy(details.localPosition.dy, height),
                        child: CustomPaint(
                          painter: _VolumeTrackPainter(
                            fraction: session.volumeMax <= 0
                                ? 0
                                : volume / session.volumeMax,
                            hundredFraction: session.volumeMax > 100
                                ? 100 / session.volumeMax
                                : null,
                          ),
                        ),
                      );
                    },
                  ),
                ),
              );
            },
          ),
        ),
        const SizedBox(height: 4),
        // 静音钮只给鼠标/触摸点按，不进六键焦点链（确认键
        // 已是静音切换，避免上下调值与移焦打架）。
        Semantics(
          label: muted ? tr('取消静音') : tr('静音'),
          button: true,
          excludeSemantics: true,
          child: ExcludeFocus(
            child: IconButton(
              onPressed: () {
                session.toggleMute();
                refresh();
              },
              tooltip: muted ? tr('取消静音') : tr('静音'),
              icon: Icon(
                muted
                    ? Icons.volume_off_rounded
                    : volume < 50
                    ? Icons.volume_down_rounded
                    : Icons.volume_up_rounded,
              ),
              iconSize: 24,
              color: Colors.white,
              style: IconButton.styleFrom(
                fixedSize: const Size.square(44),
                overlayColor: Colors.transparent,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 竖向音量轨道：底轨+已填段+滑块圆点；音量增强时在
/// 100% 处画刻度，区分正常区与增强区。
class _VolumeTrackPainter extends CustomPainter {
  const _VolumeTrackPainter({
    required this.fraction,
    required this.hundredFraction,
  });
  final double fraction;
  final double? hundredFraction;

  @override
  void paint(Canvas canvas, Size size) {
    const pad = 12.0;
    final x = size.width / 2;
    final top = pad;
    final bottom = size.height - pad;
    final track = Paint()
      ..color = Colors.white.withValues(alpha: .25)
      ..strokeWidth = 5
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(x, top), Offset(x, bottom), track);
    final y = bottom - (bottom - top) * fraction.clamp(0.0, 1.0);
    if (y < bottom) {
      canvas.drawLine(
        Offset(x, y),
        Offset(x, bottom),
        Paint()
          ..color = Colors.white
          ..strokeWidth = 5
          ..strokeCap = StrokeCap.round,
      );
    }
    if (hundredFraction case final hundred?) {
      final tickY = bottom - (bottom - top) * hundred;
      canvas.drawLine(
        Offset(x - 9, tickY),
        Offset(x + 9, tickY),
        Paint()
          ..color = Colors.white.withValues(alpha: .55)
          ..strokeWidth = 2,
      );
    }
    canvas.drawCircle(Offset(x, y), 9, Paint()..color = Colors.white);
  }

  @override
  bool shouldRepaint(_VolumeTrackPainter oldDelegate) =>
      fraction != oldDelegate.fraction ||
      hundredFraction != oldDelegate.hundredFraction;
}

class _MenuEnter extends StatelessWidget {
  const _MenuEnter({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final duration = Motion.of(context, Motion.medium);
    if (duration == Duration.zero) return child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: duration,
      curve: Motion.enter,
      builder: (context, t, child) => Opacity(
        opacity: t,
        child: Transform.translate(
          offset: Offset(24 * (1 - t), 0),
          child: child,
        ),
      ),
      child: child,
    );
  }
}
