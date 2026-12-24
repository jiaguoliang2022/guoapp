import 'package:duanju_app/models.dart';
import 'package:duanju_app/playback_session.dart';
import 'package:duanju_app/ui/player/episode_order.dart';
import 'package:duanju_app/ui/player/playback_handle.dart';
import 'package:duanju_app/ui/player/television_player_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_player.dart';
import 'support/fakes.dart';

/// 295 自查播放页 P1：清晰度子菜单开着时档位变多越界红屏；
/// 选集面板开着时集表变短（自动换线/跨季）游标不归位，
/// 倒序越界崩、正序网格空白无高亮。
class _QualityRepository extends FakeRepository {
  List<int> qualities = const [720];
  var _sessions = 0;

  @override
  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) async {
    _sessions++;
    return PlaybackPlan(
      url: 'https://media.test/$_sessions.m3u8',
      session: 'session-$_sessions',
      quality: qualities.first,
      qualities: qualities,
    );
  }
}

List<Episode> _episodes(int count) => [
  for (var number = 1; number <= count; number++)
    Episode({'currentEpisode': number}, number),
];

Future<PlaybackSession> _pumpPlayer(
  WidgetTester tester, {
  required DramaDetail detail,
  required int index,
  _QualityRepository? repository,
  Size size = const Size(1920, 1080),
  VoidCallback? onMiniWindow,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final store = await openStore();
  final session = PlaybackSession(
    repository: repository ?? _QualityRepository(),
    store: store,
    detail: detail,
    player: FakePlayer(),
    index: index,
  );
  addTearDown(session.dispose);
  await tester.pumpWidget(
    MaterialApp(
      home: TelevisionPlayerPage(
        handle: PlaybackHandle.forSession(session),
        onMiniWindow: onMiniWindow,
      ),
    ),
  );
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(tester.takeException(), isNull);
  return session;
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// 当前焦点节点子树里的文案（菜单档位/设置行）。
List<String> _focusedTexts() {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return const [];
  final texts = <String>[];
  void visit(Element element) {
    final widget = element.widget;
    if (widget is Text && widget.data != null) texts.add(widget.data!);
    element.visitChildren(visit);
  }

  context.visitChildElements(visit);
  return texts;
}

/// 卸载页面并关会话，清掉隐藏/健康检查等定时器。
Future<void> _finish(WidgetTester tester, PlaybackSession session) async {
  await tester.pumpWidget(const SizedBox.shrink());
  session.dispose();
  await tester.pump();
}

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
}

/// 焦点中心是否落在目标控件中心附近（图标/文案中心）。
void _expectFocusNear(WidgetTester tester, Finder finder, String reason) {
  final focus = FocusManager.instance.primaryFocus;
  expect(focus, isNotNull, reason: reason);
  final distance = (focus!.rect.center - tester.getCenter(finder)).distance;
  expect(
    distance,
    lessThan(42),
    reason:
        '$reason（距离 $distance，焦点 ${focus.debugLabel} '
        '${focus.rect} 文案 ${_focusedTexts()}）',
  );
}

/// 按预算按键数走一条边并断言落点：按键数写死，边表改动
/// 导致多按/少按会在这里暴露。
Future<void> _walk(
  WidgetTester tester,
  List<LogicalKeyboardKey> keys,
  int budget,
  Finder target,
  String reason,
) async {
  expect(keys.length, budget, reason: '$reason 应 $budget 键到达');
  for (final key in keys) {
    await _key(tester, key);
  }
  await _settle(tester);
  expect(tester.takeException(), isNull, reason: reason);
  _expectFocusNear(tester, target, reason);
}

const _l = LogicalKeyboardKey.arrowLeft;
const _r = LogicalKeyboardKey.arrowRight;
const _u = LogicalKeyboardKey.arrowUp;
const _d = LogicalKeyboardKey.arrowDown;

void main() {
  tearDown(EpisodeOrder.reset);

  testWidgets('清晰度子菜单开着档位变多不崩，焦点仍停原档位', (tester) async {
    final repository = _QualityRepository();
    final session = await _pumpPlayer(
      tester,
      detail: DramaDetail(drama('show', title: '测试剧'), _episodes(3)),
      index: 0,
      repository: repository,
    );
    expect(session.ready, isTrue);

    await tester.tap(find.bySemanticsLabel('播放设置'));
    await _settle(tester);
    await tester.tap(find.text('清晰度'));
    await _settle(tester);
    // 底栏清晰度钮显当前档 720P，子菜单里也有一项 720P。
    expect(find.text('720P'), findsNWidgets(2));
    expect(find.text('自动'), findsOneWidget);
    // 初始落当前档（自动），上移到 720P。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_focusedTexts(), contains('720P'));

    // 自动连播下一集，档位表多了 1080P 且插在 720P 前面：
    // 旧代码 _options 按开菜单时档位数分配，build 直接
    // RangeError 红屏；焦点也不能被新档顶走。
    repository.qualities = const [1080, 720];
    await session.play(1);
    await _settle(tester);
    expect(tester.takeException(), isNull);
    // 底栏清晰度钮显新当前档 1080P，子菜单里也有一项。
    expect(find.text('1080P'), findsNWidgets(2), reason: '底栏钮+子菜单项');
    // 底栏钮已切 1080P，720P 只剩子菜单一项。
    expect(find.text('720P'), findsOneWidget, reason: '仅子菜单项');
    expect(_focusedTexts(), contains('720P'), reason: '焦点应跟随原档位归位');

    // 新档位可达且可确认：上移到 1080P 按确认生效并关菜单。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_focusedTexts(), contains('1080P'));
    await _key(tester, LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(tester.takeException(), isNull);
    expect(session.quality, 1080);
    // 设置卡清晰度行值也是 1080P，用菜单独有的档位项判关菜单。
    expect(find.text('720P'), findsNothing, reason: '确认后子菜单关闭回设置卡');
    await _finish(tester, session);
  });

  for (final reversed in [false, true]) {
    testWidgets('选集面板开着换到集数更少的线路游标归位（${reversed ? '倒序' : '正序'}）', (
      tester,
    ) async {
      EpisodeOrder.reversed.value = reversed;
      final lineA = _episodes(45);
      final lineB = _episodes(10);
      final session = await _pumpPlayer(
        tester,
        detail: DramaDetail(
          drama('show', title: '测试剧'),
          lineA,
          playLines: [
            PlayLine(id: 'a', name: '线路A', episodes: lineA),
            PlayLine(id: 'b', name: '线路B', episodes: lineB),
          ],
          lineId: 'a',
        ),
        index: 44,
      );

      await tester.tap(find.text('选集'));
      await _settle(tester);
      expect(find.text('45'), findsOneWidget);

      // 面板外自动换线（报错回退）到只有 10 集的线路：
      // 旧代码游标/分组停在 41-45 组，倒序 build 越界崩、
      // 正序网格空白无高亮。
      session.switchLine('b', auto: true);
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(session.index, 9);
      expect(find.text('10'), findsOneWidget, reason: '网格应显示新线路集表');
      expect(find.text('45'), findsNothing);
      expect(find.text('1'), findsOneWidget);

      // 游标归位到当前集（第 10 集）且方向键可动：
      // 向展示上的前一格移动（正序左、倒序右）落第 9 集。
      await _key(
        tester,
        reversed ? LogicalKeyboardKey.arrowRight : LogicalKeyboardKey.arrowLeft,
      );
      expect(tester.takeException(), isNull);
      await _key(tester, LogicalKeyboardKey.enter);
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(session.index, 8, reason: '确认应播游标所在集');
      await _finish(tester, session);
    });
  }

  testWidgets('清晰度子菜单开着档位变少，焦点档消失落回当前档', (tester) async {
    final repository = _QualityRepository()..qualities = const [1080, 720];
    final session = await _pumpPlayer(
      tester,
      detail: DramaDetail(drama('show', title: '测试剧'), _episodes(3)),
      index: 0,
      repository: repository,
    );
    await tester.tap(find.bySemanticsLabel('播放设置'));
    await _settle(tester);
    await tester.tap(find.text('清晰度'));
    await _settle(tester);
    await _key(tester, LogicalKeyboardKey.arrowUp);
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_focusedTexts(), contains('1080P'));

    // 下一集只有 720P：聚焦的 1080P 档消失，焦点不能停在
    // 顶上来的 720P 上误选，应落回当前档（自动）。
    repository.qualities = const [720];
    await session.play(1);
    await _settle(tester);
    expect(tester.takeException(), isNull);
    expect(find.text('1080P'), findsNothing);
    expect(_focusedTexts(), contains('自动'));
    await _finish(tester, session);
  });

  testWidgets('选集面板开着自动跨季到集数更少的季游标归位（倒序）', (tester) async {
    EpisodeOrder.reversed.value = true;
    final season1 = drama('show', title: '测试剧');
    final season2 = drama('show2', title: '测试剧第二季', episodes: 8);
    final seasons = [
      DramaSeason(number: 1, drama: season1),
      DramaSeason(number: 2, drama: season2),
    ];
    final repository = _QualityRepository()
      ..details[season2.id] = DramaDetail(season2, _episodes(8));
    final session = await _pumpPlayer(
      tester,
      detail: DramaDetail(season1, _episodes(45), seasons: seasons),
      index: 44,
      repository: repository,
    );
    await tester.tap(find.text('选集'));
    await _settle(tester);
    expect(find.text('45'), findsOneWidget);

    // 自动连播跨季：整表换成第二季 8 集，面板还开着。
    await session.playSeason(seasons[1]);
    await _settle(tester);
    expect(tester.takeException(), isNull);
    expect(session.index, 0);
    expect(find.text('8'), findsOneWidget);
    expect(find.text('45'), findsNothing);

    // 游标在当前集（第 1 集），倒序左移一格到第 2 集确认播放。
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    await _key(tester, LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(tester.takeException(), isNull);
    expect(session.index, 1);
    await _finish(tester, session);
  });

  testWidgets('选集面板季表缩短后季区失效，焦点回网格确认可达', (tester) async {
    final season1 = drama('show', title: '测试剧');
    final season2 = drama('show2', title: '测试剧第二季', episodes: 8);
    final seasons = [
      DramaSeason(number: 1, drama: season1),
      DramaSeason(number: 2, drama: season2),
    ];
    final session = await _pumpPlayer(
      tester,
      detail: DramaDetail(season1, _episodes(45), seasons: seasons),
      index: 44,
    );
    await tester.tap(find.text('选集'));
    await _settle(tester);
    // 网格逐行上到分组行、再上到其他季行，右选第二季。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    await _key(tester, LogicalKeyboardKey.arrowUp);
    await _key(tester, LogicalKeyboardKey.arrowUp);
    await _key(tester, LogicalKeyboardKey.arrowUp);
    await _key(tester, LogicalKeyboardKey.arrowRight);

    // 季表异步刷新只剩当前季：季行消失，焦点不能停在
    // 不存在的区里确认成死键，应回网格。
    session.syncSeasons([seasons.first]);
    await _settle(tester);
    expect(tester.takeException(), isNull);
    await _key(tester, LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(tester.takeException(), isNull);
    expect(find.text('45'), findsNothing, reason: '确认应作用于网格游标并关面板');
    await _finish(tester, session);
  });

  testWidgets('菜单键呼菜单落下一集，左右移焦，长按确认不重复暂停', (tester) async {
    final session = await _pumpPlayer(
      tester,
      detail: DramaDetail(drama('show', title: '测试剧'), _episodes(3)),
      index: 0,
    );
    await _key(tester, LogicalKeyboardKey.contextMenu);
    await _settle(tester);
    _expectFocusNear(
      tester,
      find.byIcon(Icons.skip_next_rounded),
      '菜单键焦点应落中央下一集',
    );
    // 下一集右 1 键进右侧弹幕钮，左 1 键回下一集。
    await _walk(tester, [_r], 1, find.text('弹'), '下一集→右侧弹幕');
    await _walk(
      tester,
      [_l],
      1,
      find.byIcon(Icons.skip_next_rounded),
      '右侧弹幕→下一集',
    );
    // 长按确认：KeyDown 激活下一集一次，Repeat 不再触发。
    await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(session.index, 1, reason: '长按确认只切一集');
    await _finish(tester, session);
  });

  testWidgets('糖葫芦分区边表全走查（每边按键数写死）', (tester) async {
    final session = await _pumpPlayer(
      tester,
      detail: DramaDetail(drama('show', title: '测试剧'), _episodes(3)),
      index: 1,
    );
    expect(find.text('测试剧 · 第 2 集'), findsOneWidget);
    expect(find.text('1.0x'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.contextMenu);
    await _settle(tester);
    final next = find.byIcon(Icons.skip_next_rounded);
    final previous = find.byIcon(Icons.skip_previous_rounded);
    final play = find.byWidgetPredicate(
      (widget) =>
          widget is Icon &&
          (widget.icon == Icons.pause_rounded ||
              widget.icon == Icons.play_arrow_rounded),
    );
    _expectFocusNear(tester, next, '菜单键落下一集');

    // 中央链与右侧弹幕链：红果支持弹幕，调参钮可用，
    // 弹右 1 键落调参、调参右端停住、左逐格回下一集。
    await _walk(tester, [_r], 1, find.text('弹'), '下一集→弹');
    await _walk(tester, [_r], 1, find.byIcon(Icons.tune_rounded), '弹→弹幕调参');
    await _walk(tester, [_r], 1, find.byIcon(Icons.tune_rounded), '调参右端停住');
    await _walk(tester, [_l], 1, find.text('弹'), '调参→弹');
    await _walk(tester, [_l], 1, next, '弹→下一集');
    await _walk(tester, [_l, _l], 2, previous, '下一集→上一集');
    await _walk(tester, [_l], 1, previous, '上一集左端停住');

    // 顶栏：上一集上→返回，右→投屏，右端停，下→弹，上→投屏，
    // 左→返回，下→上一集。
    await _walk(
      tester,
      [_u],
      1,
      find.byIcon(Icons.arrow_back_rounded),
      '上一集→返回',
    );
    await _walk(tester, [_r], 1, find.byIcon(Icons.cast_rounded), '返回→投屏');
    await _walk(tester, [_r], 1, find.byIcon(Icons.cast_rounded), '投屏右端停住');
    await _walk(tester, [_d], 1, find.text('弹'), '投屏→弹');
    await _walk(tester, [_u], 1, find.byIcon(Icons.cast_rounded), '弹→投屏');
    await _walk(
      tester,
      [_l],
      1,
      find.byIcon(Icons.arrow_back_rounded),
      '投屏→返回',
    );
    await _walk(tester, [_d], 1, previous, '返回→上一集');

    // 中央下底栏左组，底栏整链左右贯通到右组末端。
    await _walk(tester, [_r], 1, play, '上一集→暂停');
    await _walk(tester, [_d], 1, find.text('720P'), '暂停→清晰度');
    await _walk(tester, [_l], 1, find.text('1.0x'), '清晰度→倍速');
    await _walk(tester, [_l], 1, find.text('1.0x'), '倍速左端停住');
    await _walk(
      tester,
      [_r, _r],
      2,
      find.byIcon(Icons.chat_bubble_outline_rounded),
      '倍速→底栏弹幕',
    );
    await _walk(tester, [_r], 1, find.text('选集'), '底栏弹幕→选集（跨组）');
    await _walk(
      tester,
      [_r],
      1,
      find.byIcon(Icons.headphones_rounded),
      '选集→听剧',
    );
    await _walk(tester, [_r], 1, find.byIcon(Icons.settings_rounded), '听剧→设置');
    await _walk(
      tester,
      [_r],
      1,
      find.byIcon(Icons.visibility_off_rounded),
      '设置→沉浸观看',
    );
    await _walk(
      tester,
      [_r],
      1,
      find.byIcon(Icons.visibility_off_rounded),
      '沉浸观看右端停住',
    );

    // 底栏右组上回中央下一集，下回选集；左回倍速后下进
    // 进度条，下/上回原钮。
    await _walk(tester, [_u], 1, next, '沉浸观看→下一集');
    await _walk(tester, [_d], 1, find.text('选集'), '下一集→选集');
    await _walk(tester, [_l, _l, _l], 3, find.text('1.0x'), '选集→倍速');
    await _key(tester, _d);
    await _settle(tester);
    expect(
      FocusManager.instance.primaryFocus!.rect.width,
      greaterThan(800),
      reason: '倍速下 1 键进进度条',
    );
    await _walk(tester, [_d], 1, find.text('1.0x'), '进度条下回原钮倍速');
    await _key(tester, _d);
    await _settle(tester);
    await _walk(tester, [_u], 1, find.text('1.0x'), '进度条上回原钮倍速');

    // 倍速钮直开子菜单，Esc 回倍速钮（不经设置卡）。
    await _key(tester, LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(find.textContaining('自定义'), findsOneWidget, reason: '倍速直开');
    await _key(tester, LogicalKeyboardKey.escape);
    await _settle(tester);
    expect(find.textContaining('自定义'), findsNothing);
    _expectFocusNear(tester, find.text('1.0x'), '关倍速菜单回倍速钮');

    // 清晰度钮直开，Esc 回清晰度钮。
    await _walk(tester, [_r], 1, find.text('720P'), '倍速→清晰度');
    await _key(tester, LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(find.text('自动'), findsOneWidget, reason: '清晰度直开');
    await _key(tester, LogicalKeyboardKey.escape);
    await _settle(tester);
    _expectFocusNear(tester, find.text('720P'), '关清晰度菜单回清晰度钮');

    // 选集面板开/关还焦选集钮；设置卡开/关还焦设置钮。
    await _walk(tester, [_r, _r], 2, find.text('选集'), '清晰度→选集');
    await _key(tester, LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(find.text('3'), findsOneWidget, reason: '选集面板打开');
    await _key(tester, LogicalKeyboardKey.escape);
    await _settle(tester);
    _expectFocusNear(tester, find.text('选集'), '关面板回选集钮');
    await _walk(
      tester,
      [_r, _r],
      2,
      find.byIcon(Icons.settings_rounded),
      '选集→设置',
    );
    await _key(tester, LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(find.text('片头尾'), findsOneWidget, reason: '设置卡含片头尾');
    expect(find.text('定时'), findsOneWidget, reason: '设置卡含定时');
    await _key(tester, LogicalKeyboardKey.escape);
    await _settle(tester);
    _expectFocusNear(tester, find.byIcon(Icons.settings_rounded), '关设置卡回设置钮');
    await _finish(tester, session);
  });

  testWidgets('540 矮屏版式不溢出，底栏与中央可达', (tester) async {
    final session = await _pumpPlayer(
      tester,
      detail: DramaDetail(drama('show', title: '测试剧'), _episodes(3)),
      index: 1,
      size: const Size(960, 540),
    );
    expect(tester.takeException(), isNull);
    expect(find.text('1.0x'), findsOneWidget);
    expect(find.text('选集'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.contextMenu);
    await _settle(tester);
    await _walk(tester, [_d], 1, find.text('选集'), '矮屏下一集→选集');
    await _key(tester, LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(tester.takeException(), isNull, reason: '矮屏选集面板不溢出');
    await _finish(tester, session);
  });

  testWidgets('小窗入口接进 TV 底栏右组，六键可达确认触发', (tester) async {
    var miniCalls = 0;
    final session = await _pumpPlayer(
      tester,
      detail: DramaDetail(drama('show', title: '测试剧'), _episodes(3)),
      index: 1,
      onMiniWindow: () => miniCalls++,
    );
    expect(
      find.byIcon(Icons.picture_in_picture_alt_rounded),
      findsOneWidget,
      reason: 'PiP 可用时底栏摆小窗钮',
    );
    // 首焦播放钮，下到底栏清晰度，右 4 下经弹幕/选集/听剧到小窗。
    await _key(tester, _d);
    _expectFocusNear(tester, find.text('720P'), '播放→清晰度');
    for (var i = 0; i < 4; i++) {
      await _key(tester, _r);
    }
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'tv-player-mini',
      reason: '右4下到小窗钮',
    );
    await _key(tester, LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(miniCalls, 1, reason: '确认触发 playback_page 的 PiP 入口');
    await _finish(tester, session);
  });

  testWidgets('豆包301 控制条显着右键移下一集、上下跨区、BACK 分层', (tester) async {
    final session = await _pumpPlayer(
      tester,
      detail: DramaDetail(drama('show', title: '测试剧'), _episodes(3)),
      index: 1,
    );
    final next = find.byIcon(Icons.skip_next_rounded);
    final play = find.byWidgetPredicate(
      (widget) =>
          widget is Icon &&
          (widget.icon == Icons.pause_rounded ||
              widget.icon == Icons.play_arrow_rounded),
    );
    // 首焦播放钮：右 1 键落下一集（不关控制条），左 1 键回播放。
    _expectFocusNear(tester, play, '首焦播放钮');
    await _walk(tester, [_r], 1, next, '播放右1键→下一集');
    expect(find.text('选集'), findsOneWidget, reason: '右键不关控制条');
    await _walk(tester, [_l], 1, play, '下一集左1键→播放');
    // 上下跨区：播放下→清晰度（底栏），上→播放，再上→返回，
    // 返回下→上一集，右→播放（上下不只在底栏横向走）。
    await _walk(tester, [_d], 1, find.text('720P'), '播放下1键→底栏清晰度');
    await _walk(tester, [_u], 1, play, '清晰度上1键→播放');
    await _walk(
      tester,
      [_u],
      1,
      find.byIcon(Icons.arrow_back_rounded),
      '播放上1键→顶栏返回',
    );
    await _walk(
      tester,
      [_d],
      1,
      find.byIcon(Icons.skip_previous_rounded),
      '返回下1键→上一集',
    );
    await _walk(tester, [_r], 1, play, '上一集右1键→播放');

    // 无高亮死焦：焦点掉到画面主体时右键同键移焦到下一集，
    // 不先花一键只修复落点。
    final surface = FocusManager.instance.rootScope.descendants.firstWhere(
      (node) => node.debugLabel == 'tv-player',
    );
    surface.requestFocus();
    await _key(tester, _r);
    await _settle(tester);
    _expectFocusNear(tester, next, '死焦右1键→下一集');
    expect(find.text('选集'), findsOneWidget, reason: '控制条仍显着');

    // BACK（312定版取代301）：面板开先关面板；
    // 无浮层全菜单显着只关菜单不退页，藏着再返回才退。
    await _walk(tester, [_d], 1, find.text('选集'), '下一集下1键→选集');
    await _key(tester, LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(find.text('3'), findsOneWidget, reason: '选集面板打开');
    final navigator = Navigator.of(
      tester.element(find.byType(TelevisionPlayerPage)),
    );
    await navigator.maybePop();
    await _settle(tester);
    expect(find.text('3'), findsNothing, reason: 'BACK 先关面板不退页');
    expect(find.text('选集'), findsOneWidget, reason: '关面板后控制条仍在');
    // 本用例播放页是根路由；312判据是BACK先藏全菜单。
    await tester.pump(const Duration(milliseconds: 800));
    await navigator.maybePop();
    await _settle(tester);
    expect(
      find.bySemanticsLabel('播放设置').hitTestable(),
      findsNothing,
      reason: 'BACK 只关菜单',
    );
    await _finish(tester, session);
  });

  testWidgets('312 BACK 分层：菜单显着只关菜单，藏着退页，面板开先关面板', (tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = await openStore();
    final session = PlaybackSession(
      repository: _QualityRepository(),
      store: store,
      detail: DramaDetail(drama('show', title: '测试剧'), _episodes(3)),
      player: FakePlayer(),
      index: 1,
    );
    addTearDown(session.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              autofocus: true,
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => TelevisionPlayerPage(
                    handle: PlaybackHandle.forSession(session),
                  ),
                ),
              ),
              child: const Text('打开播放'),
            ),
          ),
        ),
      ),
    );
    await _settle(tester);
    await _key(tester, LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(find.byType(TelevisionPlayerPage), findsOneWidget);
    expect(find.text('选集'), findsOneWidget, reason: '控制条显着');
    // 打开选集面板：BACK 先关面板不退页。
    await tester.tap(find.text('选集'));
    await _settle(tester);
    expect(find.text('3'), findsOneWidget, reason: '选集面板打开');
    await tester.binding.handlePopRoute();
    await _settle(tester);
    expect(find.text('3'), findsNothing, reason: 'BACK 先关面板');
    expect(find.byType(TelevisionPlayerPage), findsOneWidget, reason: '关面板不退页');
    // 无浮层、全菜单显着：BACK 只关菜单不退页。
    expect(find.text('选集'), findsOneWidget, reason: '控制条仍显着');
    await tester.pump(const Duration(milliseconds: 800));
    await tester.binding.handlePopRoute();
    await _settle(tester);
    expect(
      find.bySemanticsLabel('播放设置').hitTestable(),
      findsNothing,
      reason: 'BACK 只关菜单',
    );
    expect(find.byType(TelevisionPlayerPage), findsOneWidget, reason: '关菜单不退页');
    // 菜单藏着再 BACK：退页(313防双触发窗700ms后)。
    await tester.pump(const Duration(milliseconds: 800));
    await tester.binding.handlePopRoute();
    // 退页转场动画走完页面才卸载，多泵几帧。
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(
      find.byType(TelevisionPlayerPage),
      findsNothing,
      reason: '菜单藏着 BACK 退页',
    );
    expect(find.text('打开播放'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    session.dispose();
    await tester.pump();
  });
  testWidgets('302 选集面板区间 50 与 TV 详情统一，分页/还焦闭环', (tester) async {
    final session = await _pumpPlayer(
      tester,
      detail: DramaDetail(drama('show', title: '测试剧'), _episodes(120)),
      index: 60,
    );
    await tester.tap(find.text('选集'));
    await _settle(tester);
    // 50 一段：胶囊 1-50/51-100/101-120，不再出现 20 一段的
    // 41-60/61-80；当前第 61 集在第二区间可见。
    expect(find.text('1-50'), findsOneWidget);
    expect(find.text('51-100'), findsOneWidget);
    expect(find.text('101-120'), findsOneWidget);
    expect(find.text('41-60'), findsNothing);
    expect(find.text('61-80'), findsNothing);
    expect(find.text('61'), findsOneWidget, reason: '当前集在 51-100 区间');
    // 网格上行到区间胶囊行（游标偏移 10，2 列：上 5 键到组首行，
    // 再上 1 键进胶囊行），右键切到 101-120，落组首第 101 集。
    for (var i = 0; i < 6; i++) {
      await _key(tester, _u);
    }
    await _key(tester, _r);
    await _settle(tester);
    expect(find.text('101'), findsOneWidget, reason: '切区间落组首集');
    expect(find.text('61'), findsNothing, reason: '网格已切到第三区间');
    // 左键切回 51-100，当前播放集在本组停回当前集；下键回网格，
    // Esc 关面板还焦选集钮。
    await _key(tester, _l);
    await _settle(tester);
    expect(find.text('61'), findsOneWidget, reason: '切回本组停当前集');
    await _key(tester, _d);
    await _key(tester, LogicalKeyboardKey.escape);
    await _settle(tester);
    expect(find.text('51-100'), findsNothing, reason: '面板已关');
    _expectFocusNear(tester, find.text('选集'), '关面板还焦选集钮');
    await _finish(tester, session);
  });

  testWidgets('302 沉浸观看钮名实一致：隐藏播控，六键唤回', (tester) async {
    final session = await _pumpPlayer(
      tester,
      detail: DramaDetail(drama('show', title: '测试剧'), _episodes(3)),
      index: 0,
    );
    // TV 本已满屏：不再摆全屏图标/文案，语义写明隐藏播控。
    expect(find.byIcon(Icons.fullscreen_rounded), findsNothing);
    expect(find.byIcon(Icons.visibility_off_rounded), findsOneWidget);
    expect(find.bySemanticsLabel('沉浸观看，隐藏播控'), findsOneWidget);
    expect(find.bySemanticsLabel('全屏'), findsNothing);
    // 确认沉浸钮只隐藏播控、不暂停；下键呼回且焦点落播放钮。
    await tester.tap(find.bySemanticsLabel('沉浸观看，隐藏播控'));
    await _settle(tester);
    expect(find.text('选集'), findsNothing, reason: '播控已隐藏');
    expect(session.paused, isFalse, reason: '沉浸不暂停');
    await _key(tester, _d);
    await _settle(tester);
    expect(find.text('选集'), findsOneWidget, reason: '下键呼回播控');
    _expectFocusNear(tester, find.byIcon(Icons.pause_rounded), '呼回焦点落播放钮');
    // 再次沉浸后上键同样呼回（不依赖菜单键）。
    await tester.tap(find.bySemanticsLabel('沉浸观看，隐藏播控'));
    await _settle(tester);
    expect(find.text('选集'), findsNothing);
    await _key(tester, _u);
    await _settle(tester);
    expect(find.text('选集'), findsOneWidget, reason: '上键呼回播控');
    await _finish(tester, session);
  });

  testWidgets('308 TV音量紧凑滑杆：六键上下调值不陷焦点、确认静音、返回回设置卡', (tester) async {
    final session = await _pumpPlayer(
      tester,
      detail: DramaDetail(drama('show', title: '测试剧'), _episodes(3)),
      index: 0,
    );
    session.setVolume(80);
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('播放设置'));
    await _settle(tester);
    expect(find.text('音量'), findsOneWidget, reason: '设置卡音量行');
    await tester.tap(find.text('音量'));
    await _settle(tester);
    // 紧凑滑杆落当前值，无旧档位列表；焦点在滑杆单节点。
    expect(find.text('80%'), findsOneWidget, reason: '落当前值');
    expect(find.text('30%'), findsNothing, reason: '无档位列表');
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'tv-player-volume',
      reason: '焦点落滑杆',
    );
    // 浮层贴右下设置区上方，不占屏中/左下。
    expect(tester.getCenter(find.text('80%')).dx, greaterThan(1920 - 500));
    // 上下/左右 ±5 实时生效，焦点恒在滑杆不陷列表。
    await _key(tester, _d);
    expect(session.player.state.volume, 75, reason: '下键-5');
    await _key(tester, _d);
    expect(session.player.state.volume, 70, reason: '下键连调');
    await _key(tester, _u);
    expect(session.player.state.volume, 75, reason: '上键+5');
    await _key(tester, _r);
    expect(session.player.state.volume, 80, reason: '右键+5');
    await _key(tester, _l);
    expect(session.player.state.volume, 75, reason: '左键-5');
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'tv-player-volume',
      reason: '调值不移焦',
    );
    expect(find.text('75%'), findsOneWidget, reason: '百分比同步');
    expect(session.paused, isFalse, reason: '调音量不暂停');
    // 确认静音/恢复。
    await _key(tester, LogicalKeyboardKey.enter);
    expect(session.player.state.volume, 0, reason: '确认静音');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(session.player.state.volume, 75, reason: '确认恢复');
    // 返回关滑杆回设置卡，焦点回音量行；再返回关卡。
    await _key(tester, LogicalKeyboardKey.escape);
    await _settle(tester);
    expect(find.text('片头尾'), findsOneWidget, reason: '回设置卡');
    expect(_focusedTexts(), contains('音量'), reason: '还焦音量行');
    expect(_focusedTexts(), contains('75%'), reason: '行值已刷新');
    await _key(tester, LogicalKeyboardKey.escape);
    await _settle(tester);
    expect(find.text('片头尾'), findsNothing, reason: '关设置卡');
    expect(tester.takeException(), isNull);
    await _finish(tester, session);
  });
}
