import 'dart:async';

import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/detail_cache.dart';
import 'package:duanju_app/detail_cache_service.dart';
import 'package:duanju_app/drama_details.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/playback_session.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_player.dart';
import 'support/fakes.dart';
import 'support/source_fixture.dart';

/// 后台详情可控仓储：SWR/预取走 detailBackground，
/// 前台首开走 detail，两路分开计数与门控。
class _Repo extends FakeRepository {
  final backgroundRequests = <String>[];
  Completer<DramaDetail>? backgroundGate;
  String backgroundFailure = '';
  DramaDetail? backgroundDetail;

  @override
  Future<DramaDetail> detailBackground(Drama drama) async {
    backgroundRequests.add(drama.id);
    if (backgroundFailure.isNotEmpty) throw AppFailure(backgroundFailure);
    final gate = backgroundGate;
    if (gate != null) return gate.future;
    return backgroundDetail ??
        details[drama.id] ??
        DramaDetail(drama, const []);
  }
}

DramaDetail _detail(Drama show, int count, {String idPrefix = 'ep'}) =>
    DramaDetail(show, [
      for (var n = 1; n <= count; n++)
        Episode({'id': '$idPrefix-$n', 'currentEpisode': n}, n),
    ]);

void main() {
  setUpAll(installSourceFixture);
  final show = drama('a', title: '剧甲');

  test('缓存命中秒渲染选集，后台 SWR 无感替换', () async {
    final store = await openStore();
    final repo = _Repo()..backgroundGate = Completer<DramaDetail>();
    await DetailCacheService.forStore(store, repo).putFresh(_detail(show, 10));

    final details = DramaDetails(repo, store, show);
    addTearDown(details.dispose);
    await pumpEventQueue();

    // 后台刷新还挂着，选集已可渲染/起播，不等网络。
    expect(details.seededFromCache, isTrue);
    expect(details.loading, isFalse);
    expect(details.refreshing, isTrue);
    expect(details.episodes, hasLength(10));
    expect(repo.detailRequests, 0);
    expect(repo.backgroundRequests, [show.id]);

    repo.backgroundGate!.complete(_detail(show, 12, idPrefix: 'new'));
    await pumpEventQueue();
    expect(details.episodes, hasLength(12));
    expect(details.episodes.first.id, 'new-1');
    expect(details.refreshing, isFalse);
    expect(details.freshRevision, 1);
    expect(details.error, isNull);
  });

  test('SWR 刷新失败保留缓存选集', () async {
    final store = await openStore();
    final repo = _Repo()..backgroundFailure = '站源超时';
    await DetailCacheService.forStore(store, repo).putFresh(_detail(show, 10));

    final details = DramaDetails(repo, store, show);
    addTearDown(details.dispose);
    await pumpEventQueue();

    expect(details.episodes, hasLength(10));
    expect(details.loading, isFalse);
    expect(details.refreshing, isFalse);
    expect(details.error, contains('站源超时'));
  });

  test('冷启动落盘缓存仍可秒开', () async {
    final store = await openStore();
    final repo = _Repo()..backgroundGate = Completer<DramaDetail>();
    await DetailCacheService.forStore(store, repo).putFresh(_detail(show, 8));

    final restarted = await restartStore(store);
    final details = DramaDetails(repo, restarted, show);
    addTearDown(details.dispose);
    await pumpEventQueue();
    expect(details.seededFromCache, isTrue);
    expect(details.episodes, hasLength(8));
    repo.backgroundGate!.complete(_detail(show, 8));
    await pumpEventQueue();
  });

  test('超过 7 天缓存失效，走正常加载兜底', () async {
    final store = await openStore();
    final repo = _Repo()..details[show.id] = _detail(show, 3);
    final stale = DetailCacheStore(
      store.files,
      store.profile.id,
      now: () => DateTime.now().subtract(const Duration(days: 8)),
    );
    await stale.put(_detail(show, 10));

    final details = DramaDetails(repo, store, show);
    addTearDown(details.dispose);
    await pumpEventQueue();

    expect(details.seededFromCache, isFalse);
    expect(details.episodes, hasLength(3));
    expect(repo.detailRequests, 1);
    expect(repo.backgroundRequests, isEmpty);
  });

  test('每用户最多 24 部，超限淘汰最旧', () async {
    final store = await openStore();
    final cache = DetailCacheStore(store.files, store.profile.id);
    for (var i = 0; i < 25; i++) {
      await cache.put(_detail(drama('d$i'), 2));
    }
    final ids = await cache.cachedDramaIds();
    expect(ids, hasLength(DetailCacheStore.maxEntries));
    expect(ids.first, 'hongguo:d1');
    expect(ids.last, 'hongguo:d24');
    expect(await cache.peek(drama('d0')), isNull);
    expect(await cache.peek(drama('d24')), isNotNull);
  });

  test('多用户缓存隔离，清缓存只清缓存', () async {
    final files = MemoryFiles();
    final store = await openStore(viewerPreferences, null, files);
    expect(store.profile.id, 'viewer');
    final repo = _Repo();
    await DetailCacheService.forStore(store, repo).putFresh(_detail(show, 5));

    expect(files.contents.keys, contains('users/viewer/detailCache.json'));
    expect(
      files.contents.keys,
      isNot(contains('users/default/detailCache.json')),
    );
    final adminCache = DetailCacheStore(files, 'default');
    expect(await adminCache.peek(show), isNull);
    final viewerCache = DetailCacheStore(files, 'viewer');
    expect((await viewerCache.peek(show))?.detail.episodes, hasLength(5));

    await DetailCacheStore.clearAll(files, ['default', 'viewer']);
    expect(await viewerCache.peek(show), isNull);
    expect(
      files.contents.keys,
      isNot(contains('users/viewer/detailCache.json')),
    );
    // 历史等真实记录文件不受清缓存影响（此处无历史文件
    // 被删的断言以 users.json 仍在为准）。
    expect(files.contents.keys, contains('users.json'));
  });

  test('预取队列并发 2、FIFO、大卡片插队首、不丢弃', () async {
    final gates = <String, Completer<DramaDetail>>{};
    final started = <String>[];
    final queue = DetailPrefetchQueue(
      serialSource: (_) => false,
      fetch: (drama) {
        started.add(drama.id);
        return (gates[drama.id] = Completer<DramaDetail>()).future;
      },
    );
    Drama d(String id) => drama(id);
    final futures = [
      queue.enqueue(d('a')),
      queue.enqueue(d('b')),
      queue.enqueue(d('c')),
      queue.enqueue(d('d')),
    ];
    expect(started, ['hongguo:a', 'hongguo:b']);
    expect(queue.queuedDramaIds, ['hongguo:c', 'hongguo:d']);

    // 继续观看大卡片插队首；重复入队去重不丢弃。
    final big = queue.enqueue(d('big'), front: true);
    expect(queue.enqueue(d('c')), same(futures[2]));
    expect(queue.queuedDramaIds, ['hongguo:big', 'hongguo:c', 'hongguo:d']);

    gates['hongguo:a']!.complete(_detail(d('a'), 1));
    await pumpEventQueue();
    expect(started.last, 'hongguo:big');
    for (final id in ['hongguo:b', 'hongguo:big', 'hongguo:c', 'hongguo:d']) {
      gates[id]!.complete(_detail(d(id.split(':').last), 1));
      await pumpEventQueue();
    }
    await Future.wait([...futures, big]);
    expect(queue.pendingCount, 0);
    expect(queue.runningCount, 0);
  });

  test('Python 同站预取串行，不并发打同实例', () async {
    final gates = <String, Completer<DramaDetail>>{};
    final started = <String>[];
    final queue = DetailPrefetchQueue(
      serialSource: (source) => source == 'py',
      fetch: (drama) {
        started.add(drama.id);
        return (gates[drama.id] = Completer<DramaDetail>()).future;
      },
    );
    final p1 = drama('p1', source: 'py');
    final p2 = drama('p2', source: 'py');
    final x1 = drama('x1');
    final futures = [queue.enqueue(p1), queue.enqueue(p2), queue.enqueue(x1)];
    // p2 与 p1 同实例串行等待，x1 越过先跑（并发 2）。
    expect(started, [p1.id, x1.id]);
    gates[x1.id]!.complete(_detail(x1, 1));
    await pumpEventQueue();
    // 空槽也不并发打同实例。
    expect(started, [p1.id, x1.id]);
    gates[p1.id]!.complete(_detail(p1, 1));
    await pumpEventQueue();
    expect(started, [p1.id, x1.id, p2.id]);
    gates[p2.id]!.complete(_detail(p2, 1));
    await Future.wait(futures);
  });

  test('继续观看预取名单大卡片先行，缓存新时跳过重拉', () async {
    final store = await openStore();
    final repo = _Repo();
    final entries = [
      for (final id in ['big', 'n1', 'n2']) watching(drama(id), episode: 2),
    ];
    for (final entry in entries) {
      repo.details[entry.drama.id] = _detail(entry.drama, 4);
    }
    final service = DetailCacheService.forStore(store, repo);
    service.prefetchContinue(entries);
    await pumpEventQueue();
    expect(repo.backgroundRequests.first, 'hongguo:big');
    expect(repo.backgroundRequests, hasLength(3));
    expect(
      (await service.peek(entries.first.drama))?.detail.episodes,
      hasLength(4),
    );

    // 6 小时内缓存还新：重复进首页不整排重刷。
    service.prefetchContinue(entries);
    await pumpEventQueue();
    expect(repo.backgroundRequests, hasLength(3));
  });

  test('继续观看预取受预加载开关管：关不打站源，开了恢复', () async {
    final store = await openStore();
    final repo = _Repo();
    final entries = [watching(drama('big'), episode: 2)];
    repo.details['hongguo:big'] = _detail(entries.first.drama, 4);
    final service = DetailCacheService.forStore(store, repo);

    await store.updatePlaybackPreferences((p) => p.copyWith(preload: false));
    service.prefetchContinue(entries);
    await pumpEventQueue();
    expect(repo.backgroundRequests, isEmpty);

    await store.updatePlaybackPreferences((p) => p.copyWith(preload: true));
    service.prefetchContinue(entries);
    await pumpEventQueue();
    expect(repo.backgroundRequests, ['hongguo:big']);
  });

  test('SWR 新表同步会话，过期 id 解析中自动重试', () async {
    final store = await openStore();
    final repo = _ResolveRepo();
    final session = PlaybackSession(
      repository: repo,
      store: store,
      detail: _detail(show, 3, idPrefix: 'old'),
      player: FakePlayer(),
      index: 0,
    );
    addTearDown(session.dispose);
    unawaited(session.play(0, position: 30));
    await pumpEventQueue();
    expect(repo.resolveIds, ['old-1']);
    expect(session.loading, isTrue);

    // 缓存 id 过期：新表同集 id 已变，自动用新 id 重试。
    session.syncRefreshedDetail(_detail(show, 3, idPrefix: 'new'));
    await pumpEventQueue();
    expect(repo.resolveIds, ['old-1', 'new-1']);
    expect(session.detail.episodes.first.id, 'new-1');
    repo.gates['new-1']!.complete(
      const PlaybackPlan(url: 'https://media.test/new.m3u8', session: 's1'),
    );
    await pumpEventQueue();
    // 旧解析迟到失败不覆盖新结果。
    repo.gates['old-1']!.completeError(AppFailure('过期 id'));
    await pumpEventQueue();
    expect(session.error, isNull);
  });
}

class _ResolveRepo extends FakeRepository {
  final resolveIds = <String>[];
  final gates = <String, Completer<PlaybackPlan>>{};

  @override
  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) {
    resolveIds.add(episode.id);
    return (gates[episode.id] = Completer<PlaybackPlan>()).future;
  }
}
