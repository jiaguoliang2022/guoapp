import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../widgets/focus_ring.dart';
import '../../app_language.dart';
import '../../content_translation.dart';
import '../../drama_details.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../player/chip_reveal.dart';
import '../player/episode_order.dart';
import '../v3/v3_tokens.dart';
import '../widgets/cover_image.dart';
import '../widgets/translated_text.dart';
import 'poster_glow.dart';
import 'update_read_chip.dart';

/// TV 详情页（糖葫芦 Haw 版式对齐，Jordan 2026-12-20 参考图）：
/// 顶栏左返回+剧名、右侧功能钮；左栏海报/剧名/徽标/标签/播放量/
/// 追剧钮/简介卡；右栏系列多季卡横排（当前季红底标当前/正在浏览，
/// 季卡行本身即查全季）、选集标题+排序、线路、集数区间切换、
/// 集数 8 列栅格逐格走；底栏左下载钮+整宽红色立即播放。
/// 糖果功能不删：剧评/相关/换源/为其他用户追剧放顶栏右功能钮，
/// 更新已读放左栏追剧钮下，下载选集即底栏下载钮，简介卡 OK 展开
/// 弹窗；无真实数据/无能力时对应钮不出现，不造假钮。
/// 点集直接播放，只有下载选集进选集页。六键闭环：确认/返回/四向，
/// 空格/回车=OK 由上层 ActivateIntent 统一。

const _background = V3.bgPrimary; // 暖黑氛围底
const _accent = Colors.white; // 焦点白描边
const _red = Color(0xFFF6121D); // Haw 红：当前季/立即播放/当前集
const _scoreColor = V3.rating;
const _rowGap = 10.0;
const _columnGap = 10.0;
const _focusDuration = Duration(milliseconds: 150);
const _focusShadow = [
  BoxShadow(color: Color(0x80000000), blurRadius: 22, offset: Offset(0, 8)),
];

// 区间大小与 TV 播放选集面板共用 tvEpisodeRangeSize=50
// （糖葫芦详情/播放面板均为「第 1–50 集」）；手机/PC 仍 20。

final _arrows = {
  LogicalKeyboardKey.arrowUp,
  LogicalKeyboardKey.arrowDown,
  LogicalKeyboardKey.arrowLeft,
  LogicalKeyboardKey.arrowRight,
};

/// 左栏宽：屏宽 35%，钳制 270–540（1280→448，1920→540）。
double tvDetailLeftWidth(double width) => (width * 0.35).clamp(270.0, 540.0);

/// 选集列数固定 8 列（Haw 版式）；窄屏按格宽下限钳到 6，
/// 1280/1920 恒 8。
int tvDetailColumns(double rightWidth) =>
    ((rightWidth + _columnGap) / 86).floor().clamp(6, 8);

/// 网格完整可见行数（其下再渲染一行半透明预览）。
int tvDetailVisibleRows(double gridHeight, [double cellHeight = 62]) =>
    math.max(1, ((gridHeight + _rowGap) / (cellHeight + _rowGap)).floor());

TextStyle _text(
  double size,
  double line,
  Color color, [
  FontWeight weight = FontWeight.w400,
]) => TextStyle(
  fontSize: size,
  height: line / size,
  color: color,
  fontWeight: weight,
);

(List<double>, List<Color>) _eased(Color color, List<(double, double)> keys) {
  const steps = 8;
  final stops = <double>[];
  final colors = <Color>[];
  for (var i = 0; i + 1 < keys.length; i++) {
    final (from, fromAlpha) = keys[i];
    final (to, toAlpha) = keys[i + 1];
    for (var step = 0; step < steps; step++) {
      final t = step / steps;
      stops.add(from + (to - from) * t);
      colors.add(
        color.withValues(
          alpha: fromAlpha + (toAlpha - fromAlpha) * t * t * (3 - 2 * t),
        ),
      );
    }
  }
  final (last, lastAlpha) = keys.last;
  stops.add(last);
  colors.add(color.withValues(alpha: lastAlpha));
  return (stops, colors);
}

/// 播放量格式化：12345678 → 1234.6万，1.2亿同理；非数字原样
/// （与手机详情同一口径，本页本地实现不跨文件耦合）。
String _formatViews(String raw) {
  final value = int.tryParse(raw.replaceAll(',', ''));
  if (value == null) return raw;
  String trim(double v) =>
      v.toStringAsFixed(1).replaceFirst(RegExp(r'\.0$'), '');
  if (value >= 100000000) return '${trim(value / 100000000)}亿';
  if (value >= 10000) return '${trim(value / 10000)}万';
  return '$value';
}

/// 焦点分区图（显式段表，方向键只走表内边，查不到停住）：
/// top 顶栏（返回+功能钮）/ left 左栏（追剧/更新已读/简介卡）/
/// seasons 季卡 / lines 线路 / order 排序 / ranges 区间 /
/// grid 集数栅格 / bottom 底栏（下载/立即播放）/
/// status 空集状态区（重试钮持真实焦点）。
enum _Zone { top, left, seasons, lines, order, ranges, grid, bottom, status }

/// 各区钮稳定 id：条件钮异步插入/消失（剧评预探、下载就绪、
/// 更新已读）时焦点认 id 不认下标，同一焦点环不换标签。
enum _TopId { back, switchSource, related, reviews, other, reserve, refresh }

enum _LeftId { follow, update, description }

enum _BottomId { download, play }

typedef _Metrics = ({
  double inset,
  double topInset,
  double bottomInset,
  double topBar,
  double bottomBar,
  double gapTop,
  double gapBottom,
  double leftWidth,
  double cellHeight,
  bool compact,
});

_Metrics _metricsOf(Size size) {
  final compact = size.height < 600;
  return (
    inset: size.width >= 1600
        ? 56.0
        : size.width >= 1100
        ? 44.0
        : 32.0,
    topInset: compact ? 14.0 : 22.0,
    bottomInset: compact ? 12.0 : 18.0,
    topBar: compact ? 46.0 : 54.0,
    bottomBar: compact ? 54.0 : 62.0,
    gapTop: compact ? 10.0 : 16.0,
    gapBottom: compact ? 10.0 : 14.0,
    leftWidth: tvDetailLeftWidth(size.width),
    cellHeight: size.height >= 900
        ? 70.0
        : size.height < 480
        ? 46.0
        : compact
        ? 52.0
        : 62.0,
    compact: compact,
  );
}

class TelevisionDetail extends StatefulWidget {
  const TelevisionDetail({
    super.key,
    required this.details,
    required this.store,
    required this.status,
    required this.onResume,
    required this.onEpisode,
    required this.onSeason,
    required this.onLine,
    required this.onDescription,
    this.onOtherFollows,
    this.onReviews,
    this.onDownload,
    this.onSwitchSource,
    this.onRelated,
    this.onReserve,
    this.reserveLabel,
    this.onRefresh,
  });
  final DramaDetails details;
  final LocalStore store;
  final Widget status;

  /// 底栏「立即播放/继续播放」；null（未 ready）时钮变暗但仍是
  /// 落点，OK 转交 status 重试钮，不留死钮。
  final VoidCallback? onResume;
  final ValueChanged<int> onEpisode;

  /// 季卡 OK 换季（季卡行即查全季，不再单设查全季钮）。
  final ValueChanged<DramaSeason> onSeason;
  final ValueChanged<String> onLine;

  /// 简介卡 OK 展开弹窗；关闭还焦由调用方 whenComplete(refocus)。
  final VoidCallback onDescription;

  /// 顶栏右功能钮：为其他用户追剧 / 剧评 / 换源播放 / 相关作品，
  /// 复用手机/PC 同一逻辑；null 时该钮不出现（无能力/无数据）。
  final VoidCallback? onOtherFollows;
  final VoidCallback? onReviews;
  final VoidCallback? onSwitchSource;
  final VoidCallback? onRelated;
  final VoidCallback? onReserve;
  final String? reserveLabel;
  final VoidCallback? onRefresh;

  /// 底栏下载钮=下载选集入口；null（无下载能力/集数未就绪）时
  /// 隐藏下载钮，立即播放整宽。
  final VoidCallback? onDownload;

  @override
  State<TelevisionDetail> createState() => TelevisionDetailState();
}

class TelevisionDetailState extends State<TelevisionDetail> {
  final _focus = FocusNode();
  final _statusFocus = FocusNode(canRequestFocus: false, skipTraversal: true);
  final _seasonKeys = <GlobalKey>[];
  final _lineKeys = <GlobalKey>[];

  /// 当前焦点区与各区记忆钮。初始落底栏立即播放（详情落点口径）。
  _Zone _zone = _Zone.bottom;
  _Zone _rightZone = _Zone.grid; // 右栏记忆区，跨栏恢复
  _TopId _topId = _TopId.back;
  _LeftId _leftId = _LeftId.follow;
  _BottomId _bottomId = _BottomId.play;
  List<_TopId> _lastTopIds = const [_TopId.back];
  List<_LeftId> _lastLeftIds = const [_LeftId.follow];
  List<_BottomId> _lastBottomIds = const [_BottomId.play];

  /// 用户已用方向键/点按导航过：集数到达、_entered、重试
  /// autofocus 等异步落焦只在未导航或焦点丢失时抢焦，
  /// 已移动的游标不被重置回播放钮（287 审计 P0）。
  bool _navigated = false;
  int? _season;
  int? _line;
  int _range = 0;
  int _top = 0;
  int? _cell;
  int _columns = 8;
  int _visibleRows = 3;
  double _cellHeight = 62;
  Object? _located;
  bool _orderSeen = EpisodeOrder.reversed.value;
  Timer? _repeat;
  LogicalKeyboardKey? _held;
  int _repeatCount = 0;
  DateTime? _lastStepAt;
  bool _rapidStep = false;

  /// 长按重复步进时网格/横排动画缩短到步进间隔以内，
  /// 焦点格不跑出可见窗等动画追（287 审计 P1）。
  Duration get _motionDuration => _repeatCount > 0 || _rapidStep
      ? const Duration(milliseconds: 45)
      : _focusDuration;

  @visibleForTesting
  String get debugZone => _zone.name;
  @visibleForTesting
  String get debugFocusId => switch (_zone) {
    _Zone.top => 'top:${_topId.name}',
    _Zone.left => 'left:${_leftId.name}',
    _Zone.bottom => 'bottom:${_bottomId.name}',
    _Zone.seasons => 'seasons:$_seasonIndex',
    _Zone.lines => 'lines:$_lineIndex',
    _Zone.ranges => 'ranges:$_range',
    _Zone.grid => 'grid:$_cell',
    _Zone.order => 'order',
    _Zone.status => 'status',
  };
  @visibleForTesting
  bool get debugOnLeftColumn => _zone == _Zone.left;
  @visibleForTesting
  bool get debugNavigated => _navigated;
  @visibleForTesting
  String get debugRightRow => _rightZone.name;
  @visibleForTesting
  int? get debugCellIndex => _cell;
  @visibleForTesting
  int get debugRange => _range;
  @visibleForTesting
  int get debugColumns => _columns;
  @visibleForTesting
  int get debugVisibleRows => _visibleRows;

  DramaDetails get _details => widget.details;
  List<Episode> get _episodes => _details.episodes;
  bool get _seasoned => _details.seasons.length > 1;
  bool get _lined => _details.playLines.length > 1;
  int get _lineIndex =>
      (_line ??
              math.max(
                0,
                _details.playLines.indexWhere(
                  (line) => line.id == _details.lineId,
                ),
              ))
          .clamp(0, math.max(0, _details.playLines.length - 1));
  bool get _ranged => _episodes.length > tvEpisodeRangeSize;
  int get _rangeCount => (_episodes.length / tvEpisodeRangeSize).ceil();
  int get _start => _range * tvEpisodeRangeSize;
  int get _end => math.min(_start + tvEpisodeRangeSize, _episodes.length);
  int get _rows => ((_end - _start) / _columns).ceil();
  int get _maxTop => math.max(0, _rows - _visibleRows);
  UpdateReadInfo get _updateInfo => updateReadInfo(
    widget.store,
    dramaId: _details.drama.id,
    seasonIds: [for (final season in _details.seasons) season.drama.id],
  );

  List<_TopId> get _topIds => [
    _TopId.back,
    if (widget.onSwitchSource != null) _TopId.switchSource,
    if (widget.onRelated != null) _TopId.related,
    if (widget.onReviews != null) _TopId.reviews,
    if (widget.onOtherFollows != null) _TopId.other,
    if (widget.onReserve != null) _TopId.reserve,
    if (widget.onRefresh != null) _TopId.refresh,
  ];

  List<_LeftId> get _leftIds => [
    _LeftId.follow,
    if (_updateInfo.hasUpdates) _LeftId.update,
    if (_details.drama.description.isNotEmpty) _LeftId.description,
  ];

  List<_BottomId> get _bottomIds => [
    if (widget.onDownload != null) _BottomId.download,
    _BottomId.play,
  ];

  /// 条件钮插入/消失后对账：焦点 id 还在就原样保留；消失时
  /// 按旧顺序落最近存活项（先向后、再向前），不按下标变身。
  T _reconcile<T>(T current, List<T> now, List<T> before) {
    if (now.contains(current)) return current;
    final at = before.indexOf(current);
    for (var i = at + 1; i < before.length; i++) {
      if (now.contains(before[i])) return before[i];
    }
    for (var i = at - 1; i >= 0; i--) {
      if (now.contains(before[i])) return before[i];
    }
    return now.first;
  }

  void _reconcileIds() {
    _topId = _reconcile(_topId, _topIds, _lastTopIds);
    _lastTopIds = _topIds;
    _leftId = _reconcile(_leftId, _leftIds, _lastLeftIds);
    _lastLeftIds = _leftIds;
    _bottomId = _reconcile(_bottomId, _bottomIds, _lastBottomIds);
    _lastBottomIds = _bottomIds;
  }

  int get _seasonIndex =>
      (_season ??
              math.max(
                0,
                _details.seasons.indexWhere(
                  (season) => season.drama.id == _details.drama.id,
                ),
              ))
          .clamp(0, math.max(0, _details.seasons.length - 1));

  /// 右栏可用区（自上而下与视觉同序）：季卡→选集标题排序→
  /// 线路→区间→网格。空集时只有季卡，status 区单独处理。
  List<_Zone> get _availableRight => [
    if (_seasoned) _Zone.seasons,
    if (_episodes.length > 1) _Zone.order,
    if (_episodes.isNotEmpty && _lined) _Zone.lines,
    if (_episodes.isNotEmpty && _ranged) _Zone.ranges,
    if (_episodes.isNotEmpty) _Zone.grid,
  ];

  bool get _reversed => EpisodeOrder.reversed.value;

  /// 绝对集下标在其区间内的展示偏移（倒序时镜像，区间 50 本地换算）。
  int _offsetOf(int index) {
    final start = index ~/ tvEpisodeRangeSize * tvEpisodeRangeSize;
    final end = math.min(start + tvEpisodeRangeSize, _episodes.length);
    return _reversed ? end - 1 - index : index - start;
  }

  /// 当前区间内展示偏移对应的绝对集下标。
  int _indexAt(int offset) => _reversed ? _end - 1 - offset : _start + offset;

  /// 当前区间在展示顺序中的位置（倒序末组在前）。
  int get _rangePosition => _reversed ? _rangeCount - 1 - _range : _range;

  @override
  void initState() {
    super.initState();
    // 初始焦点无条件落底栏立即播放：加载期/下架无重试时也必须
    // 有可见焦点环，早按方向键不被吞（287 审计 P0）。调用方
    // focusPlay/focusEpisode 的 post-frame 回调注册更晚，会覆盖
    // 这里的默认落点；status 重试钮不 autofocus 抢焦，方向键可达。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          (ModalRoute.of(context)?.isCurrent ?? true) &&
          !_focus.hasPrimaryFocus &&
          !_statusFocus.hasFocus) {
        _focus.requestFocus();
      }
    });
    // status 重试钮获焦后刷新焦点环视觉。
    _statusFocus.addListener(_onStatusFocusChange);
    // PC 双模：键盘/鼠标高亮模式切换时刷新白边显隐。
    FocusManager.instance.addListener(_onStatusFocusChange);
    // 续播到远区间时季卡先滚入可见，不等第一次方向键。
    _reveal();
  }

  @override
  void didUpdateWidget(TelevisionDetail oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 集数到达后焦点仲裁：用户未导航时收回主体默认落点；
    // 已导航且主体仍持焦时保留游标不抢；焦点丢失（status
    // 重试钮随集数到达卸载、掉回 scope）时收回主体且保留
    // 分区/格记忆，换季瞬态恢复原区不瞬移。
    if (oldWidget.details.episodes.isEmpty && _episodes.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? true)) {
          return;
        }
        final primary = FocusManager.instance.primaryFocus;
        final lost = primary == null || primary is FocusScopeNode;
        if (!_focus.hasPrimaryFocus && (!_navigated || lost)) {
          _focus.requestFocus();
        }
      });
      _reveal();
    }
    // 焦点丢失收回：重试钮点按后 status 切 loading 卸载按钮、
    // 失败回来重试钮不 autofocus，焦点掉回 scope 时方向键全死；
    // 本页仍是当前路由且焦点不在重试钮上时收回主体，游标分区
    // 不动。弹窗/播放页盖住时 isCurrent 为假，让位不抢。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
      final primary = FocusManager.instance.primaryFocus;
      final lost = primary == null || primary is FocusScopeNode;
      if (lost && !_statusFocus.hasFocus) _focus.requestFocus();
    });
  }

  void _onStatusFocusChange() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _stopRepeat();
    FocusManager.instance.removeListener(_onStatusFocusChange);
    _statusFocus.removeListener(_onStatusFocusChange);
    _focus.dispose();
    _statusFocus.dispose();
    super.dispose();
  }

  /// 落底栏立即播放（进页默认落点）。
  void focusPlay() => _move(() {
    _zone = _Zone.bottom;
    _bottomId = _BottomId.play;
  });

  /// 异步就绪落焦（_entered/自动播放未播）：用户已导航且焦点
  /// 还在详情内（主体或 status 重试钮）时不抢，保留游标；
  /// 未导航或焦点丢失才落播放钮。
  void focusPlayIfIdle() {
    final primary = FocusManager.instance.primaryFocus;
    final lost = primary == null || primary is FocusScopeNode;
    if (_navigated && !lost) return;
    focusPlay();
  }

  /// 弹窗/弹层关闭后显式恢复详情游标焦点（不重置分区/格）。
  void refocus() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && (ModalRoute.of(context)?.isCurrent ?? true)) {
        _focus.requestFocus();
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void focusEpisode(int index) {
    _locate();
    if (index < 0 || index >= _episodes.length) return;
    _move(() {
      _zone = _Zone.grid;
      _rightZone = _Zone.grid;
      _show(index);
      _cell = index;
    });
  }

  void _locate() {
    // 键含线路与首末集号：同集数换线（详情内切线/播放页换线
    // 返回）也要清游标跟随已选线路与续播集，不能只看集数
    // 长度留陈旧线路游标（287 审计 P1）。
    final key = (
      _details.drama.id,
      _details.lineId,
      _episodes.length,
      _episodes.firstOrNull?.number,
      _episodes.lastOrNull?.number,
    );
    if (key == _located) return;
    _located = key;
    _cell = null;
    _season = null;
    _line = null;
    if (_episodes.isNotEmpty) _show(_details.resumeIndex);
  }

  void _show(int index) {
    _range = index ~/ tvEpisodeRangeSize;
    _keep(index);
  }

  void _keep(int index) {
    final row = _offsetOf(index) ~/ _columns;
    _top =
        (row < _top
                ? row
                : row > _top + _visibleRows - 1
                ? row - _visibleRows + 1
                : _top)
            .clamp(0, _maxTop);
  }

  bool _visible(int index) {
    if (index < _start || index >= _end) return false;
    final row = _offsetOf(index) ~/ _columns;
    return row >= _top && row < _top + _visibleRows;
  }

  /// 集数变化后游标集失效（换季/换线集数变短）时补一个有效落点，
  /// 不动当前区间窗口；进网格时再按可见性精修（_enterGrid）。
  void _ensureCellValid() {
    if (_episodes.isEmpty) return;
    final cell = _cell;
    if (cell != null && cell >= 0 && cell < _episodes.length) return;
    _cell = _visible(_details.resumeIndex)
        ? _details.resumeIndex
        : _indexAt(math.min(_top * _columns, _end - _start - 1));
  }

  void _move(VoidCallback change) {
    setState(change);
    _focus.requestFocus();
    _reveal();
  }

  void _stopRepeat() {
    _repeat?.cancel();
    _repeat = null;
    _held = null;
    _repeatCount = 0;
  }

  /// 游标快照：长按步进无变化（到边缘）时停定时器空转。
  Object get _cursorSnapshot =>
      (_zone, _topId, _leftId, _bottomId, _season, _line, _range, _cell, _top);

  KeyEventResult _onKey(KeyEvent event) {
    final key = event.logicalKey;
    // KeyUp 先处理：被弹窗遮盖/焦点已移走时松手也要清长按，
    // 否则 _held 残留、定时器在遮盖下空转（287 审计 P1）。
    if (event is KeyUpEvent) {
      if (key == _held) _stopRepeat();
      return KeyEventResult.ignored;
    }
    if (!_arrows.contains(key) ||
        !_focus.hasPrimaryFocus ||
        pageRouteCovered(context)) {
      if (pageRouteCovered(context)) _stopRepeat();
      return KeyEventResult.ignored;
    }
    if (event is KeyRepeatEvent) {
      return key == _held ? KeyEventResult.handled : KeyEventResult.ignored;
    }
    _stopRepeat();
    _navigated = true;
    final now = DateTime.now();
    _rapidStep =
        _lastStepAt != null &&
        now.difference(_lastStepAt!) < const Duration(milliseconds: 200);
    _lastStepAt = now;
    final before = _cursorSnapshot;
    final (handled, refocus) = _step(key);
    if (!handled) return KeyEventResult.ignored;
    if (!refocus) {
      // 焦点已交给 status 重试钮，只刷新分区视觉，不抢回；
      // 也不启动长按重复，否则定时器会在回左栏后又跨回来。
      setState(() {});
      return KeyEventResult.handled;
    }
    _move(() {});
    if (_cursorSnapshot == before) return KeyEventResult.handled;
    _held = key;
    _repeat = Timer(
      const Duration(milliseconds: 400),
      () => _accelerate(key, 0),
    );
    return KeyEventResult.handled;
  }

  void _accelerate(LogicalKeyboardKey key, int count) {
    if (!mounted ||
        !_focus.hasPrimaryFocus ||
        pageRouteCovered(context) ||
        _held != key) {
      _stopRepeat();
      return;
    }
    _repeatCount = count + 1;
    final before = _cursorSnapshot;
    final (handled, refocus) = _step(key);
    if (!handled) {
      _stopRepeat();
      return;
    }
    if (refocus) {
      _move(() {});
    } else {
      setState(() {});
      _stopRepeat();
      return;
    }
    if (_cursorSnapshot == before) {
      _stopRepeat();
      return;
    }
    _repeat = Timer(
      Duration(milliseconds: math.max(50, 150 - count * 10)),
      () => _accelerate(key, count + 1),
    );
  }

  /// 返回（是否处理， 是否把焦点收回主体）。跨到 status 重试钮时
  /// 焦点不在主体上，refocus 为 false。分区边表（六键闭环）：
  /// top：左右逐钮边缘停；下：返回→左栏追剧、功能钮→右栏记忆区。
  /// 跨栏进左栏（顶栏下/右栏左/status 左）落顶部追剧钮，
  /// 只有底栏下载上键落左栏末项（几何最近），不跳简介卡。
  /// left：上下逐钮，首上→顶栏返回，末下→底栏下载/播放；
  ///       右→右栏记忆区，左停。
  /// seasons/lines：左右逐格，首左→左栏；上→上一区/顶栏功能钮；
  ///       下→下一区（空集下→status/底栏）。
  /// order：左→左栏，右停；上下同右栏区链。
  /// ranges：左右切换区间，展示首区间左→左栏，末区间右停；
  ///       上→上一区，下→网格。
  /// grid：左右线性逐集跨行跨区间，展示首集左→左栏；上：行内上移，
  ///       组首行→上一区/顶栏；下：行内下移，组末跨区间，
  ///       最后一集行→底栏立即播放。
  /// bottom：左下载→左栏末钮（无下载播放左→左栏末钮）、
  ///       右边缘停；上：下载→左栏末钮、
  ///       播放→网格记忆格（空集→status/季卡/左栏）；下停。
  /// status（重试钮真实焦点，见 _status 的 onKeyEvent）：
  ///       左→左栏，上→季卡/顶栏，下→底栏播放，右停。
  (bool, bool) _step(LogicalKeyboardKey key) {
    final up = key == LogicalKeyboardKey.arrowUp;
    final down = key == LogicalKeyboardKey.arrowDown;
    final left = key == LogicalKeyboardKey.arrowLeft;
    // 记忆区瞬态不可用（换季集数清空、线路变单条、区间消失）：
    // 方向键先逃到相邻稳定区，不对空表取下标、不吞键无落点。
    if (_zone != _Zone.top &&
        _zone != _Zone.left &&
        _zone != _Zone.bottom &&
        _zone != _Zone.status &&
        !_availableRight.contains(_zone)) {
      if (left) {
        _enterLeft();
      } else if (up) {
        _zone = _seasoned && _zone != _Zone.seasons ? _Zone.seasons : _Zone.top;
        if (_zone == _Zone.top) _topId = _firstFuncOrBack;
      } else if (down) {
        if (_episodes.isEmpty && _focusStatus()) {
          _zone = _Zone.status;
          return (true, false);
        }
        _enterBottom(_BottomId.play);
      } else {
        // 右键不吞一拍：落回可用右栏区（记忆区已失效时
        // _enterRight 落网格/status/季卡稳定区）。
        return _enterRight();
      }
      return (true, true);
    }
    switch (_zone) {
      case _Zone.top:
        if (left || !up && !down) {
          final ids = _topIds;
          final index = ids.indexOf(_topId);
          _topId = ids[(index + (left ? -1 : 1)).clamp(0, ids.length - 1)];
        } else if (down) {
          if (_topId == _TopId.back) {
            _enterLeft();
          } else {
            return _enterRight();
          }
        } // 上停住
      case _Zone.left:
        if (up || down) {
          final ids = _leftIds;
          final index = ids.indexOf(_leftId);
          final next = index + (down ? 1 : -1);
          if (next < 0) {
            _zone = _Zone.top;
            _topId = _TopId.back;
          } else if (next >= ids.length) {
            _enterBottom(
              _bottomIds.contains(_BottomId.download)
                  ? _BottomId.download
                  : _BottomId.play,
            );
          } else {
            _leftId = ids[next];
          }
        } else if (!left) {
          return _enterRight();
        } // 左停住
      case _Zone.bottom:
        if (left || !up && !down) {
          final ids = _bottomIds;
          final index = ids.indexOf(_bottomId);
          if (left && index <= 0) {
            // 底栏左端再左续左栏末项（简介卡/更新已读/追剧）：
            // 无下载钮时播放左键、或下载钮再左键都不停住装死，
            // 左栏全路径一键一格可达（豆包 P1-2/P2-4）。
            _zone = _Zone.left;
            _leftId = _leftIds.last;
          } else {
            _bottomId = ids[(index + (left ? -1 : 1)).clamp(0, ids.length - 1)];
          }
        } else if (up) {
          if (_bottomId == _BottomId.download) {
            _zone = _Zone.left;
            _leftId = _leftIds.last;
          } else if (_episodes.isNotEmpty) {
            _enter(_Zone.grid);
          } else {
            return _enterRight();
          }
        } // 下停住
      case _Zone.seasons:
      case _Zone.lines:
      case _Zone.order:
      case _Zone.ranges:
      case _Zone.grid:
        if (up || down) return _rightVertical(down);
        _rightSide(left ? -1 : 1);
      case _Zone.status:
        // 主体持焦但记忆在 status（重试钮已卸载）：左/上/下
        // 逃回稳定区，右停住——与重试钮真实焦点口径一致
        // （此前右键误入上键分支跳季卡/顶栏，不对称）。
        if (left) {
          _enterLeft();
        } else if (down) {
          _enterBottom(_BottomId.play);
        } else if (up && _seasoned) {
          _enter(_Zone.seasons);
        } else if (up) {
          _zone = _Zone.top;
          _topId = _firstFuncOrBack;
        } // 右停住，status 区环仍可见
    }
    return (true, true);
  }

  _TopId get _firstFuncOrBack => _topIds.length > 1 ? _topIds[1] : _TopId.back;

  void _enterBottom(_BottomId id) {
    _zone = _Zone.bottom;
    _bottomId = id;
  }

  /// 跨栏进左栏落顶部追剧（左栏顺序：追剧→更新已读→简介卡）。
  void _enterLeft() {
    _zone = _Zone.left;
    _leftId = _LeftId.follow;
  }

  /// 跨入右栏：落记忆区（首次网格当前集）；空集直达 status
  /// 重试钮，无重试落季卡，再无则落左栏（顶栏/底栏跨入时
  /// 左栏是唯一稳定落点，左栏右键跨入则停在左栏）。
  (bool, bool) _enterRight() {
    if (_episodes.isEmpty) {
      if (_focusStatus()) {
        _zone = _Zone.status;
        return (true, false);
      }
      if (_seasoned) {
        _enter(_Zone.seasons);
      } else if (_zone != _Zone.left) {
        _enterLeft();
      }
      return (true, true);
    }
    _enter(_availableRight.contains(_rightZone) ? _rightZone : _Zone.grid);
    return (true, true);
  }

  (bool, bool) _rightVertical(bool down) {
    if (_zone == _Zone.grid && _gridStep(down ? _columns : -_columns)) {
      return (true, true);
    }
    final zones = _availableRight;
    final index = zones.indexOf(_zone);
    if (down) {
      if (index >= 0 && index + 1 < zones.length) {
        _enter(zones[index + 1]);
      } else if (_episodes.isEmpty) {
        // 空集季卡下：重试钮优先，无重试落底栏播放。
        if (_focusStatus()) {
          _zone = _Zone.status;
          return (true, false);
        }
        _enterBottom(_BottomId.play);
      } else {
        // 网格最后一行下：底栏立即播放。
        _enterBottom(_BottomId.play);
      }
    } else if (index > 0) {
      _enter(zones[index - 1]);
    } else {
      // 右栏最上区上：顶栏首个功能钮（无功能钮落返回）。
      _zone = _Zone.top;
      _topId = _firstFuncOrBack;
    }
    return (true, true);
  }

  void _rightSide(int delta) {
    switch (_zone) {
      case _Zone.order:
        if (delta < 0) _enterLeft();
      case _Zone.seasons:
        if (delta < 0 && _seasonIndex == 0) {
          _enterLeft();
        } else {
          _season = (_seasonIndex + delta).clamp(
            0,
            _details.seasons.length - 1,
          );
        }
      case _Zone.lines:
        if (delta < 0 && _lineIndex == 0) {
          _enterLeft();
        } else {
          _line = (_lineIndex + delta).clamp(0, _details.playLines.length - 1);
        }
      case _Zone.ranges:
        // 左右按展示顺序切区间：倒序时右键去绝对组号更小的组；
        // 展示最左一组再左键回左栏，展示末组右键停住。
        if (delta < 0 && _rangePosition == 0) {
          _enterLeft();
          break;
        }
        final range = (_range + (_reversed ? -delta : delta)).clamp(
          0,
          _rangeCount - 1,
        );
        if (range != _range) {
          _range = range;
          _top = 0;
          _syncCellToRange();
        }
      case _Zone.grid:
        _enterGridIfStale();
        // 左右线性逐集跨行跨区间往返对称（与播放器选集面板同
        // 口径）：行首左键回上一行末集、区间首回上一区间末集，
        // 只有展示首集左键回左栏。
        final atDisplayFirst = _reversed
            ? _cell == _episodes.length - 1
            : _cell == 0;
        if (delta < 0 && atDisplayFirst) {
          _enterLeft();
          break;
        }
        final cell = (_cell! + (_reversed ? -delta : delta)).clamp(
          0,
          _episodes.length - 1,
        );
        final range = cell ~/ tvEpisodeRangeSize;
        if (range != _range) {
          _range = range;
          _top = delta > 0 ? 0 : _maxTop;
        }
        _cell = cell;
        _keep(cell);
      default:
        break;
    }
  }

  /// 网格上下步进；返回 false 表示组首行上键交回上一区
  /// （区间行一键可达，不连按穿过所有前区间），
  /// 组末行下键跨区间、末区间下键交底栏（由调用方处理）。
  bool _gridStep(int delta) {
    _enterGridIfStale();
    // delta 是展示行距（±列数）：倒序时展示下一行是更小的集号，
    // 全部在展示偏移空间里走，最后映射回绝对下标。
    final offset = _offsetOf(_cell!);
    final row = offset ~/ _columns;
    final size = _end - _start;
    if (delta < 0) {
      if (row == 0) return false;
      _cell = _indexAt(offset + delta);
    } else if (row + 1 < _rows) {
      _cell = _indexAt(math.min(offset + delta, size - 1));
    } else {
      // 展示顺序的下一区间：倒序时是绝对组号减一。
      final next = _range + (_reversed ? -1 : 1);
      if (next < 0 || next >= _rangeCount) return false;
      final column = offset % _columns;
      _range = next;
      _top = 0;
      _cell = _indexAt(math.min(column, _end - _start - 1));
    }
    _keep(_cell!);
    return true;
  }

  void _enter(_Zone zone) {
    _zone = zone;
    _rightZone = zone;
    if (zone == _Zone.grid) _enterGrid();
  }

  void _enterGrid() {
    if (_episodes.isEmpty) return;
    // 首落点认续播集（与立即播放同一集），不是已看完的当前集；
    // 无记录时 resumeIndex 为展示首集方向的第 0 集。
    _cell = [_cell, _details.resumeIndex].firstWhere(
      (cell) => cell != null && _visible(cell),
      orElse: () => _indexAt(math.min(_top * _columns, _end - _start - 1)),
    );
    _keep(_cell!);
  }

  /// 区间行换区间后同步选集游标：续播集在本区间停续播集，
  /// 否则落区间内展示首集（与播放器选集面板一致）。
  void _syncCellToRange() {
    final resume = _details.resumeIndex;
    _cell = resume >= _start && resume < _end ? resume : _indexAt(0);
    _keep(_cell!);
  }

  void _enterGridIfStale() {
    final cell = _cell;
    if (cell == null || cell < _start || cell >= _end) _enterGrid();
  }

  bool _focusStatus() {
    final node = _statusFocus.descendants
        .where((node) => node.canRequestFocus && !node.skipTraversal)
        .firstOrNull;
    if (node == null) return false;
    node.requestFocus();
    return true;
  }

  void _activate() {
    switch (_zone) {
      case _Zone.top:
        switch (_topId) {
          case _TopId.back:
            _exit();
          case _TopId.switchSource:
            widget.onSwitchSource?.call();
          case _TopId.related:
            widget.onRelated?.call();
          case _TopId.reviews:
            widget.onReviews?.call();
          case _TopId.other:
            widget.onOtherFollows?.call();
          case _TopId.reserve:
            widget.onReserve?.call();
          case _TopId.refresh:
            widget.onRefresh?.call();
        }
      case _Zone.left:
        switch (_leftId) {
          case _LeftId.follow:
            _toggleFollow();
          case _LeftId.update:
            unawaited(
              widget.store
                  .markUpdatesReadBatch(_updateInfo.ids)
                  .catchError((Object _) {}),
            );
          case _LeftId.description:
            widget.onDescription();
        }
      case _Zone.bottom:
        if (_bottomId == _BottomId.download) {
          widget.onDownload?.call();
        } else {
          final onResume = widget.onResume;
          if (onResume != null) {
            onResume();
          } else if (_focusStatus()) {
            // 未 ready 时播放钮不是死钮：有重试钮就把焦点交过去，
            // 无重试（下架）停在底栏可见焦点环。
            setState(() => _zone = _Zone.status);
          }
        }
      case _Zone.seasons:
        if (_seasoned) widget.onSeason(_details.seasons[_seasonIndex]);
      case _Zone.lines:
        if (_lined) widget.onLine(_details.playLines[_lineIndex].id);
      case _Zone.order:
        EpisodeOrder.toggle();
        // 展示顺序翻转后区间/网格位置互换，横排滚回可见区；
        // 点按路径经 _move 已 reveal，遥控 OK 原先漏了。
        _reveal();
      case _Zone.ranges:
        _move(() => _enter(_Zone.grid));
      case _Zone.grid:
        if (_episodes.isEmpty) return;
        _enterGridIfStale();
        widget.onEpisode(_cell!);
      case _Zone.status:
        break; // 重试钮自带激活，不经主体
    }
  }

  /// 顶栏返回钮 OK：与系统返回键同口径，一次直接退出。
  void _exit() {
    unawaited(Navigator.of(context).maybePop());
  }

  void _tapTop(_TopId id) {
    _navigated = true;
    _move(() {
      _zone = _Zone.top;
      _topId = id;
    });
    _activate();
  }

  void _tapLeft(_LeftId id) {
    _navigated = true;
    _move(() {
      _zone = _Zone.left;
      _leftId = id;
    });
    _activate();
  }

  void _tapBottom(_BottomId id) {
    _navigated = true;
    _move(() => _enterBottom(id));
    _activate();
  }

  void _tapRight(_Zone zone, int index) {
    _navigated = true;
    _move(() {
      _enter(zone);
      switch (zone) {
        case _Zone.seasons:
          _season = index;
        case _Zone.lines:
          _line = index;
        case _Zone.ranges:
          _range = index;
          _top = 0;
          _syncCellToRange();
        case _Zone.grid:
          _cell = index;
          _keep(index);
        default:
          break;
      }
    });
    _activate();
  }

  /// 区间 ‹ › 点按只切区间不进网格（遥控左右键同义）。
  void _tapRangeStep(int delta) {
    _navigated = true;
    _move(() {
      _enter(_Zone.ranges);
      final range = (_range + (_reversed ? -delta : delta)).clamp(
        0,
        _rangeCount - 1,
      );
      if (range != _range) {
        _range = range;
        _top = 0;
        _syncCellToRange();
      }
    });
  }

  void _toggleFollow() => unawaited(
    widget.store.toggleFavorite(_details.drama).catchError((Object failure) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$failure')));
      }
    }),
  );

  /// 横排（季卡/线路）焦点 reveal：最小滚动、不居中、首末钳制。
  /// 纵向换区或行内小步移动时已可见的横排不动，不整排跳居中；
  /// 屏外目标先滚再落焦（游标先行，滚动动画跟随）。
  void _reveal() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!mounted) return;
    for (final key in [
      if (_seasoned) _key(_seasonKeys, _seasonIndex),
      if (_lined) _key(_lineKeys, _lineIndex),
    ]) {
      revealChipMinimally(
        key.currentContext,
        margin: 16,
        duration: _motionDuration,
      );
    }
  });

  GlobalKey _key(List<GlobalKey> keys, int index) {
    while (keys.length <= index) {
      keys.add(GlobalKey());
    }
    return keys[index];
  }

  // 焦点白边键盘显、鼠标隐（PC 双模）；真 TV 遥控恒
  // traditional 模式，不受影响。
  bool _zoneFocused(_Zone zone) =>
      _focus.hasPrimaryFocus && _zone == zone && focusVisible(true);

  @override
  Widget build(BuildContext context) {
    _locate();
    if (_orderSeen != _reversed) {
      _orderSeen = _reversed;
      // 顺序翻转后焦点集的展示行变了，把它滚回可见行内。
      final focus = _cell ?? _details.currentIndex;
      if (focus != null && focus >= _start && focus < _end) _keep(focus);
    }
    _reconcileIds();
    _ensureCellValid();
    return PopScope(
      // 返回一次直接退页（豆包 P1-1 定版）：不先挪焦点回
      // 播放钮。简介/剧评/相关等弹窗是独立路由，返回先关
      // 弹窗路由、不会到这里；未 ready/下架同样一次退。
      canPop: true,
      onPopInvokedWithResult: (didPop, _) {},
      child: Actions(
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              _activate();
              return null;
            },
          ),
        },
        // 显式段：详情虚拟游标管方向键，几何回退不穿透。
        child: ExplicitFocusScope(
          child: Focus(
            focusNode: _focus,
            onFocusChange: (focused) {
              if (!focused) _stopRepeat();
              setState(() {});
            },
            onKeyEvent: (_, event) => _onKey(event),
            child: ColoredBox(
              color: _background,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final size = Size(
                    constraints.hasBoundedWidth
                        ? constraints.maxWidth
                        : MediaQuery.sizeOf(context).width,
                    constraints.hasBoundedHeight
                        ? constraints.maxHeight
                        : MediaQuery.sizeOf(context).height,
                  );
                  final metrics = _metricsOf(size);
                  final bodyHeight =
                      size.height -
                      metrics.topInset -
                      metrics.topBar -
                      metrics.gapTop -
                      metrics.gapBottom -
                      metrics.bottomBar -
                      metrics.bottomInset;
                  final rightWidth =
                      size.width -
                      metrics.inset * 2 -
                      metrics.leftWidth -
                      41; // 左栏右垫 20 + 竖线 1 + 右栏左垫 20
                  _syncGridMetrics(
                    tvDetailColumns(rightWidth),
                    tvDetailVisibleRows(
                      _gridHeight(bodyHeight, metrics.compact),
                      metrics.cellHeight,
                    ),
                    metrics.cellHeight,
                  );
                  return Stack(
                    children: [
                      ..._backdrop(size, metrics.leftWidth),
                      Positioned.fill(
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(
                            metrics.inset,
                            metrics.topInset,
                            metrics.inset,
                            metrics.bottomInset,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              SizedBox(
                                height: metrics.topBar,
                                child: _topBar(metrics),
                              ),
                              SizedBox(height: metrics.gapTop),
                              Expanded(
                                child: Row(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    SizedBox(
                                      width: metrics.leftWidth,
                                      child: Padding(
                                        padding: const EdgeInsets.only(
                                          right: 20,
                                        ),
                                        child: _leftColumn(bodyHeight, metrics),
                                      ),
                                    ),
                                    const DecoratedBox(
                                      decoration: BoxDecoration(
                                        gradient: LinearGradient(
                                          begin: Alignment.topCenter,
                                          end: Alignment.bottomCenter,
                                          colors: [
                                            Colors.transparent,
                                            V3.glassCardBorder,
                                            Colors.transparent,
                                          ],
                                          stops: [0, .5, 1],
                                        ),
                                      ),
                                      child: SizedBox(width: 1),
                                    ),
                                    Expanded(
                                      child: Padding(
                                        padding: const EdgeInsets.only(
                                          left: 20,
                                        ),
                                        child: _rightColumn(metrics),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              SizedBox(height: metrics.gapBottom),
                              SizedBox(
                                height: metrics.bottomBar,
                                child: _bottomBar(metrics),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 列数/可见行数随右栏尺寸变化时更新，并把当前集保持在可见窗内。
  void _syncGridMetrics(int columns, int visibleRows, double cellHeight) {
    if (columns == _columns &&
        visibleRows == _visibleRows &&
        cellHeight == _cellHeight) {
      return;
    }
    _columns = columns;
    _visibleRows = visibleRows;
    _cellHeight = cellHeight;
    final focus = _cell ?? _details.currentIndex;
    if (focus != null && focus >= _start && focus < _end) {
      _keep(focus);
    } else {
      _top = _top.clamp(0, _maxTop);
    }
  }

  double _seasonPanelHeight(bool compact) => compact ? 110.0 : 130.0;
  double _titleRowHeight(bool compact) => compact ? 32.0 : 36.0;
  double _rangeRowHeight(bool compact) => compact ? 38.0 : 44.0;
  double _blockGap(bool compact) => compact ? 6.0 : 8.0;

  /// 右栏网格可用高：与 _rightColumn 的块高/间距一一对应。
  double _gridHeight(double bodyHeight, bool compact) {
    final gap = _blockGap(compact);
    var used = _titleRowHeight(compact) + gap;
    if (_seasoned) used += _seasonPanelHeight(compact) + gap;
    if (_episodes.isNotEmpty && _lined) used += V3.chipRowHeightTv + gap;
    if (_episodes.isNotEmpty && _ranged) used += _rangeRowHeight(compact) + gap;
    return math.max(0, bodyHeight - used);
  }

  List<Widget> _backdrop(Size size, double leftWidth) {
    // 虚化海报铺左上氛围，渐变向右/向下压暗保证右栏格子与
    // 底栏可读；tvDetailBlur 仍直传 PosterGlow，肉眼有效。
    final divider = ((leftWidth + 80) / size.width).clamp(0.0, 1.0);
    final (sideStops, sideColors) = _eased(_background, [
      (0, .30),
      (divider, .46),
      (math.min(1, divider + .25), .86),
      (1, .93),
    ]);
    return [
      Positioned(
        left: -80,
        top: -80,
        width: leftWidth + 360,
        height: 540,
        child: PosterGlow(
          drama: _details.drama,
          background: _background,
          blur: widget.store.tvDetailBlur,
        ),
      ),
      Positioned.fill(
        child: IgnorePointer(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(stops: sideStops, colors: sideColors),
            ),
          ),
        ),
      ),
      Positioned.fill(
        child: IgnorePointer(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                stops: const [0, .55, 1],
                colors: [
                  _background.withValues(alpha: 0),
                  _background.withValues(alpha: 0),
                  _background.withValues(alpha: .5),
                ],
              ),
            ),
          ),
        ),
      ),
    ];
  }

  /// 顶栏：左返回圆钮+剧名，右功能钮（换源/相关/剧评/其他追剧，
  /// 无数据隐藏）。功能钮带文字标签，六键落点一目了然。
  Widget _topBar(_Metrics metrics) {
    final focused = _zoneFocused(_Zone.top);
    final funcs = <(_TopId, IconData, String)>[
      if (widget.onSwitchSource != null)
        (_TopId.switchSource, Icons.swap_horiz_rounded, tr('换源播放')),
      if (widget.onRelated != null)
        (_TopId.related, Icons.grid_view_rounded, tr('相关作品')),
      if (widget.onReviews != null)
        (_TopId.reviews, Icons.mode_comment_outlined, tr('剧评')),
      if (widget.onOtherFollows != null)
        (_TopId.other, Icons.group_add_outlined, tr('为其他用户追剧')),
      if (widget.onReserve != null)
        (
          _TopId.reserve,
          Icons.calendar_month_rounded,
          widget.reserveLabel ?? tr('预约下一季'),
        ),
      if (widget.onRefresh != null)
        (_TopId.refresh, Icons.refresh_rounded, tr('更新剧集信息')),
    ];
    final circle = metrics.compact ? 42.0 : 48.0;
    return Row(
      spacing: 12,
      children: [
        Semantics(
          button: true,
          label: tr('返回'),
          child: _Surface(
            focused: focused && _topId == _TopId.back,
            scale: 1.08,
            color: V3.glassCard,
            idleBorder: V3.glassCardBorder,
            radius: circle / 2,
            height: circle,
            width: circle,
            onTap: () => _tapTop(_TopId.back),
            child: const Icon(
              Icons.chevron_left_rounded,
              size: 28,
              color: Colors.white,
            ),
          ),
        ),
        Expanded(
          child: Text(
            _details.drama.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: _text(
              metrics.compact ? 24 : 29,
              metrics.compact ? 30 : 36,
              Colors.white,
              FontWeight.w800,
            ).copyWith(letterSpacing: 0.6),
          ),
        ),
        for (final (id, icon, label) in funcs)
          _Surface(
            focused: focused && _topId == id,
            scale: 1.06,
            color: V3.glassCard,
            idleBorder: V3.glassCardBorder,
            radius: 999,
            height: metrics.compact ? 38 : 44,
            padding: 16,
            onTap: () => _tapTop(id),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 7,
              children: [
                Icon(icon, size: 18, color: Colors.white),
                Text(
                  label,
                  maxLines: 1,
                  style: _text(
                    metrics.compact ? 13 : 15,
                    20,
                    Colors.white,
                    FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  /// 底栏：左下载钮（下载选集，无能力隐藏）+整宽红色立即播放。
  Widget _bottomBar(_Metrics metrics) {
    final focused = _zoneFocused(_Zone.bottom);
    final watch = _details.watch;
    final episode = _episodes.isEmpty
        ? null
        : _episodes[_details.resumeIndex].number;
    final playLabel = episode != null && watch != null
        ? tr('继续播放 第 {0} 集', [episode])
        : tr('立即播放');
    final ready = widget.onResume != null;
    return Row(
      spacing: 14,
      children: [
        if (widget.onDownload != null)
          Semantics(
            button: true,
            label: tr('下载选集'),
            child: _Surface(
              focused: focused && _bottomId == _BottomId.download,
              scale: 1.06,
              color: V3.glassCard,
              idleBorder: V3.glassCardBorder,
              radius: 18,
              height: metrics.bottomBar,
              width: metrics.bottomBar,
              onTap: () => _tapBottom(_BottomId.download),
              child: const Icon(
                Icons.download_rounded,
                size: 27,
                color: Colors.white,
              ),
            ),
          ),
        Expanded(
          child: _Surface(
            focused: focused && _bottomId == _BottomId.play,
            scale: 1.015,
            expand: true,
            color: ready ? _red : _red.withValues(alpha: .45),
            radius: metrics.bottomBar / 2,
            height: metrics.bottomBar,
            onTap: () => _tapBottom(_BottomId.play),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 9,
              children: [
                const Icon(
                  Icons.play_arrow_rounded,
                  size: 27,
                  color: Colors.white,
                ),
                Flexible(
                  child: Text(
                    playLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _text(
                      metrics.compact ? 18 : 20,
                      26,
                      Colors.white,
                      FontWeight.w800,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// 左栏：海报+剧名/徽标/标签/播放量/追剧钮（+更新已读），
  /// 其下简介卡占满剩余高，OK 展开弹窗。矮屏逐级藏标签/播放量
  /// 保操作钮与简介卡落点，不溢出。
  Widget _leftColumn(double bodyHeight, _Metrics metrics) {
    final drama = _details.drama;
    final posterWidth = (metrics.leftWidth * 0.34).clamp(100.0, 170.0);
    final posterHeight = posterWidth * 1.42;
    final count = _episodes.isNotEmpty
        ? _episodes.length
        : drama.displayEpisodes;
    final tags = <String>[
      if (drama.category.isNotEmpty) drama.category,
      ...drama.displayTags.where((tag) => tag != drama.category),
    ];
    final showTags = bodyHeight >= 360 && tags.isNotEmpty;
    final showViews = bodyHeight >= 320;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 16,
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(V3.radiusPoster),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x73000000),
                    blurRadius: 30,
                    offset: Offset(0, 10),
                  ),
                ],
              ),
              child: SizedBox(
                width: posterWidth,
                height: posterHeight,
                child: DramaCover(
                  drama: drama,
                  radius: V3.radiusPoster,
                  details: false,
                ),
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 8,
                children: [
                  Text(
                    drama.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: _text(
                      metrics.compact ? 23 : 27,
                      metrics.compact ? 29 : 34,
                      Colors.white,
                      FontWeight.w800,
                    ).copyWith(letterSpacing: 0.4),
                  ),
                  TranslatedText(
                    drama.title,
                    maxLines: 1,
                    style: _text(14, 19, V3.textSecondary),
                  ),
                  _badgeRow(count, metrics),
                  if (showTags) _tagWrap(tags, metrics),
                  if (showViews) _viewsRow(metrics),
                  _followButton(metrics),
                  if (_updateInfo.hasUpdates) _updateButton(metrics),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        Expanded(
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: double.infinity,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 340),
                child: _descriptionCard(metrics),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 徽标行：免费/VIP（红描边）+ 共X集 + 评分，无数据不造。
  Widget _badgeRow(int count, _Metrics metrics) {
    final drama = _details.drama;
    // vipStatus 未知（null）且无 badge 时不显「免费」：
    // 未知不造数据，与手机详情「VIP 状态待补齐」同口径。
    final freeLabel = drama.badge.isNotEmpty
        ? drama.badge
        : drama.vipStatus == null
        ? null
        : drama.vip
        ? tr('VIP 内容')
        : tr('免费');
    Widget pill(String label, {bool red = false, IconData? icon}) =>
        DecoratedBox(
          decoration: BoxDecoration(
            color: red ? _red.withValues(alpha: .14) : V3.glassCard,
            border: Border.all(
              color: red ? _red.withValues(alpha: .65) : V3.glassCardBorder,
            ),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 4,
              children: [
                if (icon != null) Icon(icon, size: 14, color: _scoreColor),
                Text(
                  label,
                  maxLines: 1,
                  style: _text(
                    13,
                    18,
                    red ? const Color(0xFFFF6B74) : Colors.white,
                    FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
        );
    return SizedBox(
      height: 28,
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        clipBehavior: Clip.hardEdge,
        children: [
          if (freeLabel != null) pill(freeLabel, red: true),
          if (count > 0) pill(tr('共{0}集', [count])),
          if (drama.score.isNotEmpty)
            pill(drama.score, icon: Icons.star_rounded),
        ],
      ),
    );
  }

  Widget _tagWrap(List<String> tags, _Metrics metrics) => SizedBox(
    height: metrics.compact ? 30 : 62,
    child: Wrap(
      spacing: 7,
      runSpacing: 6,
      clipBehavior: Clip.hardEdge,
      children: [
        for (final tag in tags.take(10))
          DecoratedBox(
            decoration: BoxDecoration(
              color: V3.glassCard,
              borderRadius: BorderRadius.circular(7),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
              child: TranslatedText(
                tag,
                builder: (translation) => Text(
                  '$tag · $translation',
                  maxLines: 1,
                  style: _text(13, 18, V3.textSecondary),
                ),
                placeholder: Text(
                  tag,
                  maxLines: 1,
                  style: _text(13, 18, V3.textSecondary),
                ),
              ),
            ),
          ),
      ],
    ),
  );

  /// 播放量（真实 views）+ 片源名；无播放量只显片源，不造数。
  Widget _viewsRow(_Metrics metrics) {
    final drama = _details.drama;
    Widget pill(String label) => DecoratedBox(
      decoration: BoxDecoration(
        color: V3.glassCard,
        borderRadius: BorderRadius.circular(7),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: _text(13, 18, V3.textSecondary, FontWeight.w600),
        ),
      ),
    );
    return Wrap(
      spacing: 7,
      runSpacing: 6,
      children: [
        if (drama.views.isNotEmpty && drama.views != '0')
          pill(tr('播放 {0}', [_formatViews(drama.views)])),
        pill(SourceSite.byId(drama.source).name),
      ],
    );
  }

  Widget _followButton(_Metrics metrics) {
    final followed = widget.store.isFavorite(_details.drama.id);
    final focused = _zoneFocused(_Zone.left) && _leftId == _LeftId.follow;
    return Align(
      alignment: Alignment.centerLeft,
      child: _Surface(
        focused: focused,
        scale: 1.06,
        color: followed ? _red.withValues(alpha: .2) : V3.glassCard,
        idleBorder: followed ? _red.withValues(alpha: .6) : V3.glassCardBorder,
        radius: 999,
        height: metrics.compact ? 38 : 42,
        padding: 18,
        onTap: () => _tapLeft(_LeftId.follow),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 7,
          children: [
            Icon(
              followed ? Icons.check_rounded : Icons.bookmark_add_outlined,
              size: 18,
              color: followed ? const Color(0xFFFF6B74) : Colors.white,
            ),
            Text(
              followed ? tr('已追剧') : tr('追剧'),
              style: _text(15, 20, Colors.white, FontWeight.w700),
            ),
          ],
        ),
      ),
    );
  }

  Widget _updateButton(_Metrics metrics) {
    final focused = _zoneFocused(_Zone.left) && _leftId == _LeftId.update;
    return Align(
      alignment: Alignment.centerLeft,
      child: _Surface(
        focused: focused,
        scale: 1.05,
        color: V3.glassCard,
        idleBorder: V3.glassCardBorder,
        radius: 999,
        height: metrics.compact ? 38 : 42,
        padding: 16,
        onTap: () => _tapLeft(_LeftId.update),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 7,
          children: [
            const Icon(Icons.done_all_rounded, size: 17, color: Colors.white),
            Flexible(
              child: Text(
                _updateInfo.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _text(14, 19, Colors.white, FontWeight.w600),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 简介卡：截断简介+右下「展开简介」，整卡是左栏焦点项，
  /// OK 走 onDescription 弹窗（关闭还焦本卡，游标不动）。
  /// 无简介时不占焦点，左栏下方留白不造假卡。
  Widget _descriptionCard(_Metrics metrics) {
    final description = _details.drama.description;
    if (description.isEmpty) return const SizedBox.shrink();
    final focused = _zoneFocused(_Zone.left) && _leftId == _LeftId.description;
    return GestureDetector(
      onTap: () => _tapLeft(_LeftId.description),
      child: AnimatedScale(
        scale: focused ? 1.015 : 1,
        duration: const Duration(milliseconds: 80),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: const Color(0x59000000),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: focused ? _accent : V3.glassCardBorder,
              width: focused ? 2 : 1,
            ),
            boxShadow: focused ? _focusShadow : null,
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final pad = constraints.maxHeight < 90 ? 10.0 : 16.0;
              final style = _text(15, 23, V3.textSecondary);
              // 底部「展开简介」行占 22，余下算简介行数。
              final lines = ((constraints.maxHeight - pad * 2 - 24) / 23)
                  .floor()
                  .clamp(0, 14);
              return Padding(
                padding: EdgeInsets.all(pad),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: lines <= 0
                          ? const SizedBox.shrink()
                          : Align(
                              alignment: Alignment.topLeft,
                              child: ValueListenableBuilder(
                                valueListenable: contentTranslation.active,
                                builder: (_, translating, _) => TranslatedText(
                                  description,
                                  builder: (translation) => lines >= 2
                                      ? Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text(
                                              description,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: style,
                                            ),
                                            Text(
                                              translation,
                                              maxLines: lines - 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: style,
                                            ),
                                          ],
                                        )
                                      : Text(
                                          description,
                                          maxLines: lines,
                                          overflow: TextOverflow.ellipsis,
                                          style: style,
                                        ),
                                  placeholder: Text(
                                    description,
                                    maxLines: lines,
                                    overflow: TextOverflow.ellipsis,
                                    style: style,
                                  ),
                                ),
                              ),
                            ),
                    ),
                    Align(
                      alignment: Alignment.centerRight,
                      child: Text(
                        tr('展开简介'),
                        style: _text(
                          14,
                          19,
                          const Color(0xFFFF4D57),
                          FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _rightColumn(_Metrics metrics) {
    final gap = _blockGap(metrics.compact);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_seasoned) ...[
          SizedBox(
            height: _seasonPanelHeight(metrics.compact),
            child: _seasonPanel(metrics),
          ),
          SizedBox(height: gap),
        ],
        SizedBox(
          height: _titleRowHeight(metrics.compact),
          child: _episodesHeader(metrics),
        ),
        SizedBox(height: gap),
        if (_episodes.isEmpty)
          Expanded(child: _status())
        else ...[
          if (_lined) ...[_lineTabs(), SizedBox(height: gap)],
          if (_ranged) ...[
            SizedBox(
              height: _rangeRowHeight(metrics.compact),
              child: _rangeRow(metrics),
            ),
            SizedBox(height: gap),
          ],
          Expanded(child: _grid()),
        ],
      ],
    );
  }

  /// 空集 status 占右栏网格位，左栏/顶栏/底栏照常可用；
  /// 重试钮左→左栏、上→季卡/顶栏、下→底栏播放，右停。
  Widget _status() => Theme(
    data: Theme.of(context).copyWith(
      colorScheme: ColorScheme.fromSeed(
        seedColor: Theme.of(context).colorScheme.primary,
        brightness: Brightness.dark,
      ),
    ),
    child: Focus(
      focusNode: _statusFocus,
      onKeyEvent: (_, event) {
        if (event is! KeyDownEvent) return KeyEventResult.ignored;
        _navigated = true;
        switch (event.logicalKey) {
          case LogicalKeyboardKey.arrowLeft:
            _move(_enterLeft);
          case LogicalKeyboardKey.arrowUp:
            if (_seasoned) {
              _move(() => _enter(_Zone.seasons));
            } else {
              _move(() {
                _zone = _Zone.top;
                _topId = _firstFuncOrBack;
              });
            }
          case LogicalKeyboardKey.arrowDown:
            _move(() => _enterBottom(_BottomId.play));
          default:
            return KeyEventResult.ignored;
        }
        return KeyEventResult.handled;
      },
      // 空集且游标记忆在右栏/status 时给 status 区可见落点环，
      // 不丢记忆也不出现无环状态；焦点真在重试钮上时重试钮
      // 自带环，这里不叠。
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          border:
              _focus.hasPrimaryFocus &&
                  !_statusFocus.hasFocus &&
                  (_zone == _Zone.status ||
                      (_episodes.isEmpty &&
                          _zone != _Zone.top &&
                          _zone != _Zone.left &&
                          _zone != _Zone.bottom))
              ? Border.all(color: Colors.white, width: 2)
              : null,
        ),
        child: widget.status,
      ),
    ),
  );

  /// 系列多季面板（查全季本体）：标题行+季卡横排，当前季红底
  /// 标「当前/正在浏览」，其余季卡显季名+剧名，OK 换季。
  /// 季卡屏外先滚再落焦（_reveal 最小滚动）。
  Widget _seasonPanel(_Metrics metrics) {
    final focusedRow = _zoneFocused(_Zone.seasons);
    final cardHeight = metrics.compact ? 54.0 : 66.0;
    final cardWidth = metrics.compact ? 150.0 : 172.0;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: const Color(0x59000000),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: V3.glassCardBorder),
      ),
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          16,
          metrics.compact ? 10 : 13,
          16,
          metrics.compact ? 10 : 13,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              spacing: 9,
              children: [
                const Icon(Icons.diamond_rounded, size: 17, color: _red),
                Text(
                  tr('系列多季'),
                  style: _text(18, 24, Colors.white, FontWeight.w800),
                ),
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: _red.withValues(alpha: .22),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 2,
                    ),
                    child: Text(
                      tr('共{0}季', [_details.seasons.length]),
                      style: _text(
                        12,
                        16,
                        const Color(0xFFFF6B74),
                        FontWeight.w700,
                      ),
                    ),
                  ),
                ),
                const Spacer(),
                Text(tr('快速切季'), style: _text(13, 18, V3.textTertiary)),
              ],
            ),
            SizedBox(height: metrics.compact ? 8 : 10),
            Expanded(
              child: ClipRect(
                clipper: const _BleedClip(),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  clipBehavior: Clip.none,
                  padding: const EdgeInsets.only(right: 12),
                  child: Row(
                    spacing: 12,
                    children: [
                      for (final (index, season) in _details.seasons.indexed)
                        Builder(
                          key: _key(_seasonKeys, index),
                          builder: (context) {
                            final current =
                                season.drama.id == _details.drama.id;
                            final focused = focusedRow && _seasonIndex == index;
                            final subtitle = current
                                ? tr('正在浏览')
                                : season.upcoming
                                ? (season.onlineLabel ?? season.drama.title)
                                : season.drama.title;
                            return _Surface(
                              focused: focused,
                              scale: 1.04,
                              color: current ? _red : V3.glassCard,
                              idleBorder: current ? null : V3.glassCardBorder,
                              radius: 16,
                              height: cardHeight,
                              width: cardWidth,
                              padding: 15,
                              alignLeft: true,
                              onTap: () => _tapRight(_Zone.seasons, index),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                spacing: 3,
                                children: [
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    spacing: 7,
                                    children: [
                                      Text(
                                        season.label,
                                        style: _text(
                                          17,
                                          22,
                                          Colors.white,
                                          FontWeight.w800,
                                        ),
                                      ),
                                      if (current)
                                        DecoratedBox(
                                          decoration: BoxDecoration(
                                            color: Colors.white.withValues(
                                              alpha: .28,
                                            ),
                                            borderRadius: BorderRadius.circular(
                                              6,
                                            ),
                                          ),
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6,
                                              vertical: 1,
                                            ),
                                            child: Text(
                                              tr('当前'),
                                              style: _text(
                                                11,
                                                15,
                                                Colors.white,
                                                FontWeight.w700,
                                              ),
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                  Text(
                                    subtitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: _text(
                                      13,
                                      17,
                                      current
                                          ? Colors.white.withValues(alpha: .88)
                                          : V3.textTertiary,
                                    ),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 选集标题行：选集·共X集 + 可见窗提示 + 排序钮（右端）。
  Widget _episodesHeader(_Metrics metrics) {
    final count = _episodes.isNotEmpty
        ? _episodes.length
        : _details.drama.displayEpisodes;
    final showWindow =
        _episodes.isNotEmpty && _episodes.length > _columns * _visibleRows;
    final first = showWindow ? _episodes[_indexAt(_top * _columns)] : null;
    final last = showWindow
        ? _episodes[_indexAt(
            math.min((_top + _visibleRows) * _columns, _end - _start) - 1,
          )]
        : null;
    return Row(
      spacing: 12,
      children: [
        Text(
          count > 0
              ? '${tr('选集')} · ${episodeCountLabel(count, ongoing: _details.drama.releaseStatus == 'ongoing')}'
              : tr('选集'),
          style: _text(
            metrics.compact ? 21 : 24,
            30,
            Colors.white,
            FontWeight.w800,
          ),
        ),
        const Spacer(),
        if (first != null && last != null)
          Text(
            '${first.number}-${last.number}',
            style: _text(13, 18, V3.textTertiary),
          ),
        if (_episodes.length > 1)
          EpisodeOrderToggle(
            dark: true,
            focused: _zoneFocused(_Zone.order),
            focusable: false,
            onTap: () => _tapRight(_Zone.order, 0),
          ),
      ],
    );
  }

  Widget _tabStrip({
    required double height,
    required double spacing,
    required List<Widget> children,
  }) => ClipRect(
    clipper: const _BleedClip(),
    child: SizedBox(
      height: height,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        clipBehavior: Clip.none,
        padding: const EdgeInsets.only(right: 12),
        child: Row(spacing: spacing, children: children),
      ),
    ),
  );

  /// 线路行：多线路才出现，选中红底，OK 切线保留区记忆。
  Widget _lineTabs() {
    final focusedRow = _zoneFocused(_Zone.lines);
    return _tabStrip(
      height: V3.chipRowHeightTv,
      spacing: V3.chipGapTv,
      children: [
        Padding(
          padding: const EdgeInsets.only(right: 4),
          child: Text(tr('线路'), style: _text(14, 34, V3.textTertiary)),
        ),
        for (final (index, line) in _details.playLines.indexed)
          Builder(
            key: _key(_lineKeys, index),
            builder: (context) {
              final focused = focusedRow && _lineIndex == index;
              final selected = line.id == _details.lineId;
              return _Surface(
                focused: focused,
                scale: 1.06,
                color: selected ? _red : V3.glassCard,
                idleBorder: selected ? null : V3.glassCardBorder,
                radius: 999,
                height: V3.chipHeightTv,
                padding: V3.chipPaddingHTv,
                onTap: () => _tapRight(_Zone.lines, index),
                child: Text(
                  line.name,
                  style: _text(
                    V3.fontChipTv,
                    18,
                    selected
                        ? Colors.white
                        : Colors.white.withValues(alpha: .78),
                    FontWeight.w600,
                  ),
                ),
              );
            },
          ),
      ],
    );
  }

  /// 区间切换行（Haw ‹ 第 1–50 集 ›）：整行一个焦点项，
  /// 左右键切区间、OK 进网格；‹ › 点按只切区间，标签点按进网格。
  Widget _rangeRow(_Metrics metrics) {
    final focused = _zoneFocused(_Zone.ranges);
    final first = _episodes[_indexAt(0)].number;
    final last = _episodes[_indexAt(_end - _start - 1)].number;
    final position = _rangePosition;
    Widget arrow(IconData icon, bool active, int delta) => GestureDetector(
      onTap: () => _tapRangeStep(delta),
      child: SizedBox(
        width: 38,
        height: _rangeRowHeight(metrics.compact),
        child: Icon(
          icon,
          size: 24,
          color: Colors.white.withValues(alpha: active ? .92 : .28),
        ),
      ),
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: focused ? V3.glassCard : Colors.transparent,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: focused ? _accent : Colors.transparent,
          width: 2,
        ),
      ),
      child: Row(
        children: [
          arrow(Icons.chevron_left_rounded, position > 0, -1),
          GestureDetector(
            onTap: () => _tapRight(_Zone.ranges, _range),
            child: Text(
              tr('第 {0}–{1} 集', [first, last]),
              style: _text(
                metrics.compact ? 17 : 19,
                25,
                Colors.white,
                FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Text(
            '${position + 1}/$_rangeCount',
            style: _text(13, 18, V3.textTertiary),
          ),
          const Spacer(),
          arrow(Icons.chevron_right_rounded, position < _rangeCount - 1, 1),
        ],
      ),
    );
  }

  double _rowOpacity(double position) {
    if (position < 0) return (1 + position).clamp(0, 1);
    if (position <= _visibleRows - 1) return 1;
    if (position <= _visibleRows) {
      return 1 - .7 * (position - (_visibleRows - 1));
    }
    return (.3 * (_visibleRows + 1 - position)).clamp(0, 1);
  }

  /// 集数栅格：8 列逐格走，窗口随焦点滚动（长按动画缩短，
  /// 焦点格不跑出可见窗），当前集红底，点集直接播放。
  Widget _grid() {
    final current = _details.currentIndex;
    final focusedRow = _zoneFocused(_Zone.grid);
    // PC 滚轮滚集数窗口行（不抢键盘游标）；真 TV 无滚轮事件。
    return Listener(
      onPointerSignal: (event) {
        if (event is! PointerScrollEvent || event.scrollDelta.dy == 0) {
          return;
        }
        final next = (_top + (event.scrollDelta.dy > 0 ? 1 : -1)).clamp(
          0,
          _maxTop,
        );
        if (next != _top) setState(() => _top = next);
      },
      child: ClipRect(
        clipper: const _BleedClip(),
        child: TweenAnimationBuilder<double>(
          key: ValueKey((_details.drama.id, _range)),
          tween: Tween(end: _top.toDouble()),
          duration: _motionDuration,
          curve: Curves.easeOut,
          builder: (context, offset, _) => Stack(
            clipBehavior: Clip.none,
            children: [
              for (
                var row = math.max(0, offset.floor() - 1);
                row < math.min(_rows, offset.ceil() + _visibleRows + 2);
                row++
              )
                Positioned(
                  left: 0,
                  right: 0,
                  top: (row - offset) * (_cellHeight + _rowGap),
                  height: _cellHeight,
                  child: Opacity(
                    opacity: _rowOpacity(row - offset),
                    child: Row(
                      spacing: _columnGap,
                      children: [
                        for (var column = 0; column < _columns; column++)
                          Expanded(
                            child: switch (row * _columns + column) {
                              final offset when offset < _end - _start =>
                                _EpisodeTile(
                                  episode: _episodes[_indexAt(offset)],
                                  height: _cellHeight,
                                  focused:
                                      focusedRow && _cell == _indexAt(offset),
                                  current: _indexAt(offset) == current,
                                  watched:
                                      current != null &&
                                      _indexAt(offset) < current,
                                  onTap: () =>
                                      _tapRight(_Zone.grid, _indexAt(offset)),
                                ),
                              _ => const SizedBox.shrink(),
                            },
                          ),
                      ],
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

class _BleedClip extends CustomClipper<Rect> {
  const _BleedClip();

  @override
  Rect getClip(Size size) =>
      Rect.fromLTRB(-12, -8, size.width + 12, size.height + 8);

  @override
  bool shouldReclip(_BleedClip oldClipper) => false;
}

/// 焦点表面：白色细边（红底当前季/播放钮上白边同样可见），
/// 未聚焦细玻璃描边，聚焦轻微放大+投影。
class _Surface extends StatefulWidget {
  const _Surface({
    required this.focused,
    required this.scale,
    required this.color,
    required this.radius,
    required this.height,
    required this.onTap,
    required this.child,
    this.width,
    this.padding = 0,
    this.idleBorder,
    this.expand = false,
    this.alignLeft = false,
  });
  final bool focused;
  final double scale;
  final Color color;
  final Color? idleBorder;
  final double radius;
  final double height;
  final double? width;
  final double padding;
  final bool expand;
  final bool alignLeft;
  final VoidCallback onTap;
  final Widget child;

  @override
  State<_Surface> createState() => _SurfaceState();
}

class _SurfaceState extends State<_Surface> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final focused = widget.focused;
    // PC 双模：hover 提亮+手型光标，不抢键盘游标；
    // 白边只认键盘焦点（focused 已按高亮模式门控）。
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedScale(
          scale: focused ? widget.scale : 1,
          duration: const Duration(milliseconds: 80),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: _hovered && !focused
                  ? Color.alphaBlend(
                      Colors.white.withValues(alpha: 0.10),
                      widget.color,
                    )
                  : widget.color,
              borderRadius: BorderRadius.circular(widget.radius),
              border: focused
                  ? Border.all(color: _accent, width: 2)
                  : widget.idleBorder != null
                  ? Border.all(color: widget.idleBorder!, width: 1)
                  : null,
              boxShadow: focused ? _focusShadow : null,
            ),
            child: SizedBox(
              height: widget.height,
              width: widget.width,
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: widget.padding),
                child: widget.alignLeft
                    ? Align(
                        alignment: Alignment.centerLeft,
                        child: widget.child,
                      )
                    : Center(
                        widthFactor: widget.expand ? null : 1,
                        child: widget.child,
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _EpisodeTile extends StatelessWidget {
  const _EpisodeTile({
    required this.episode,
    required this.height,
    required this.focused,
    required this.current,
    required this.watched,
    required this.onTap,
  });
  final Episode episode;
  final double height;
  final bool focused;
  final bool current;
  final bool watched;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => _Surface(
    focused: focused,
    scale: 1.06,
    color: current ? _red : V3.glassCard,
    idleBorder: current ? null : V3.glassCardBorder,
    radius: 16,
    height: height,
    onTap: onTap,
    child: Stack(
      fit: StackFit.expand,
      children: [
        Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 4,
            children: [
              if (current)
                const Icon(
                  Icons.play_arrow_rounded,
                  size: 19,
                  color: Colors.white,
                ),
              Text(
                '${episode.number}',
                style: _text(
                  19,
                  24,
                  current
                      ? Colors.white
                      : watched
                      ? V3.textTertiary
                      : V3.textPrimary,
                  FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
        if (episode.vip)
          Positioned(
            top: 4,
            left: 7,
            child: Text(
              'VIP',
              style: _text(9, 12, _scoreColor, FontWeight.w800),
            ),
          ),
      ],
    ),
  );
}
