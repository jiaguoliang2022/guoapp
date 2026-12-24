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

void main() {
  tearDown(EpisodeOrder.reset);

  testWidgets('312 TV OK纯暂停，上下/菜单键呼菜单，菜单显返回只关菜单', (tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = await openStore();
    final player = FakePlayer();
    final session = PlaybackSession(
      repository: _Repository(),
      store: store,
      detail: DramaDetail(drama('show', title: '测试剧'), [
        for (var n = 1; n <= 5; n++) Episode({'currentEpisode': n}, n),
      ]),
      player: player,
      index: 1,
    );
    addTearDown(session.dispose);
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        home: const Scaffold(body: Text('详情页')),
      ),
    );
    navigator.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) =>
            TelevisionPlayerPage(handle: PlaybackHandle.forSession(session)),
      ),
    );
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(session.ready, isTrue);
    player.progress(
      const Duration(seconds: 30),
      duration: const Duration(seconds: 600),
    );
    await tester.pump();

    bool menuHit() =>
        find.bySemanticsLabel('播放设置').hitTestable().evaluate().isNotEmpty;
    Future<void> key(LogicalKeyboardKey k) async {
      await tester.sendKeyEvent(k);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
    }

    // 菜单自动藏后 OK 纯暂停：只中心图标，底栏不可达。
    await tester.pump(const Duration(seconds: 9));
    expect(menuHit(), isFalse, reason: '菜单已自动藏');
    await key(LogicalKeyboardKey.enter);
    expect(session.paused, isTrue, reason: 'OK暂停');
    expect(find.byKey(const Key('tv-paused-center-only')), findsOneWidget);
    expect(menuHit(), isFalse, reason: '纯暂停不出底部菜单');

    // 左右仍快进退且不呼菜单，仍纯暂停。
    await key(LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(milliseconds: 700));
    expect(player.seeks.last, const Duration(seconds: 40));
    expect(menuHit(), isFalse, reason: '右键快进不呼菜单');
    expect(find.byKey(const Key('tv-paused-center-only')), findsOneWidget);

    // 下键呼全菜单且不继续播放，中心图标消失。
    await key(LogicalKeyboardKey.arrowDown);
    expect(menuHit(), isTrue, reason: '下键呼全菜单');
    expect(session.paused, isTrue, reason: '呼菜单不继续');
    expect(find.byKey(const Key('tv-paused-center-only')), findsNothing);

    // 菜单显着焦点在播放钮 OK 继续，再 OK 纯暂停藏菜单。
    await key(LogicalKeyboardKey.enter);
    expect(session.paused, isFalse, reason: 'OK继续');
    await key(LogicalKeyboardKey.enter);
    expect(session.paused, isTrue, reason: '再OK暂停');
    expect(menuHit(), isFalse, reason: '菜单显着暂停也纯暂停');
    expect(find.byKey(const Key('tv-paused-center-only')), findsOneWidget);

    // 菜单键呼全菜单落下一集附近，不继续播放。
    await key(LogicalKeyboardKey.contextMenu);
    expect(menuHit(), isTrue, reason: '菜单键呼全菜单');
    expect(session.paused, isTrue);

    // 上键方向呼菜单路径同类：先OK继续+纯暂停，再上键呼菜单。
    await key(LogicalKeyboardKey.arrowLeft); // 下一集->播放钮
    await key(LogicalKeyboardKey.enter);
    expect(session.paused, isFalse);
    await key(LogicalKeyboardKey.enter);
    expect(menuHit(), isFalse);
    await key(LogicalKeyboardKey.arrowUp);
    expect(menuHit(), isTrue, reason: '上键呼全菜单');
    expect(session.paused, isTrue);

    // 菜单显着(暂停)按返回(Esc): 只关菜单回中心图标, 不回详情。
    expect(menuHit(), isTrue);
    await key(LogicalKeyboardKey.escape);
    expect(menuHit(), isFalse, reason: '返回只关菜单');
    expect(find.byKey(const Key('tv-paused-center-only')), findsOneWidget);
    expect(find.text('详情页'), findsNothing, reason: '未退回详情');
    expect(session.paused, isTrue, reason: '关菜单不继续播放');

    // 下键再呼菜单, 系统返回同样只关菜单不退页。
    await key(LogicalKeyboardKey.arrowDown);
    expect(menuHit(), isTrue);
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(menuHit(), isFalse, reason: '系统返回只关菜单');
    expect(find.text('详情页'), findsNothing, reason: '系统返回未退页');

    // 菜单藏着再按系统返回: 退回详情。
    await tester.binding.handlePopRoute();
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('详情页'), findsOneWidget, reason: '菜单藏着返回退详情');

    await tester.pumpWidget(const SizedBox.shrink());
    session.dispose();
    await tester.pump();
  });
}
