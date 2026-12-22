import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_language.dart';
import '../local_store.dart';
import '../ui/app_scope.dart';
import '../ui/detail/detail_page.dart';
import '../ui/shell/app_shell.dart';
import '../ui/v3/v3_tokens.dart';
import '../ui/widgets/cover_image.dart';
import '../ui/widgets/focus_ring.dart';
import '../ui/widgets/group_card.dart';
import '../ui/widgets/page_header.dart';
import 'watch_log.dart';
import 'watch_stats.dart';

/// 观看统计页（短剧之家复刻）：本周/本月/今年分段、大数字+同比胶囊、
/// 今天/日均/连续三小卡、趋势柱状图、追剧画像四宫格、蓝色偏爱条、
/// 常看榜、观看日历、活跃时段。数据全部来自本地历史与每日日志。
class WatchStatsPage extends StatefulWidget {
  const WatchStatsPage({super.key, required this.store});

  final LocalStore store;

  @override
  State<WatchStatsPage> createState() => _WatchStatsPageState();
}

enum _Period {
  week('本周', '上周'),
  month('本月', '上月'),
  year('今年', '去年');

  const _Period(this.label, this.prevLabel);
  final String label;
  final String prevLabel;
}

class _WatchStatsPageState extends State<WatchStatsPage> {
  _Period _period = _Period.week;
  int? _selectedBar;

  /// TV 显式焦点链节点：周期分段与趋势柱各一份。柱节点
  /// 按下标复用（切周期 7/31/12 柱共用同一批节点，身份
  /// 稳定不漂移）；手机/PC 不挂这些节点，触摸原样。
  final _segmentNodes = {
    for (final period in _Period.values) period: FocusNode(),
  };
  final _barNodes = <FocusNode>[];

  /// TV 当前落焦的柱下标（null = 焦点不在柱上）：长按
  /// 快选据此续走。301 BACK 直接退，柱上也一次退页，
  /// 不再先还焦分段两段返回。
  int? _focusedBar;

  /// 上次落焦的柱：画像段上键、分段下键都显式回这根，
  /// 不按几何落到同列的任意一根；没落过柱则回已选中的、
  /// 再没有回今天。切周期重置（柱数与含义都变了）。
  int? _lastBar;

  /// 画像段显式焦点节点：柱下键直达这里，段上键直达
  /// _lastBar 目标柱，上下都不走几何最近邻。
  final _portraitNode = FocusNode();

  /// 本月 31 柱长按左右快选（仿 television_detail 定时器）：
  /// 点按 ±1，按住 400ms 后每约 90ms 一 tick，步长
  /// 1→3→5 递增；仅柱数 >14 启用（本周 7/今年 12 柱
  /// 逐格走系统连发，不加速）。_barHeld 在撞边缘停表后
  /// 仍保留到 KeyUp，吞掉连发不让它冒泡去几何横跳。
  Timer? _barRepeat;
  LogicalKeyboardKey? _barHeld;
  int _barRepeatCount = 0;

  /// TV 上次落焦的周期分段：柱上键还焦到这里，而不是
  /// 几何最近邻乱落（分段与柱列宽不对齐）。
  _Period _focusedSegment = _Period.week;

  LocalStore get store => widget.store;

  @override
  void dispose() {
    _stopBarRepeat();
    _portraitNode.dispose();
    for (final node in _segmentNodes.values) {
      node.dispose();
    }
    for (final node in _barNodes) {
      node.dispose();
    }
    super.dispose();
  }

  FocusNode _barNode(int index) {
    while (_barNodes.length <= index) {
      _barNodes.add(FocusNode());
    }
    return _barNodes[index];
  }

  /// 当前周期里「今天/本月/本年」对应的柱下标：分段下键
  /// 进柱区先落这根（或已选中的那根），不按几何落到
  /// 与分段同列的任意一根。
  int _currentBarIndex() {
    final now = DateTime.now();
    return switch (_period) {
      _Period.week => now.weekday - 1,
      _Period.month => now.day - 1,
      _Period.year => now.month - 1,
    };
  }

  /// 当前周期柱总数（与 _bars 同口径，不建列表）。
  int _barTotal() {
    final now = DateTime.now();
    return switch (_period) {
      _Period.week => 7,
      _Period.month => DateTime(now.year, now.month + 1, 0).day,
      _Period.year => 12,
    };
  }

  /// 进柱区的显式目标：上次落焦的柱优先，其次已选中
  /// 的，最后今天；分段下键与画像段上键共用同一目标。
  int get _barTarget => (_lastBar ?? _selectedBar ?? _currentBarIndex()).clamp(
    0,
    _barTotal() - 1,
  );

  /// 落焦到某柱并记为上次落焦：乐观更新 _focusedBar，
  /// 失焦通知随后到达时下标已变、不会误清成 null。
  void _focusBar(int index) {
    _focusedBar = index;
    _lastBar = index;
    focusSync(_barNode(index));
  }

  void _stopBarRepeat() {
    _barRepeat?.cancel();
    _barRepeat = null;
    _barHeld = null;
    _barRepeatCount = 0;
  }

  /// 长按 tick：每约 90ms 一步，步长随 tick 数递增
  /// 1→3→5（各两 tick 后升档，31 柱约 1 秒横穿）。
  /// 每 tick 校验 mounted/未被遮盖/焦点仍在柱上/仍按住
  /// 同一键，任一不成立立即停表；撞边缘 clamp 后停表
  /// 但保留 _barHeld 到 KeyUp 吞连发。
  void _barAccelerate(LogicalKeyboardKey key, int direction, int total) {
    final current = _focusedBar;
    if (!mounted ||
        _barHeld != key ||
        pageRouteCovered(context) ||
        total <= 14 ||
        current == null ||
        !_barNode(current).hasPrimaryFocus) {
      _stopBarRepeat();
      return;
    }
    final step = _barRepeatCount < 2
        ? 1
        : _barRepeatCount < 4
        ? 3
        : 5;
    _barRepeatCount++;
    final target = (current + direction * step).clamp(0, total - 1);
    if (target == current) {
      _barRepeat = null;
      return;
    }
    _focusBar(target);
    if (target == 0 || target == total - 1) {
      _barRepeat = null;
      return;
    }
    _barRepeat = Timer(
      const Duration(milliseconds: 90),
      () => _barAccelerate(key, direction, total),
    );
  }

  @override
  Widget build(BuildContext context) {
    // TV 形态接页键逐格走（只在本页子树内）；手机/PC 不接。
    final television = AppScope.televisionOf(context);
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) =>
          television ? remotePageKey(context, event) : KeyEventResult.ignored,
      child: _page(context),
    );
  }

  /// TV 纯展示段（画像/日历/时段）可聚焦停靠：仿
  /// diary_view 的可聚焦滚动区，下键逐段落焦并滚入、能滚
  /// 到底看完注脚，不再卡在分段钮下不去。段内无可聚焦
  /// 子控件，左右键停住不横跳到分段/常看行；上下交页键。
  /// 手机/PC 不包，版式与触摸原样。
  Widget _displaySection(
    BuildContext context,
    String key,
    Widget child, {
    FocusNode? node,
    KeyEventResult Function(KeyEvent event)? onKeyEvent,
  }) {
    // 趋势段 TV 例外：段内柱子逐根可聚焦，段本身再停靠
    // 一格只会挡住下键进柱（段矩形罩住全部柱子，几何
    // 下键直接跳到下一段）。其余纯展示段照旧整段停靠。
    if (key == 'stats-trend' && AppScope.televisionOf(context)) {
      return KeyedSubtree(key: ValueKey(key), child: child);
    }
    // 四展示段各带 ValueKey：常看段（top）在画像与日历之间
    // 显隐时，无 key 的同类型 FocusRing 按位置错位复用，
    // 日历的焦点节点会被时段段接管、焦点漂移一整段；带
    // key 后段身份稳定，显隐只增删常看段本身。手机/PC
    // 不包焦点环，但 key 照带，形态切换也不错位。
    if (!AppScope.televisionOf(context)) {
      return KeyedSubtree(key: ValueKey(key), child: child);
    }
    return FocusRing(
      key: ValueKey(key),
      radius: V3.radiusCard,
      scale: 1,
      child: Focus(
        focusNode: node,
        onKeyEvent: (_, event) {
          // 段专属显式键（如画像上键回柱）先处理，没处理
          // 再走通用口径：左右停住、上下交页键。
          final result = onKeyEvent?.call(event);
          if (result != null && result != KeyEventResult.ignored) {
            return result;
          }
          return event is! KeyUpEvent &&
                  (event.logicalKey == LogicalKeyboardKey.arrowLeft ||
                      event.logicalKey == LogicalKeyboardKey.arrowRight)
              ? KeyEventResult.handled
              : KeyEventResult.ignored;
        },
        child: child,
      ),
    );
  }

  // 301 BACK 直接退：TV 焦点在趋势柱上也一次退页，
  // 不再先钻出柱区两段返回。
  Widget _page(BuildContext context) => Theme(
    data: glassOverlayTheme(context),
    child: Scaffold(
      // 顶栏与正文同限宽居中，标题/返回钮与卡片左缘对齐。
      appBar: PreferredSize(
        preferredSize: const Size.fromHeight(56),
        child: PageContentCap(child: GlassAppBar(title: tr('观看统计'))),
      ),
      body: ListenableBuilder(
        listenable: store,
        builder: (context, _) {
          final stats = WatchStats.of(
            history: store.historyAll,
            followingCount: store.favoritesAll.length,
          );
          final log = WatchLog(store.preferences, profileId: store.profile.id);
          return PageContentCap(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 32),
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 14,
                  children: [
                    _summary(context, log),
                    _displaySection(
                      context,
                      'stats-trend',
                      _trend(context, log),
                    ),
                    _displaySection(
                      context,
                      'stats-portrait',
                      _portrait(context, stats, log),
                      node: _portraitNode,
                      onKeyEvent: _portraitKey,
                    ),
                    if (stats.top.isNotEmpty) _top(context, stats),
                    _displaySection(
                      context,
                      'stats-calendar',
                      _calendar(context, log),
                    ),
                    _displaySection(
                      context,
                      'stats-hours',
                      _hours(context, stats),
                    ),
                    Text(
                      tr('总时长按观看进度估算；每日时长从本功能上线起真实记录，之前的日子不补算。统计只存本机。'),
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    ),
  );

  // ---- 周期口径：本周（周一至今）/ 本月（1 日至今）/ 今年（1 月 1 日至今）----
  ({DateTime start, DateTime prevStart, int elapsedDays}) _range() {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    return switch (_period) {
      _Period.week => (
        start: today.subtract(Duration(days: today.weekday - 1)),
        prevStart: today.subtract(Duration(days: today.weekday - 1 + 7)),
        elapsedDays: today.weekday,
      ),
      _Period.month => (
        start: DateTime(today.year, today.month),
        prevStart: DateTime(today.year, today.month - 1),
        elapsedDays: today.day,
      ),
      _Period.year => (
        start: DateTime(today.year),
        prevStart: DateTime(today.year - 1),
        elapsedDays: today.difference(DateTime(today.year)).inDays + 1,
      ),
    };
  }

  int _sumBetween(WatchLog log, DateTime start, int days) {
    final all = log.days;
    var total = 0;
    for (var i = 0; i < days; i++) {
      total += all[WatchLog.dayKey(start.add(Duration(days: i)))] ?? 0;
    }
    return total;
  }

  String _durShort(int seconds) {
    if (seconds <= 0) return tr('0分钟');
    if (seconds < 60) return tr('不到1分钟');
    final minutes = seconds ~/ 60;
    if (minutes < 60) return tr('{0}分钟', [minutes]);
    final hours = minutes ~/ 60;
    final rest = minutes % 60;
    return rest == 0 ? tr('{0}小时', [hours]) : tr('{0}小时{1}分钟', [hours, rest]);
  }

  (String, String) _bigNumber(int seconds) {
    if (seconds < 3600) {
      return seconds > 0 && seconds < 60
          ? (tr('不到1'), tr('分钟'))
          : ('${seconds ~/ 60}', tr('分钟'));
    }
    final hours = seconds ~/ 3600;
    final rest = (seconds % 3600) ~/ 60;
    return ('$hours', rest == 0 ? tr('小时') : tr('小时 {0} 分钟', [rest]));
  }

  Widget _summary(BuildContext context, WatchLog log) {
    final dark = glassDarkOf(context);
    final range = _range();
    final total = _sumBetween(log, range.start, range.elapsedDays);
    final prev = _sumBetween(log, range.prevStart, range.elapsedDays);
    final todaySeconds = log.secondsOn(DateTime.now());
    final daily = range.elapsedDays == 0 ? 0 : total ~/ range.elapsedDays;
    final (big, unit) = _bigNumber(total);
    final up = prev == 0 ? total > 0 : total >= prev;
    final compare = prev == 0
        ? (total > 0
              ? tr('{0}同期没有观看', [_period.prevLabel])
              : tr('{0}同期也没有观看', [_period.prevLabel]))
        : tr('较{0}同期 {1}{2}%', [
            _period.prevLabel,
            total >= prev ? '+' : '-',
            ((total - prev).abs() * 100 / prev).round(),
          ]);
    final compareColor = up ? const Color(0xFF4ADE80) : const Color(0xFFF87171);
    return GroupCard(
      padding: const EdgeInsets.all(14),
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _segmented(context),
            const SizedBox(height: 18),
            Row(
              spacing: 6,
              children: [
                Icon(
                  Icons.schedule_rounded,
                  size: 16,
                  color: dark ? V3.textTertiary : null,
                ),
                Text(
                  tr('{0}累计观看', [_period.label]),
                  style: TextStyle(
                    fontSize: 14,
                    color: dark ? V3.textTertiary : null,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              spacing: 6,
              children: [
                Text(
                  big,
                  style: const TextStyle(
                    fontSize: 44,
                    fontWeight: FontWeight.w800,
                    height: 1.1,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
                Text(
                  unit,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: dark ? V3.textTertiary : null,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerLeft,
              child: Container(
                height: 30,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                decoration: BoxDecoration(
                  color: compareColor.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: compareColor.withValues(alpha: 0.35),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 6,
                  children: [
                    Icon(
                      up
                          ? Icons.trending_up_rounded
                          : Icons.trending_down_rounded,
                      size: 16,
                      color: compareColor,
                    ),
                    Text(
                      compare,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: compareColor,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 14),
            Row(
              spacing: 10,
              children: [
                _miniCard(
                  context,
                  Icons.calendar_today_rounded,
                  const Color(0xFF0A84FF),
                  tr('今天'),
                  _durShort(todaySeconds),
                ),
                _miniCard(
                  context,
                  Icons.schedule_rounded,
                  const Color(0xFF30D158),
                  tr('日均'),
                  _durShort(daily),
                ),
                _miniCard(
                  context,
                  Icons.bolt_rounded,
                  const Color(0xFFFF9500),
                  tr('连续观看'),
                  tr('{0} 天', [log.streak()]),
                ),
              ],
            ),
          ],
        ),
      ],
    );
  }

  Widget _segmented(BuildContext context) {
    final dark = glassDarkOf(context);
    final television = AppScope.televisionOf(context);
    return Container(
      height: 36,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: dark
            ? Colors.white.withValues(alpha: 0.08)
            : Colors.black.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          for (final period in _Period.values)
            Expanded(
              child: FocusRing(
                radius: 13,
                child: _segmentKey(
                  context,
                  period,
                  Material(
                    color: period == _period
                        ? (dark
                              ? const Color(0xFF6E675F)
                              : const Color(0xFFD8D2CC))
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(13),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      // TV 首焦落当前周期分段，进页即有落点；
                      // 切周期后 autofocus 随选中走但节点不重挂，
                      // 不抢焦。手机/PC 不自动聚焦、不挂链节点。
                      autofocus: television && period == _period,
                      focusNode: television ? _segmentNodes[period] : null,
                      onTap: () {
                        _stopBarRepeat();
                        setState(() {
                          _period = period;
                          _selectedBar = null;
                          _lastBar = null;
                        });
                      },
                      child: Center(
                        child: Text(
                          tr(period.label),
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: period == _period
                                ? (dark ? Colors.white : Colors.black)
                                : (dark ? V3.textTertiary : null),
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
    );
  }

  /// TV 分段键位：下键显式进趋势柱区，落 _barTarget
  /// （上次落焦的柱 ?? 已选中的 ?? 今天），不按几何落
  /// 到与分段同列的任意一根；左右切段、上键仍交页键
  /// 几何。手机/PC 不包。
  Widget _segmentKey(BuildContext context, _Period period, Widget child) {
    if (!AppScope.televisionOf(context)) return child;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (focused) {
        if (focused) _focusedSegment = period;
      },
      onKeyEvent: (_, event) {
        if (event is KeyUpEvent ||
            event.logicalKey != LogicalKeyboardKey.arrowDown) {
          return KeyEventResult.ignored;
        }
        final target = _barTarget;
        if (focusNodeAttached(_barNode(target))) _focusBar(target);
        return KeyEventResult.handled;
      },
      child: child,
    );
  }

  /// TV 画像段键位：上键显式回 _barTarget 柱（与分段
  /// 下键同一目标），不按几何落到同列任意一根；下键
  /// 交页键去常看/日历段，左右由展示段通用口径停住。
  KeyEventResult _portraitKey(KeyEvent event) {
    if (event is KeyUpEvent || event.logicalKey != LogicalKeyboardKey.arrowUp) {
      return KeyEventResult.ignored;
    }
    final target = _barTarget;
    if (!focusNodeAttached(_barNode(target))) {
      return KeyEventResult.ignored;
    }
    _focusBar(target);
    return KeyEventResult.handled;
  }

  Widget _miniCard(
    BuildContext context,
    IconData icon,
    Color color,
    String label,
    String value,
  ) {
    final dark = glassDarkOf(context);
    return Expanded(
      child: Container(
        height: 64,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: dark
              ? Colors.white.withValues(alpha: 0.06)
              : Colors.black.withValues(alpha: 0.04),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: dark
                ? Colors.white.withValues(alpha: 0.10)
                : Colors.black.withValues(alpha: 0.06),
          ),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 4,
          children: [
            Row(
              spacing: 5,
              children: [
                Icon(icon, size: 15, color: color),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      color: dark ? V3.textTertiary : null,
                    ),
                  ),
                ),
              ],
            ),
            Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
            ),
          ],
        ),
      ),
    );
  }

  // ---- 趋势柱状图：本周 7 柱 / 本月逐日 / 今年 12 月，点柱看当天 ----
  List<({String label, String detail, int seconds, bool current})> _bars(
    WatchLog log,
  ) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    const weekLabels = ['一', '二', '三', '四', '五', '六', '日'];
    return switch (_period) {
      _Period.week => [
        for (var i = 0; i < 7; i++)
          (
            label: weekLabels[i],
            detail: tr('周{0} · {1}', [
              weekLabels[i],
              _durShort(
                log.secondsOn(
                  today
                      .subtract(Duration(days: today.weekday - 1))
                      .add(Duration(days: i)),
                ),
              ),
            ]),
            seconds: log.secondsOn(
              today
                  .subtract(Duration(days: today.weekday - 1))
                  .add(Duration(days: i)),
            ),
            current: i == today.weekday - 1,
          ),
      ],
      _Period.month => [
        for (
          var day = 1;
          day <= DateTime(today.year, today.month + 1, 0).day;
          day++
        )
          (
            label: day == 1 || day % 5 == 0 ? '$day' : '',
            detail: tr('{0}月{1}日 · {2}', [
              today.month,
              day,
              _durShort(log.secondsOn(DateTime(today.year, today.month, day))),
            ]),
            seconds: log.secondsOn(DateTime(today.year, today.month, day)),
            current: day == today.day,
          ),
      ],
      _Period.year => [
        for (var month = 1; month <= 12; month++)
          (
            label: tr('{0}月', [month]),
            detail: tr('{0}月 · {1}', [
              month,
              _durShort(
                _sumBetween(
                  log,
                  DateTime(today.year, month),
                  DateTime(today.year, month + 1, 0).day,
                ),
              ),
            ]),
            seconds: _sumBetween(
              log,
              DateTime(today.year, month),
              DateTime(today.year, month + 1, 0).day,
            ),
            current: month == today.month,
          ),
      ],
    };
  }

  Widget _trend(BuildContext context, WatchLog log) {
    final dark = glassDarkOf(context);
    final television = AppScope.televisionOf(context);
    final bars = _bars(log);
    final maxSeconds = bars.fold(0, (m, b) => b.seconds > m ? b.seconds : m);
    final selected = _selectedBar != null && _selectedBar! < bars.length
        ? bars[_selectedBar!]
        : null;

    Widget barColumn(
      int index,
      ({String label, String detail, int seconds, bool current}) bar,
    ) {
      // TV 已选中的柱提亮（与今天柱同档），移开焦点后仍
      // 看得出选的是哪天；手机/PC 视觉不变。
      final bright = bar.current || (television && _selectedBar == index);
      return Column(
        mainAxisAlignment: MainAxisAlignment.end,
        spacing: 6,
        children: [
          Text(
            bar.seconds > 0 && bar.seconds == maxSeconds
                ? tr('{0}分', [(bar.seconds / 60).ceil()])
                : '',
            style: TextStyle(
              fontSize: 11,
              color: dark ? V3.textTertiary : null,
            ),
          ),
          Container(
            width: switch (_period) {
              _Period.week => 34,
              _Period.month => 7,
              _Period.year => 18,
            },
            height: maxSeconds == 0 ? 4 : 4 + 118.0 * bar.seconds / maxSeconds,
            decoration: BoxDecoration(
              gradient: bright
                  ? const LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Colors.white, Color(0xFFB8B2AA)],
                    )
                  : const LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Color(0xFF9A938C), Color(0xFF5C564F)],
                    ),
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(6),
              ),
            ),
          ),
          SizedBox(
            height: 16,
            child: Text(
              bar.label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: bar.current ? FontWeight.w700 : FontWeight.w400,
                color: bar.current ? null : (dark ? V3.textTertiary : null),
              ),
            ),
          ),
        ],
      );
    }

    // TV 柱子逐根可聚焦：左右逐柱移动（两端停住不串
    // 侧栏/分段；柱数 >14 时长按左右快选加速）、上键
    // 还焦来时的周期分段、下键显式落画像段、OK（空格/
    // 回车/select 全局 ActivateIntent）选中看当天，焦点
    // 白色细边。手机/PC 保持原触摸 GestureDetector，
    // 不挂焦点节点。
    Widget barCell(
      int index,
      ({String label, String detail, int seconds, bool current}) bar,
    ) {
      if (!television) {
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => setState(() => _selectedBar = index),
          child: barColumn(index, bar),
        );
      }
      return FocusRing(
        radius: 8,
        scale: 1,
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onFocusChange: (focused) {
            if (!mounted) return;
            if (focused) {
              _lastBar = index;
              _focusedBar = index;
            } else if (_focusedBar == index) {
              _focusedBar = null;
            } else {
              // 柱间移动时 _focusedBar 已乐观更新到目标柱，
              // 旧柱失焦不误清、不触发重建调度。
              return;
            }
          },
          onKeyEvent: (_, event) {
            final key = event.logicalKey;
            // KeyUp 先处理：松手停长按（被遮盖/焦点已移
            // 走时也清，仿 television_detail）。
            if (event is KeyUpEvent) {
              if (key == _barHeld) _stopBarRepeat();
              return KeyEventResult.ignored;
            }
            if (key == LogicalKeyboardKey.arrowLeft ||
                key == LogicalKeyboardKey.arrowRight) {
              final direction = key == LogicalKeyboardKey.arrowLeft ? -1 : 1;
              if (bars.length <= 14) {
                // 本周/今年逐格走系统连发，不加速。
                final target = index + direction;
                if (target >= 0 && target < bars.length) {
                  _focusBar(target);
                }
                return KeyEventResult.handled;
              }
              // 本月长按快选：连发事件吞掉，步进只走定时器，
              // 免得系统连发与 tick 双重步进。
              if (event is KeyRepeatEvent) {
                return key == _barHeld
                    ? KeyEventResult.handled
                    : KeyEventResult.ignored;
              }
              _stopBarRepeat();
              if (pageRouteCovered(context)) {
                return KeyEventResult.ignored;
              }
              final target = (index + direction).clamp(0, bars.length - 1);
              _barHeld = key;
              if (target == index) {
                // 已在边缘：停住不启表，连发靠 _barHeld 吞掉。
                return KeyEventResult.handled;
              }
              _focusBar(target);
              _barRepeat = Timer(
                const Duration(milliseconds: 400),
                () => _barAccelerate(key, direction, bars.length),
              );
              return KeyEventResult.handled;
            }
            // 其他键先停长按，再按各自口径走。
            _stopBarRepeat();
            switch (key) {
              case LogicalKeyboardKey.arrowUp:
                final node = _segmentNodes[_focusedSegment]!;
                if (focusNodeAttached(node)) focusSync(node);
                return KeyEventResult.handled;
              case LogicalKeyboardKey.arrowDown:
                // 显式落画像段，不按几何跳到常看行/日历；
                // 画像段未挂载（极端滚动位置）才交页键兜底。
                if (!focusNodeAttached(_portraitNode)) {
                  return KeyEventResult.ignored;
                }
                focusSync(_portraitNode);
                return KeyEventResult.handled;
              default:
                // OK/空格/回车交全局 ActivateIntent 触发
                // InkWell 选中。
                return KeyEventResult.ignored;
            }
          },
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              focusNode: _barNode(index),
              onTap: () => setState(() => _selectedBar = index),
              child: barColumn(index, bar),
            ),
          ),
        ),
      );
    }

    return GroupCard(
      padding: const EdgeInsets.all(14),
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    tr('{0}趋势', [_period.label]),
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Container(
                  height: 24,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: dark
                        ? Colors.white.withValues(alpha: 0.08)
                        : Colors.black.withValues(alpha: 0.05),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    selected?.detail ??
                        (television
                            ? bars.length > 14
                                  ? tr('左右选柱 · 长按左右快选 · OK看当天')
                                  : tr('左右选柱 · OK看当天')
                            : tr('点柱子看当天')),
                    style: TextStyle(
                      fontSize: 12,
                      color: dark ? V3.textTertiary : null,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            SizedBox(
              height: 168,
              child: Stack(
                children: [
                  for (final fraction in [0.0, 0.5, 1.0])
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 22 + fraction * 122,
                      child: Divider(
                        height: 1,
                        color: (dark ? Colors.white : Colors.black).withValues(
                          alpha: 0.08,
                        ),
                      ),
                    ),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      for (final (index, bar) in bars.indexed)
                        Expanded(child: barCell(index, bar)),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }

  // ---- 追剧画像四宫格 + 偏爱类型蓝色条 ----
  int _longestStreak(WatchLog log) {
    final days =
        log.days.entries
            .where((e) => e.value > 0)
            .map((e) => DateTime.tryParse(e.key))
            .whereType<DateTime>()
            .toList()
          ..sort();
    var best = 0;
    var run = 0;
    DateTime? previous;
    for (final day in days) {
      run = previous != null && day.difference(previous).inDays == 1
          ? run + 1
          : 1;
      if (run > best) best = run;
      previous = day;
    }
    return best;
  }

  Widget _portrait(BuildContext context, WatchStats stats, WatchLog log) {
    final dark = glassDarkOf(context);
    final range = _range();
    final watchedInPeriod = store.historyAll
        .where((e) => !e.updatedAt.toLocal().isBefore(range.start))
        .length;
    final activeInPeriod = [
      for (var i = 0; i < range.elapsedDays; i++)
        if (log.secondsOn(range.start.add(Duration(days: i))) > 0) i,
    ].length;
    final cells = <(IconData, Color, String, String, String)>[
      (
        Icons.check_circle_rounded,
        const Color(0xFF30D158),
        '${stats.finishedCount}',
        tr('部'),
        tr('累计看完'),
      ),
      (
        Icons.movie_rounded,
        const Color(0xFF0A84FF),
        '$watchedInPeriod',
        tr('部'),
        tr('{0}看过', [_period.label]),
      ),
      (
        Icons.event_available_rounded,
        const Color(0xFFBF5AF2),
        '$activeInPeriod',
        tr('天'),
        tr('{0}活跃', [_period.label]),
      ),
      (
        Icons.local_fire_department_rounded,
        const Color(0xFFFF6B35),
        '${_longestStreak(log)}',
        tr('天'),
        tr('最长连续'),
      ),
    ];
    final categories = stats.categories.take(3).toList();
    final categoryTotal = stats.categories.fold(0, (s, c) => s + c.seconds);
    return GroupCard(
      padding: const EdgeInsets.all(14),
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              tr('追剧画像'),
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 14),
            LayoutBuilder(
              builder: (context, constraints) {
                final width = (constraints.maxWidth - 10) / 2;
                return Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  children: [
                    for (final cell in cells)
                      SizedBox(
                        width: width,
                        child: Container(
                          height: 76,
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          decoration: BoxDecoration(
                            color: dark
                                ? Colors.white.withValues(alpha: 0.06)
                                : Colors.black.withValues(alpha: 0.04),
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color: dark
                                  ? Colors.white.withValues(alpha: 0.10)
                                  : Colors.black.withValues(alpha: 0.06),
                            ),
                          ),
                          child: Row(
                            spacing: 12,
                            children: [
                              Container(
                                width: 38,
                                height: 38,
                                decoration: BoxDecoration(
                                  color: cell.$2.withValues(alpha: 0.18),
                                  borderRadius: BorderRadius.circular(11),
                                ),
                                child: Icon(cell.$1, size: 20, color: cell.$2),
                              ),
                              Expanded(
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  spacing: 2,
                                  children: [
                                    Row(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.baseline,
                                      textBaseline: TextBaseline.alphabetic,
                                      spacing: 4,
                                      children: [
                                        Text(
                                          cell.$3,
                                          style: const TextStyle(
                                            fontSize: 22,
                                            fontWeight: FontWeight.w800,
                                            height: 1.1,
                                          ),
                                        ),
                                        Text(
                                          cell.$4,
                                          style: TextStyle(
                                            fontSize: 13,
                                            color: dark
                                                ? V3.textTertiary
                                                : null,
                                          ),
                                        ),
                                      ],
                                    ),
                                    Text(
                                      cell.$5,
                                      style: TextStyle(
                                        fontSize: 13,
                                        color: dark ? V3.textTertiary : null,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
            if (categories.isNotEmpty) ...[
              const SizedBox(height: 20),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      tr('{0}偏爱类型', [_period.label]),
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  Text(
                    'Top 1',
                    style: TextStyle(
                      fontSize: 13,
                      color: dark ? V3.textTertiary : null,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              for (final category in categories) ...[
                Row(
                  spacing: 10,
                  children: [
                    Container(
                      width: 8,
                      height: 8,
                      decoration: const BoxDecoration(
                        color: Color(0xFF5B8DEF),
                        shape: BoxShape.circle,
                      ),
                    ),
                    SizedBox(
                      width: 64,
                      child: Text(
                        category.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Expanded(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(999),
                        child: LinearProgressIndicator(
                          value: categoryTotal == 0
                              ? 0
                              : category.seconds / categoryTotal,
                          minHeight: 8,
                          backgroundColor: (dark ? Colors.white : Colors.black)
                              .withValues(alpha: 0.10),
                          color: const Color(0xFF5B8DEF),
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 48,
                      child: Text(
                        categoryTotal == 0
                            ? '0%'
                            : '${(category.seconds * 100 / categoryTotal).round()}%',
                        textAlign: TextAlign.end,
                        style: TextStyle(
                          fontSize: 14,
                          color: dark ? V3.textSecondary : null,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
              ],
            ],
          ],
        ),
      ],
    );
  }

  Widget _calendar(BuildContext context, WatchLog log) {
    final today = DateTime.now();
    final base = DateTime(today.year, today.month, today.day);
    final monday = base.subtract(Duration(days: base.weekday - 1));
    final start = monday.subtract(const Duration(days: 7 * 11));
    final all = log.days;
    final maxSeconds = all.values.fold(0, (m, v) => v > m ? v : m);
    final colors = Theme.of(context).colorScheme;
    return _Section(
      title: tr('观看日历'),
      trailing: tr('近 12 周 · {0} 天在看', [log.activeDays]),
      child: LayoutBuilder(
        builder: (context, constraints) {
          const gap = 3.0;
          final cell = (constraints.maxWidth - gap * 11) / 12;
          return Column(
            spacing: gap,
            children: [
              for (var row = 0; row < 7; row++)
                Row(
                  spacing: gap,
                  children: [
                    for (var column = 0; column < 12; column++)
                      Builder(
                        builder: (context) {
                          final day = start.add(
                            Duration(days: column * 7 + row),
                          );
                          final future = day.isAfter(base);
                          final seconds = all[WatchLog.dayKey(day)] ?? 0;
                          final level = seconds <= 0 || maxSeconds == 0
                              ? 0.0
                              : 0.25 + 0.75 * seconds / maxSeconds;
                          return Tooltip(
                            message: future
                                ? ''
                                : tr('{0}月{1}日 · {2}', [
                                    day.month,
                                    day.day,
                                    seconds > 0
                                        ? formatWatchDuration(seconds)
                                        : tr('没看'),
                                  ]),
                            child: Container(
                              width: cell,
                              height: cell.clamp(10, 22),
                              decoration: BoxDecoration(
                                color: future
                                    ? Colors.transparent
                                    : seconds > 0
                                    ? const Color(
                                        0xFF5B8DEF,
                                      ).withValues(alpha: level)
                                    : colors.surfaceContainerHighest,
                                borderRadius: BorderRadius.circular(3),
                              ),
                            ),
                          );
                        },
                      ),
                  ],
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _hours(BuildContext context, WatchStats stats) {
    final maxCount = stats.hours.fold(0, (m, v) => v > m ? v : m);
    final colors = Theme.of(context).colorScheme;
    final peak = maxCount == 0 ? -1 : stats.hours.indexOf(maxCount);
    return _Section(
      title: tr('活跃时段'),
      trailing: peak >= 0 ? tr('最常在 {0} 点看', [peak]) : null,
      child: SizedBox(
        height: 72,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          spacing: 2,
          children: [
            for (var hour = 0; hour < 24; hour++)
              Expanded(
                child: Tooltip(
                  message: tr('{0} 点 · {1} 部', [hour, stats.hours[hour]]),
                  child: Container(
                    height: maxCount == 0
                        ? 4
                        : 4 + 52.0 * stats.hours[hour] / maxCount,
                    decoration: BoxDecoration(
                      color: stats.hours[hour] > 0
                          ? const Color(0xFF5B8DEF)
                          : colors.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _top(BuildContext context, WatchStats stats) {
    final dark = glassDarkOf(context);
    final colors = Theme.of(context).colorScheme;
    return _Section(
      title: tr('{0}常看', [_period.label]),
      child: Column(
        children: [
          for (final (index, item) in stats.top.indexed)
            FocusRing(
              radius: 12,
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => openPage<void>(
                  context,
                  (_) => DetailPage(store: store, drama: item.entry.drama),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 7),
                  child: Row(
                    spacing: 12,
                    children: [
                      Stack(
                        clipBehavior: Clip.none,
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(10),
                            child: SizedBox(
                              width: 54,
                              height: 72,
                              child: CoverImage(
                                drama: item.entry.drama,
                                repository: AppScope.of(context).repository,
                                // TV 小封面不渲染重试钮，免得封面
                                // 失败时重试钮抢方向键落点；手机/
                                // PC 保留点按重试。
                                retryable: !AppScope.televisionOf(context),
                                placeholder: ColoredBox(
                                  color: colors.surfaceContainerHighest,
                                ),
                              ),
                            ),
                          ),
                          if (index == 0)
                            Positioned(
                              left: -6,
                              top: -6,
                              child: Container(
                                width: 22,
                                height: 22,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: const Color(0xFFF5B544),
                                  borderRadius: BorderRadius.circular(7),
                                ),
                                child: const Text(
                                  '1',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w800,
                                    color: Colors.black,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 4,
                          children: [
                            Text(
                              item.entry.drama.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            Text(
                              item.entry.drama.displayEpisodes > 0
                                  ? tr('看到第 {0} 集 · {1}', [
                                      item.entry.episode,
                                      item.entry.drama.episodeLabel,
                                    ])
                                  : tr('看到第 {0} 集', [item.entry.episode]),
                              style: TextStyle(
                                fontSize: 13,
                                color: dark ? V3.textTertiary : null,
                              ),
                            ),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(999),
                              child: LinearProgressIndicator(
                                value: item.entry.drama.displayEpisodes > 0
                                    ? (item.entry.episode /
                                              item.entry.drama.displayEpisodes)
                                          .clamp(0, 1)
                                    : 0,
                                minHeight: 5,
                                backgroundColor:
                                    (dark ? Colors.white : Colors.black)
                                        .withValues(alpha: 0.10),
                                color: const Color(0xFF5B8DEF),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: dark
                              ? Colors.white.withValues(alpha: 0.08)
                              : Colors.black.withValues(alpha: 0.05),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          _durShort(item.seconds),
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 18,
                        color: dark ? V3.textTertiary : null,
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({required this.title, required this.child, this.trailing});

  final String title;
  final String? trailing;
  final Widget child;

  @override
  Widget build(BuildContext context) => GroupCard(
    padding: const EdgeInsets.all(14),
    children: [
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (trailing != null)
                Text(
                  trailing!,
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 14),
          child,
        ],
      ),
    ],
  );
}
