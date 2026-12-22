import 'package:duanju_app/stats/watch_stats_page.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// 观看统计 TV 残留 C：本月 31 柱长按左右快选（步长
/// 1→3→5、边缘停表、KeyUp 停）、画像段上键与分段下键
/// 显式回上次落焦柱、柱下键显式落画像段、切周期重置。
Future<void> _pump(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 220));
  await tester.pump();
}

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await _pump(tester);
}

FocusNode? get _primary => FocusManager.instance.primaryFocus;

bool get _hasRealFocus => _primary != null && _primary is! FocusScopeNode;

Rect _primaryRect() {
  final box = _primary!.context!.findRenderObject()! as RenderBox;
  return box.localToGlobal(Offset.zero) & box.size;
}

Future<void> _open(WidgetTester tester, Widget page) async {
  tester.view.physicalSize = const Size(1280, 720);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    AppScope(
      repository: FakeRepository(),
      formFactor: FormFactor.television,
      child: MaterialApp(theme: ThemeData.dark(), home: page),
    ),
  );
  await _pump(tester);
  await _pump(tester);
}

/// 趋势柱行横跨限宽内容（308 PageContentCap：TV 外层
/// 边距 42 + 1180 居中余量 8 + 页边距 16 + 卡内边距
/// 14）：按柱总数算槽宽，由焦点矩形中心反推下标。
int _barIndex(int total) {
  const left = 80.0;
  const width = 1180.0 - 32 - 28;
  final slot = width / total;
  return ((_primaryRect().center.dx - left) / slot).floor().clamp(0, total - 1);
}

int get _monthTotal {
  final now = DateTime.now();
  return DateTime(now.year, now.month + 1, 0).day;
}

/// 进本月并下键落到今天柱，返回今天下标。
Future<int> _enterMonthBar(WidgetTester tester) async {
  await _key(tester, LogicalKeyboardKey.arrowRight); // 本周 -> 本月分段
  await _key(tester, LogicalKeyboardKey.enter); // 切到本月
  await _key(tester, LogicalKeyboardKey.arrowDown); // 进柱区
  expect(_hasRealFocus, isTrue, reason: '下键落柱不掉 scope');
  final today = DateTime.now().day - 1;
  expect(_barIndex(_monthTotal), today, reason: '首落今天柱');
  return today;
}

void main() {
  testWidgets('统计 TV 本月：长按左右快选加速，松手停，边缘停表', (tester) async {
    final store = await openStore();
    await _open(tester, WatchStatsPage(store: store));
    expect(find.text('左右选柱 · OK看当天'), findsOneWidget, reason: '本周提示');
    final today = await _enterMonthBar(tester);
    expect(
      find.textContaining('长按左右快选'),
      findsOneWidget,
      reason: '本月提示长按快选',
    );
    // 朝离边缘远的一侧长按：点按先走 1 柱，400ms 后
    // tick 步长 1→3→5 加速，总位移明显超过逐格连发。
    final goRight = today < _monthTotal ~/ 2;
    final key = goRight
        ? LogicalKeyboardKey.arrowRight
        : LogicalKeyboardKey.arrowLeft;
    final direction = goRight ? 1 : -1;
    await tester.sendKeyDownEvent(key);
    await tester.pump();
    expect(
      _barIndex(_monthTotal),
      today + direction,
      reason: '点按先走一柱',
    );
    await tester.pump(const Duration(milliseconds: 400 + 90 * 6));
    await tester.pump();
    final held = _barIndex(_monthTotal);
    expect(
      (held - today).abs(),
      greaterThanOrEqualTo(10),
      reason: '长按 tick 步长递增加速（1+1+1+3+3+5+5）',
    );
    await tester.sendKeyUpEvent(key);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(_barIndex(_monthTotal), held, reason: 'KeyUp 后停表不动');

    // 一直按到边缘：clamp 停在首/末柱，继续按住不越界、
    // 不冒泡横跳；松手后反向点按能走回一柱。
    await tester.sendKeyDownEvent(key);
    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    final edge = goRight ? _monthTotal - 1 : 0;
    expect(_barIndex(_monthTotal), edge, reason: '长按到边缘停住');
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(_barIndex(_monthTotal), edge, reason: '边缘继续按住不乱跳');
    await tester.sendKeyUpEvent(key);
    await _key(
      tester,
      goRight ? LogicalKeyboardKey.arrowLeft : LogicalKeyboardKey.arrowRight,
    );
    expect(_barIndex(_monthTotal), edge - direction, reason: '松手后可反向走');
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('统计 TV：柱下键落画像，画像上键/分段下键回上次柱', (tester) async {
    final store = await openStore();
    await _open(tester, WatchStatsPage(store: store));
    final today = await _enterMonthBar(tester);
    // 离开今天两柱（朝有空间的一侧），并 OK 选中中间柱：
    // 上次落焦柱应优先于已选中柱。
    final goRight = today <= _monthTotal - 3;
    final key = goRight
        ? LogicalKeyboardKey.arrowRight
        : LogicalKeyboardKey.arrowLeft;
    final direction = goRight ? 1 : -1;
    await _key(tester, key);
    await _key(tester, LogicalKeyboardKey.enter); // 选中这一柱
    await _key(tester, key);
    final last = today + direction * 2;
    expect(_barIndex(_monthTotal), last);

    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_hasRealFocus, isTrue, reason: '柱下键落画像不掉 scope');
    expect(
      _primaryRect().contains(tester.getCenter(find.text('追剧画像'))),
      isTrue,
      reason: '柱下键显式落画像段',
    );
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(
      _barIndex(_monthTotal),
      last,
      reason: '画像上键回上次落焦柱（非已选中/今天）',
    );

    await _key(tester, LogicalKeyboardKey.arrowUp); // 回本月分段
    expect(
      _primaryRect().contains(tester.getCenter(find.text('本月'))),
      isTrue,
      reason: '柱上键还焦周期分段',
    );
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(
      _barIndex(_monthTotal),
      last,
      reason: '分段下键与画像上键同一目标',
    );
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('统计 TV：切周期重置上次柱，本周长按不加速', (tester) async {
    final store = await openStore();
    await _open(tester, WatchStatsPage(store: store));
    final today = await _enterMonthBar(tester);
    final goRight = today < _monthTotal - 1;
    await _key(
      tester,
      goRight ? LogicalKeyboardKey.arrowRight : LogicalKeyboardKey.arrowLeft,
    );
    await _key(tester, LogicalKeyboardKey.arrowUp); // 回本月分段
    await _key(tester, LogicalKeyboardKey.arrowLeft); // 本周分段
    await _key(tester, LogicalKeyboardKey.enter); // 切本周，重置上次柱
    await _key(tester, LogicalKeyboardKey.arrowDown);
    final weekday = DateTime.now().weekday - 1;
    expect(_barIndex(7), weekday, reason: '切周期后落今天柱而非旧柱');

    // 本周 7 柱不启用长按定时器：按住只走点按那一柱
    // （真机逐格靠系统连发，测试无连发事件）。
    final weekRight = weekday < 6;
    final key = weekRight
        ? LogicalKeyboardKey.arrowRight
        : LogicalKeyboardKey.arrowLeft;
    await tester.sendKeyDownEvent(key);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(
      _barIndex(7),
      weekday + (weekRight ? 1 : -1),
      reason: '柱数 <=14 长按不加速',
    );
    await tester.sendKeyUpEvent(key);
    await tester.pump();
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('统计 TV：长按中退页 dispose 取消定时器', (tester) async {
    final store = await openStore();
    await _open(tester, WatchStatsPage(store: store));
    final today = await _enterMonthBar(tester);
    final key = today < _monthTotal - 1
        ? LogicalKeyboardKey.arrowRight
        : LogicalKeyboardKey.arrowLeft;
    await tester.sendKeyDownEvent(key);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    // 拆掉页面：dispose 必须取消长按定时器，否则测试
    // 结束时 pending timer 断言会抓到。
    await tester.pumpWidget(const SizedBox());
    await tester.sendKeyUpEvent(key);
    await tester.pump();
  }, timeout: const Timeout(Duration(seconds: 90)));
}
