import 'dart:ui' show AppLifecycleState;

import 'package:duanju_app/background_playback.dart';
import 'package:duanju_app/desktop_window_visibility.dart';
import 'package:duanju_app/local_store.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/playback_session.dart';
import 'package:duanju_app/ui/player/playback_handle.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart' show MethodCall;
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_player.dart';
import 'support/fakes.dart';

class _TestRepository extends FakeRepository {
  var _nextSession = 0;

  @override
  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) async {
    _nextSession++;
    return PlaybackPlan(
      url: 'https://media.test/$_nextSession.m3u8',
      decryptedUrl: 'https://media.test/$_nextSession.m3u8?decrypt=1',
      session: 'session-$_nextSession',
      routeIndex: 0,
      routeCount: 1,
      quality: 1080,
      qualities: const [1080],
    );
  }
}

Future<(PlaybackHandle, FakePlayer)> _createHandle(
  LocalStore store, {
  required String id,
  List<int> episodeNumbers = const [1, 2, 3],
  int index = 0,
}) async {
  final player = FakePlayer();
  final show = drama(id, title: id, episodes: episodeNumbers.length);
  final detail = DramaDetail(show, [
    for (final number in episodeNumbers)
      Episode({'id': '$id-$number', 'episode': number}, number),
  ]);
  final session = PlaybackSession(
    repository: _TestRepository(),
    store: store,
    detail: detail,
    player: player,
    index: index,
    autoplay: true,
  );
  await pumpEventQueue();
  return (PlaybackHandle.forSession(session), player);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'dock marks session docked and take restores without disposing',
    () async {
      final store = await openStore();
      final controller = BackgroundPlaybackController();
      addTearDown(controller.dispose);
      final (handle, player) = await _createHandle(store, id: 'alpha');
      addTearDown(handle.dispose);

      controller.dock(handle);
      expect(controller.active, isTrue);
      expect(controller.session, same(handle.session));
      expect(handle.session.docked, isTrue);
      expect(player.disposed, isFalse);

      final restored = controller.take();
      expect(restored, same(handle));
      expect(controller.active, isFalse);
      expect(handle.session.docked, isFalse);
      expect(player.disposed, isFalse);
    },
  );

  test(
    'takeMatching checks drama id, episode count and episode number',
    () async {
      final store = await openStore();
      final controller = BackgroundPlaybackController();
      addTearDown(controller.dispose);
      final (handle, _) = await _createHandle(
        store,
        id: 'alpha',
        episodeNumbers: const [5, 6],
      );
      addTearDown(handle.dispose);

      controller.dock(handle);
      expect(
        controller.takeMatching(
          'hongguo:alpha',
          episodeCount: 10,
          index: 0,
          episodeNumber: 1,
        ),
        isNull,
      );
      expect(
        controller.takeMatching(
          'hongguo:alpha',
          episodeCount: 2,
          index: 0,
          episodeNumber: 1,
        ),
        isNull,
      );
      expect(controller.active, isTrue);

      final matched = controller.takeMatching(
        'hongguo:alpha',
        episodeCount: 2,
        index: 0,
        episodeNumber: 5,
      );
      expect(matched, same(handle));
      expect(controller.active, isFalse);
    },
  );

  test('docking a new handle disposes the previous handle', () async {
    final store = await openStore();
    final controller = BackgroundPlaybackController();
    addTearDown(controller.dispose);
    final (first, firstPlayer) = await _createHandle(store, id: 'first');
    final (second, secondPlayer) = await _createHandle(store, id: 'second');

    controller.dock(first);
    controller.dock(second);
    await pumpEventQueue();

    expect(firstPlayer.disposed, isTrue);
    expect(secondPlayer.disposed, isFalse);
    expect(controller.session, same(second.session));
  });

  test(
    'app lifecycle pauses docked session unless listenMode is enabled',
    () async {
      final store = await openStore();
      final controller = BackgroundPlaybackController();
      addTearDown(controller.dispose);
      final (handle, _) = await _createHandle(store, id: 'alpha');

      controller.dock(handle);
      expect(handle.session.paused, isFalse);

      controller.syncAppLifecycle(AppLifecycleState.paused);
      expect(handle.session.paused, isTrue);

      controller.syncAppLifecycle(AppLifecycleState.resumed);
      await store.setPlaybackPreferences(
        store.playbackPreferences.copyWith(listenMode: true),
      );
      handle.session.setPlaying(true);
      expect(handle.session.paused, isFalse);

      controller.syncAppLifecycle(AppLifecycleState.paused);
      expect(handle.session.paused, isFalse);
    },
  );

  test(
    'syncEnvironment stops docked playback on lock or television mode',
    () async {
      final store = await openStore();
      final controller = BackgroundPlaybackController();
      addTearDown(controller.dispose);

      final (first, firstPlayer) = await _createHandle(store, id: 'locked');
      controller.dock(first);
      controller.syncEnvironment(
        locked: true,
        television: false,
        profileEpoch: store.profileEpoch,
        listenMode: true,
      );
      await pumpEventQueue();
      expect(controller.active, isFalse);
      expect(firstPlayer.disposed, isTrue);

      final (second, secondPlayer) = await _createHandle(store, id: 'tv');
      controller.dock(second);
      controller.syncEnvironment(
        locked: false,
        television: true,
        profileEpoch: store.profileEpoch,
        listenMode: true,
      );
      await pumpEventQueue();
      expect(controller.active, isFalse);
      expect(secondPlayer.disposed, isTrue);
    },
  );

  test(
    'syncEnvironment stops docked playback when listenMode is off, '
    'except explicit listen sessions',
    () async {
      final store = await openStore();
      final controller = BackgroundPlaybackController();
      addTearDown(controller.dispose);

      final (normal, normalPlayer) = await _createHandle(store, id: 'normal');
      controller.dock(normal);
      controller.syncEnvironment(
        locked: false,
        television: false,
        profileEpoch: store.profileEpoch,
        listenMode: false,
      );
      await pumpEventQueue();
      expect(controller.active, isFalse);
      expect(normalPlayer.disposed, isTrue);

      // 听剧页显式进入的听剧会话不受全局开关影响。
      final (listen, listenPlayer) = await _createHandle(store, id: 'listen');
      listen.session.setListenOnly(true);
      controller.dock(listen);
      controller.syncEnvironment(
        locked: false,
        television: false,
        profileEpoch: store.profileEpoch,
        listenMode: false,
      );
      await pumpEventQueue();
      expect(controller.active, isTrue);
      expect(listenPlayer.disposed, isFalse);
      controller.stop();
    },
  );

  test('shouldDockOnExit gates returning to detail on listenMode', () {
    bool dock({
      bool listenMode = false,
      bool returnHandleOnExit = false,
      bool paused = false,
      bool hasError = false,
      bool television = false,
      bool usable = true,
      bool locked = false,
      bool forceDispose = false,
    }) => shouldDockOnExit(
      listenMode: listenMode,
      returnHandleOnExit: returnHandleOnExit,
      paused: paused,
      hasError: hasError,
      television: television,
      usable: usable,
      locked: locked,
      forceDispose: forceDispose,
    );

    // 默认关：播放中返回详情页也停止，不停靠续播；
    // 从停靠小条取回再返回同样不重新停靠。
    expect(dock(), isFalse);
    expect(dock(returnHandleOnExit: true), isFalse);
    expect(dock(returnHandleOnExit: true, paused: true), isFalse);

    // 开：播放中返回停靠续播；暂停/报错不新停靠，
    // 但从小条取回的会话交还停靠（含暂停态）。
    expect(dock(listenMode: true), isTrue);
    expect(dock(listenMode: true, paused: true), isFalse);
    expect(dock(listenMode: true, hasError: true), isFalse);
    expect(
      dock(listenMode: true, returnHandleOnExit: true, paused: true),
      isTrue,
    );

    // 安全闸：电视、锁定、会话失效、显式关闭都不停靠。
    expect(dock(listenMode: true, television: true), isFalse);
    expect(dock(listenMode: true, locked: true), isFalse);
    expect(dock(listenMode: true, usable: false), isFalse);
    expect(dock(listenMode: true, forceDispose: true), isFalse);
  });

  test(
    'desktop hidden lifecycle pauses only when the window is actually hidden',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        desktopWindowVisible.value = true;
      });
      final store = await openStore();
      final controller = BackgroundPlaybackController();
      addTearDown(controller.dispose);
      final (handle, _) = await _createHandle(store, id: 'alpha');
      controller.dock(handle);

      handleDesktopWindowVisibilityCall(
        const MethodCall('windowVisibilityChanged', true),
      );
      controller.syncAppLifecycle(AppLifecycleState.hidden);
      expect(handle.session.paused, isFalse);
      expect(desktopAppVisible(AppLifecycleState.hidden), isTrue);

      handleDesktopWindowVisibilityCall(
        const MethodCall('windowVisibilityChanged', false),
      );
      controller.syncAppLifecycle(AppLifecycleState.hidden);
      expect(handle.session.paused, isTrue);
      expect(desktopAppVisible(AppLifecycleState.hidden), isFalse);
    },
  );
}
