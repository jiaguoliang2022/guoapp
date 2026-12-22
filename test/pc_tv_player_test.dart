import 'package:duanju_app/models.dart';
import 'package:duanju_app/playback_session.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/player/episode_order.dart';
import 'package:duanju_app/ui/player/playback_handle.dart';
import 'package:duanju_app/ui/player/playback_page.dart';
import 'package:duanju_app/ui/player/player_page.dart';
import 'package:duanju_app/ui/player/television_player_page.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_player.dart';
import 'support/fakes.dart';

/// PC A 方案批3播放面：window+pcTvLayout 走 TV 版式骨架
/// （顶栏标题投屏/右侧弹幕/中央三键/底栏/贴底进度），
/// PC 双模：鼠标移动显播控静止隐、单击只显隐不暂停、空格
/// 暂停、左右键播控显移焦隐快进快退、F 全屏、M 静音、
/// 滚轮音量、右键菜单、Esc 先关面板/退全屏再退页。
/// 真实 TelevisionPlayerPage(pcMode) / PlaybackPage 页面验证。
class _Repository extends FakeRepository {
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
      quality: 720,
      qualities: const [720],
    );
  }
}

List<Episode> _episodes(int count) => [
  for (var number = 1; number <= count; number++)
    Episode({'currentEpisode': number}, number),
];

class _Rig {
  _Rig(this.session, this.player, this.fullscreen);
  final PlaybackSession session;
  final FakePlayer player;
  final List<bool> fullscreen;
}

Future<_Rig> _pumpPcPlayer(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final store = await openStore();
  final player = FakePlayer();
  final session = PlaybackSession(
    repository: _Repository(),
    store: store,
    detail: DramaDetail(drama('show', title: '测试剧'), _episodes(5)),
    player: player,
    index: 1,
  );
  addTearDown(session.dispose);
  final fullscreen = <bool>[];
  final navigator = GlobalKey<NavigatorState>();
  await tester.pumpWidget(
    MaterialApp(
      navigatorKey: navigator,
      home: const Scaffold(body: Text('详情页')),
    ),
  );
  navigator.currentState!.push(
    MaterialPageRoute<void>(
      builder: (_) => TelevisionPlayerPage(
        handle: PlaybackHandle.forSession(session),
        onMiniWindow: () {},
        pcMode: true,
        onPcFullscreenChanged: fullscreen.add,
      ),
    ),
  );
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(tester.takeException(), isNull);
  expect(session.ready, isTrue);
  player.progress(
    const Duration(seconds: 30),
    duration: const Duration(seconds: 600),
  );
  await tester.pump();
  return _Rig(session, player, fullscreen);
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
}

bool _controlsVisible(WidgetTester tester) =>
    find.bySemanticsLabel('播放设置').hitTestable().evaluate().isNotEmpty;

Future<void> _mouseMove(WidgetTester tester, Offset to) async {
  final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await gesture.addPointer(location: to - const Offset(40, 0));
  await gesture.moveTo(to);
  await tester.pump();
  await gesture.removePointer();
  await tester.pump();
}

Future<void> _mouseTap(WidgetTester tester, Offset at) async {
  final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await gesture.addPointer(location: at);
  await gesture.down(at);
  await tester.pump(const Duration(milliseconds: 30));
  await gesture.up();
  await gesture.removePointer();
  // 等双击窗口过完单击才触发显隐。
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> _finish(WidgetTester tester, _Rig rig) async {
  await tester.pumpWidget(const SizedBox.shrink());
  rig.session.dispose();
  await tester.pump();
}

void main() {
  tearDown(EpisodeOrder.reset);

  testWidgets(
    'PC播控显隐/单击不暂停/空格暂停/左右键显移焦隐快进快退',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      final rig = await _pumpPcPlayer(tester);
      // TV 骨架齐：顶栏标题、右侧弹、中央三键、底栏各钮。
      expect(find.textContaining('测试剧'), findsOneWidget);
      expect(find.text('弹'), findsOneWidget);
      for (final label in [
        '上一集',
        '暂停',
        '下一集',
        '倍速',
        '清晰度',
        '选集',
        '听剧',
        '小窗播放',
        '播放设置',
        '沉浸观看，隐藏播控',
      ]) {
        expect(find.bySemanticsLabel(label), findsOneWidget, reason: label);
      }
      expect(_controlsVisible(tester), isTrue);
      expect(rig.session.paused, isFalse);

      // 鼠标静止自动隐，移动再显（不暂停）。
      await tester.pump(const Duration(seconds: 3));
      expect(_controlsVisible(tester), isFalse, reason: '静止隐播控');
      await _mouseMove(tester, const Offset(300, 200));
      expect(_controlsVisible(tester), isTrue, reason: '移动显播控');
      expect(rig.session.paused, isFalse);

      // 单击画面只显隐不暂停。
      await _mouseTap(tester, const Offset(200, 300));
      expect(_controlsVisible(tester), isFalse, reason: '单击藏播控');
      expect(rig.session.paused, isFalse, reason: '单击不暂停');
      await _mouseTap(tester, const Offset(200, 300));
      expect(_controlsVisible(tester), isTrue, reason: '再单击显播控');
      expect(rig.session.paused, isFalse);

      // 空格暂停/继续（焦点在中央播放钮上也暂停不激活钮）。
      await _key(tester, LogicalKeyboardKey.space);
      expect(rig.session.paused, isTrue, reason: '空格暂停');
      expect(_controlsVisible(tester), isTrue);
      await _key(tester, LogicalKeyboardKey.space);
      expect(rig.session.paused, isFalse, reason: '空格继续');

      // 播控显：右键移焦到下一集，不快进。
      final seeksBefore = rig.player.seeks.length;
      await _key(tester, LogicalKeyboardKey.arrowRight);
      await _settle(tester);
      final focus = FocusManager.instance.primaryFocus;
      expect(focus, isNotNull);
      final distance =
          (focus!.rect.center - tester.getCenter(find.bySemanticsLabel('下一集')))
              .distance;
      expect(distance, lessThan(42), reason: '右键移焦下一集');
      expect(rig.player.seeks.length, seeksBefore, reason: '显时右键不快进');

      // 播控隐：右键快进 10 秒、左键快退 10 秒，不呼出播控。
      await tester.pump(const Duration(seconds: 3));
      expect(_controlsVisible(tester), isFalse);
      await _key(tester, LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 700));
      expect(rig.player.seeks.last, const Duration(seconds: 40));
      expect(_controlsVisible(tester), isFalse, reason: '快进不呼播控');
      await _key(tester, LogicalKeyboardKey.arrowLeft);
      await tester.pump(const Duration(milliseconds: 700));
      expect(rig.player.seeks.last, const Duration(seconds: 30));

      // PC 播控隐藏时上键调音量（快捷键表口径），不呼播控不暂停。
      rig.session.setVolume(80);
      await tester.pump();
      final volumeBefore = rig.player.state.volume;
      await _key(tester, LogicalKeyboardKey.arrowUp);
      await _settle(tester);
      expect(rig.player.state.volume, greaterThan(volumeBefore));
      expect(_controlsVisible(tester), isFalse);
      expect(rig.session.paused, isFalse);
      await _finish(tester, rig);
    },
  );

  testWidgets(
    'PC Esc先关面板/设置卡、F全屏Esc退全屏再退页，M静音滚轮音量右键菜单',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      final rig = await _pumpPcPlayer(tester);

      // M 静音/恢复。
      rig.session.setVolume(80);
      await tester.pump();
      final volume = rig.player.state.volume;
      expect(volume, greaterThan(0));
      await _key(tester, LogicalKeyboardKey.keyM);
      expect(rig.player.state.volume, 0, reason: 'M 静音');
      await _key(tester, LogicalKeyboardKey.keyM);
      expect(rig.player.state.volume, volume, reason: 'M 恢复');

      // 滚轮向上音量 +5。
      await tester.sendEventToBinding(
        const PointerScrollEvent(
          position: Offset(300, 300),
          scrollDelta: Offset(0, -120),
        ),
      );
      await tester.pump();
      expect(rig.player.state.volume, volume + 5, reason: '滚轮音量');

      // 右键菜单复用动作：选全屏进全屏。
      final gesture = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await gesture.addPointer(location: const Offset(300, 300));
      await gesture.down(const Offset(300, 300));
      await tester.pump(const Duration(milliseconds: 30));
      await gesture.up();
      await gesture.removePointer();
      await _settle(tester);
      expect(find.text('全屏'), findsOneWidget, reason: '右键菜单');
      expect(find.text('选集'), findsWidgets);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text('全屏'));
      await tester.pump(const Duration(milliseconds: 800));
      expect(rig.fullscreen, [true], reason: '右键菜单全屏');

      // Esc 先退全屏不退页，再 Esc 退页。
      await _key(tester, LogicalKeyboardKey.escape);
      await _settle(tester);
      expect(rig.fullscreen, [true, false]);
      expect(find.byType(TelevisionPlayerPage), findsOneWidget);

      // 选集面板开着 Esc 先关面板。
      await tester.tap(find.text('选集').first);
      await _settle(tester);
      expect(find.text('5'), findsOneWidget, reason: '选集面板开');
      await _key(tester, LogicalKeyboardKey.escape);
      await _settle(tester);
      expect(find.text('5'), findsNothing, reason: 'Esc 关面板');
      expect(find.byType(TelevisionPlayerPage), findsOneWidget);

      // 设置卡开着 Esc 先关卡；F 进全屏、Esc 退全屏、Esc 退页。
      await tester.tap(find.bySemanticsLabel('播放设置'));
      await _settle(tester);
      expect(find.text('片头尾'), findsOneWidget, reason: '设置卡开');
      await _key(tester, LogicalKeyboardKey.escape);
      await _settle(tester);
      expect(find.text('片头尾'), findsNothing, reason: 'Esc 关设置卡');
      await _key(tester, LogicalKeyboardKey.keyF);
      await _settle(tester);
      expect(rig.fullscreen, [true, false, true], reason: 'F 全屏');
      await _key(tester, LogicalKeyboardKey.escape);
      await _settle(tester);
      expect(rig.fullscreen, [true, false, true, false]);
      expect(find.byType(TelevisionPlayerPage), findsOneWidget);
      await _key(tester, LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 800));
      expect(find.byType(TelevisionPlayerPage), findsNothing, reason: 'Esc 退页');
      expect(find.text('详情页'), findsOneWidget);
      await _finish(tester, rig);
    },
  );

  testWidgets(
    'PlaybackPage window+pcTvLayout走TV骨架，旧形态回PlayerPage',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final store = await openStore();
      final session = PlaybackSession(
        repository: _Repository(),
        store: store,
        detail: DramaDetail(drama('show', title: '测试剧'), _episodes(5)),
        player: FakePlayer(),
        index: 0,
      );
      addTearDown(session.dispose);
      final handle = PlaybackHandle.forSession(session);

      await tester.pumpWidget(
        MaterialApp(
          home: AppScope(
            repository: _Repository(),
            formFactor: FormFactor.window,
            pcTvLayout: true,
            child: PlaybackPage(store: store, handle: handle),
          ),
        ),
      );
      await _settle(tester);
      expect(find.byType(TelevisionPlayerPage), findsOneWidget);
      expect(find.byType(PlayerPage), findsNothing);
      expect(find.bySemanticsLabel('沉浸观看，隐藏播控'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 旧形态保险开关：pcTvLayout=false 回旧 PC 播放面。
      await tester.pumpWidget(
        MaterialApp(
          home: AppScope(
            repository: _Repository(),
            formFactor: FormFactor.window,
            child: PlaybackPage(store: store, handle: handle),
          ),
        ),
      );
      await _settle(tester);
      expect(find.byType(PlayerPage), findsOneWidget);
      expect(find.byType(TelevisionPlayerPage), findsNothing);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      session.dispose();
      await tester.pump();
    },
  );

  test('308 浮层锚定钳制与竖滑杆换算', () {
    // 来源钮在右下：96 宽卡中心对齐钮中心，不再贴左下。
    expect(
      anchoredPopoverLeft(
        screenWidth: 1280,
        inset: 40,
        cardWidth: 96,
        originCenterX: 1100,
        alignRight: true,
      ),
      1052,
    );
    // 钮贴右缘时钳进边距，卡不溢出屏外。
    expect(
      anchoredPopoverLeft(
        screenWidth: 1280,
        inset: 40,
        cardWidth: 248,
        originCenterX: 1270,
      ),
      1280 - 40 - 248,
    );
    // 钮贴左缘同理；位置未知按 alignRight 贴边兜底。
    expect(
      anchoredPopoverLeft(
        screenWidth: 1280,
        inset: 40,
        cardWidth: 248,
        originCenterX: 60,
      ),
      40,
    );
    expect(
      anchoredPopoverLeft(
        screenWidth: 1280,
        inset: 40,
        cardWidth: 96,
        alignRight: true,
      ),
      1280 - 40 - 96,
    );
    // 滑杆顶=max、底=0、中点一半，增强上限 200 同理。
    expect(volumeFromSliderDy(dy: 0, height: 132, max: 100), 100);
    expect(volumeFromSliderDy(dy: 132, height: 132, max: 100), 0);
    expect(volumeFromSliderDy(dy: 66, height: 132, max: 200), 100);
    expect(volumeFromSliderDy(dy: -20, height: 132, max: 100), 100);
    expect(volumeFromSliderDy(dy: 200, height: 132, max: 100), 0);
  });

  testWidgets(
    '308 PC音量钮上方紧凑竖滑杆：锚定/滚轮±5/拖/静音/Esc/点外关',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      final rig = await _pumpPcPlayer(tester);
      rig.session.setVolume(80);
      // FakePlayer 不发音量流，鼠标移动触发重建刷新钮标签
      // （真机靠 player 音量流 StreamBuilder 刷新）。
      await _mouseMove(tester, const Offset(300, 200));
      final button = find.bySemanticsLabel('音量 80%');
      expect(button, findsOneWidget);
      final buttonCenter = tester.getCenter(button);
      await tester.tap(button);
      await _settle(tester);
      // 紧凑滑杆落当前值，无旧档位面板（30%/50% 档位文案）。
      expect(find.text('80%'), findsOneWidget, reason: '百分比落当前值');
      expect(find.text('30%'), findsNothing, reason: '无档位面板');
      expect(find.text('50%'), findsNothing, reason: '无档位面板');
      final percentCenter = tester.getCenter(find.text('80%'));
      expect(
        (percentCenter.dx - buttonCenter.dx).abs(),
        lessThan(48),
        reason: '浮层锚定音量钮上方，不脱节到左下',
      );
      expect(percentCenter.dy, lessThan(buttonCenter.dy - 100));
      expect(rig.session.paused, isFalse, reason: '开浮层不暂停');

      // 浮层上滚轮 +5（指针保持在浮层上，移开会触发
      // MouseRegion onExit 清 _pcOverCard，与真机一致）。
      final hover = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await hover.addPointer(location: percentCenter - const Offset(40, 0));
      await hover.moveTo(percentCenter);
      await tester.pump();
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: percentCenter,
          scrollDelta: const Offset(0, -120),
        ),
      );
      await tester.pump();
      await hover.removePointer();
      await tester.pump();
      expect(rig.player.state.volume, 85, reason: '浮层滚轮+5');
      expect(find.text('85%'), findsOneWidget);

      // 拖滑杆：中心下拖 33（轨道 132 的四分之一）落 25%。
      final sliderCenter = tester.getCenter(find.bySemanticsLabel('音量'));
      await tester.dragFrom(sliderCenter, const Offset(0, 33));
      await _settle(tester);
      expect(rig.player.state.volume, closeTo(25, 2), reason: '拖滑杆设值');

      // 静音钮切换，恢复拖后音量。
      await tester.tap(find.bySemanticsLabel('静音'));
      await _settle(tester);
      expect(rig.player.state.volume, 0, reason: '静音钮');
      expect(find.text('0%'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('取消静音'));
      await _settle(tester);
      expect(rig.player.state.volume, closeTo(25, 2), reason: '取消静音恢复');

      // Esc 关浮层不退页不暂停；再开后点画面外关，单击不暂停。
      final settled = rig.player.state.volume.round();
      await _key(tester, LogicalKeyboardKey.escape);
      await _settle(tester);
      expect(find.text('$settled%'), findsNothing, reason: 'Esc 关浮层');
      expect(find.byType(TelevisionPlayerPage), findsOneWidget);
      expect(rig.session.paused, isFalse);
      await tester.tap(find.bySemanticsLabel('音量 $settled%'));
      await _settle(tester);
      expect(find.text('$settled%'), findsOneWidget, reason: '再开浮层');
      await _mouseTap(tester, const Offset(200, 300));
      expect(find.text('$settled%'), findsNothing, reason: '点外关浮层');
      expect(rig.session.paused, isFalse, reason: '单击不暂停定版');

      // 倍速直开浮层贴倍速钮收窄，再点钮关。
      await tester.tap(find.text('1.0x'));
      await _settle(tester);
      expect(find.textContaining('自定义'), findsOneWidget, reason: '倍速浮层');
      expect(
        tester.getTopLeft(find.textContaining('自定义')).dx,
        lessThan(300),
        reason: '倍速浮层锚定左下钮且收窄',
      );
      await tester.tap(find.text('1.0x'));
      await _settle(tester);
      expect(find.textContaining('自定义'), findsNothing, reason: '再点钮关');

      // 设置卡开着点底栏倍速钮：直开锚倍速钮且清设置卡，
      // Esc 关菜单不跳回设置卡。
      await tester.tap(find.bySemanticsLabel('播放设置'));
      await _settle(tester);
      expect(find.text('片头尾'), findsOneWidget, reason: '设置卡开');
      await tester.tap(find.text('1.0x'));
      await _settle(tester);
      expect(find.textContaining('自定义'), findsOneWidget, reason: '直开倍速');
      expect(find.text('片头尾'), findsNothing, reason: '设置卡已清');
      expect(
        tester.getTopLeft(find.textContaining('自定义')).dx,
        lessThan(300),
        reason: '锚倍速钮不锚设置钮',
      );
      await _key(tester, LogicalKeyboardKey.escape);
      await _settle(tester);
      expect(find.textContaining('自定义'), findsNothing, reason: 'Esc 关倍速');
      expect(find.text('片头尾'), findsNothing, reason: '不跳回设置卡');
      expect(tester.takeException(), isNull);
      await _finish(tester, rig);
    },
  );
}
