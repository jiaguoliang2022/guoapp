import 'dart:convert';

import 'package:duanju_app/follow_state.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/sync/record_merge.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// 310 路 B：记录合并引擎。历史同剧取 updatedAt 新者整条、
/// 收藏并集、FollowState known/read 取大、墓碑删/复活、
/// 配置地址空取对方、只合管理员、幂等。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final now = DateTime(2026, 12, 23, 12);
  final show = drama('1', title: '剧一');

  WatchEntry entry(int episode, DateTime at, {Drama? of}) => WatchEntry(
    drama: of ?? show,
    episode: episode,
    position: 10,
    duration: 100,
    updatedAt: at,
  );

  AdminRecords records({
    List<WatchEntry> history = const [],
    List<Drama> favorites = const [],
    Map<String, FollowState> states = const {},
    Map<String, int> favoriteAt = const {},
    List<RecordTombstone> tombstones = const [],
    String config = '',
  }) => AdminRecords(
    history: history,
    favorites: favorites,
    followStates: states,
    favoriteAt: favoriteAt,
    tombstones: tombstones,
    vodConfigAddress: config,
  );

  String fingerprint(AdminRecords merged) => jsonEncode({
    'history': [for (final e in merged.history) e.toJson()],
    'favorites': [for (final d in merged.favorites) d.toJson()],
    'states': {
      for (final e in merged.followStates.entries) e.key: e.value.toJson(),
    },
    'favoriteAt': merged.favoriteAt,
    'tombstones': [for (final t in merged.tombstones) t.toJson()],
    'config': merged.vodConfigAddress,
  });

  group('mergeAdminRecords pure', () {
    test('episode 1 vs 10: newer whole entry wins both ways', () {
      final old = now.subtract(const Duration(days: 1));
      // 本机第 1 集旧、对方第 10 集新 -> 第 10 集。
      var merged = mergeAdminRecords(
        local: records(history: [entry(1, old)]),
        remote: records(history: [entry(10, now)]),
        now: now,
      );
      expect(merged.history.single.episode, 10);
      // 反过来本机第 10 集新、对方第 1 集旧 -> 仍第 10 集，
      // 旧记录不把进度打回去。
      merged = mergeAdminRecords(
        local: records(history: [entry(10, now)]),
        remote: records(history: [entry(1, old)]),
        now: now,
      );
      expect(merged.history.single.episode, 10);
    });

    test('rewatching an old episode newer wins over episode 10', () {
      // 重看第 3 集（时间最新）对对方旧的第 10 集：
      // 按 updatedAt 整条取新，不按集数取大。
      final merged = mergeAdminRecords(
        local: records(history: [entry(3, now)]),
        remote: records(
          history: [entry(10, now.subtract(const Duration(days: 2)))],
        ),
        now: now,
      );
      expect(merged.history.single.episode, 3);
    });

    test('history tombstone deletes, newer watch revives', () {
      final tombstone = RecordTombstone(
        kind: TombstoneKind.history,
        dramaId: show.id,
        deletedAt: now.subtract(const Duration(hours: 1)),
      );
      // 对方还是删除前的旧记录：墓碑删掉，不复活。
      var merged = mergeAdminRecords(
        local: records(tombstones: [tombstone]),
        remote: records(
          history: [entry(5, now.subtract(const Duration(days: 1)))],
        ),
        now: now,
      );
      expect(merged.history, isEmpty);
      expect(merged.tombstones.single.dramaId, show.id);
      // 删后重看（记录比墓碑新）：复活且墓碑清除。
      merged = mergeAdminRecords(
        local: records(tombstones: [tombstone]),
        remote: records(history: [entry(6, now)]),
        now: now,
      );
      expect(merged.history.single.episode, 6);
      expect(merged.tombstones, isEmpty);
    });

    test('favorite tombstone deletes stale, re-favorite revives', () {
      final deletedAt = now.subtract(const Duration(hours: 1));
      final tombstone = RecordTombstone(
        kind: TombstoneKind.favorite,
        dramaId: show.id,
        deletedAt: deletedAt,
      );
      // 对方收藏是取消前的旧收藏（favoriteAt 更旧/缺失）：删。
      var merged = mergeAdminRecords(
        local: records(tombstones: [tombstone]),
        remote: records(favorites: [show]),
        now: now,
      );
      expect(merged.favorites, isEmpty);
      expect(merged.tombstones, hasLength(1));
      // 取消后重新收藏（favoriteAt 比墓碑新）：复活。
      merged = mergeAdminRecords(
        local: records(
          favorites: [show],
          favoriteAt: {show.id: now.millisecondsSinceEpoch},
        ),
        remote: records(tombstones: [tombstone]),
        now: now,
      );
      expect(merged.favorites.single.id, show.id);
      expect(merged.tombstones, isEmpty);
    });

    test('tombstones older than 90 days are pruned', () {
      final merged = mergeAdminRecords(
        local: records(
          tombstones: [
            RecordTombstone(
              kind: TombstoneKind.history,
              dramaId: show.id,
              deletedAt: now.subtract(const Duration(days: 91)),
            ),
          ],
        ),
        remote: records(
          history: [entry(5, now.subtract(const Duration(days: 100)))],
        ),
        now: now,
      );
      // 过期墓碑不再删记录（保留期取舍，见引擎注释）。
      expect(merged.history.single.episode, 5);
      expect(merged.tombstones, isEmpty);
    });

    test('favorites union, follow known/read take max', () {
      final other = drama('2', title: '剧二');
      final merged = mergeAdminRecords(
        local: records(
          favorites: [show],
          states: {
            show.id: const FollowState(knownEpisodes: 10, readEpisodes: 8),
          },
        ),
        remote: records(
          favorites: [show, other],
          states: {
            show.id: const FollowState(knownEpisodes: 12, readEpisodes: 9),
            other.id: const FollowState(knownEpisodes: 5, readEpisodes: 5),
          },
        ),
        now: now,
      );
      expect(merged.favorites.map((d) => d.id), [show.id, other.id]);
      expect(merged.followStates[show.id]?.knownEpisodes, 12);
      expect(merged.followStates[show.id]?.readEpisodes, 9);
      expect(merged.followStates[other.id]?.knownEpisodes, 5);
    });

    test('config address: empty takes remote, different keeps local', () {
      expect(
        mergeConfigAddress('', 'https://a.example/c.json'),
        'https://a.example/c.json',
      );
      expect(
        mergeConfigAddress(
          'https://local.example/c.json',
          'https://a.example/c.json',
        ),
        'https://local.example/c.json',
      );
      expect(
        mergeConfigAddress('https://local.example/c.json', ''),
        'https://local.example/c.json',
      );
      final merged = mergeAdminRecords(
        local: records(),
        remote: records(config: 'https://a.example/c.json'),
        now: now,
      );
      expect(merged.vodConfigAddress, 'https://a.example/c.json');
    });

    test('merge is idempotent', () {
      final other = drama('2', title: '剧二');
      final local = records(
        history: [entry(3, now)],
        favorites: [show],
        states: {
          show.id: const FollowState(knownEpisodes: 10, readEpisodes: 8),
        },
        favoriteAt: {show.id: now.millisecondsSinceEpoch},
        config: 'https://local.example/c.json',
      );
      final remote = records(
        history: [
          entry(10, now.subtract(const Duration(days: 1))),
          entry(2, now, of: other),
        ],
        favorites: [other],
        tombstones: [
          RecordTombstone(
            kind: TombstoneKind.history,
            dramaId: 'hongguo:gone',
            deletedAt: now,
          ),
        ],
        config: 'https://remote.example/c.json',
      );
      final once = mergeAdminRecords(local: local, remote: remote, now: now);
      final twice = mergeAdminRecords(local: once, remote: remote, now: now);
      final thrice = mergeAdminRecords(local: once, remote: local, now: now);
      expect(fingerprint(twice), fingerprint(once));
      expect(fingerprint(thrice), fingerprint(once));
    });
  });

  group('LocalStore merge import', () {
    test('deleted history stays deleted on merge, rewatch revives', () async {
      final store = await openStore();
      await store.saveWatch(
        entry(5, DateTime.now().subtract(const Duration(hours: 2))),
      );
      await store.removeHistory({show.id});
      expect(store.watched(show.id), isNull);
      // 墓碑进导出备份，合并才防得住对方旧记录。
      final exported = jsonDecode(await store.exportBackup()) as Map;
      final library = (exported['libraries'] as Map)['default'] as Map;
      expect(library['tombstones'], hasLength(1));

      final other = await openStore({}, null, temporaryFiles());
      await other.saveWatch(
        entry(5, DateTime.now().subtract(const Duration(days: 1))),
      );
      await store.importBackup(
        await other.exportBackup(),
        mode: RecordImportMode.merge,
      );
      expect(store.watched(show.id), isNull, reason: '已删历史不被带回');

      // 删后重看：复活且墓碑清掉。
      await store.saveWatch(entry(6, DateTime.now()));
      expect(store.watched(show.id)?.episode, 6);
      final after = jsonDecode(await store.exportBackup()) as Map;
      final afterLibrary = (after['libraries'] as Map)['default'] as Map;
      expect(afterLibrary['tombstones'], isEmpty);
    });

    test('cancelled favorite stays cancelled, re-favorite revives', () async {
      final store = await openStore();
      await store.toggleFavorite(show);
      await store.toggleFavorite(show);
      expect(store.isFavorite(show.id), isFalse);

      final other = await openStore({}, null, temporaryFiles());
      await other.toggleFavorite(show);
      // 对方是取消前就收藏的旧副本：收藏时刻拨回一天前。
      final staleBackup = jsonDecode(await other.exportBackup()) as Map;
      ((staleBackup['libraries'] as Map)['default'] as Map)['favoriteAt'] = {
        show.id: DateTime.now()
            .subtract(const Duration(days: 1))
            .millisecondsSinceEpoch,
      };
      await store.importBackup(
        jsonEncode(staleBackup),
        mode: RecordImportMode.merge,
      );
      // 对方收藏时刻早于本机取消墓碑：不带回。
      expect(store.isFavorite(show.id), isFalse);

      await store.toggleFavorite(show);
      expect(store.isFavorite(show.id), isTrue);
      // 对方还带着旧墓碑再合并：重新收藏时刻更新，不被删。
      final stale = jsonDecode(await other.exportBackup()) as Map;
      final staleLibrary = (stale['libraries'] as Map)['default'] as Map;
      staleLibrary['favorites'] = [];
      staleLibrary['followStates'] = {};
      staleLibrary['favoriteAt'] = {};
      staleLibrary['tombstones'] = [
        {
          'kind': 'favorite',
          'id': show.id,
          'deletedAt': DateTime.now()
              .subtract(const Duration(minutes: 5))
              .millisecondsSinceEpoch,
        },
      ];
      await store.importBackup(jsonEncode(stale), mode: RecordImportMode.merge);
      expect(store.isFavorite(show.id), isTrue);
    });

    test('merge only admin: local settings and other profiles kept', () async {
      final store = await openStore();
      await store.setDisplayMode('pad');
      await store.toggleFavorite(show);

      final other = await openStore({}, null, temporaryFiles());
      final remoteShow = drama('2', title: '剧二');
      await other.toggleFavorite(remoteShow);
      final backup = jsonDecode(await other.exportBackup()) as Map;
      backup['displayMode'] = 'phone';
      // 对方多一个非管理员用户及其收藏：合并只合管理员，
      // 非管理员的剧不进来，本机用户/形态不被换掉。
      (backup['profiles'] as List).add({
        'id': 'viewer',
        'name': '访客',
        'admin': false,
        'sources': ['hongguo'],
        'download': true,
        'browse': true,
        'salt': '',
        'pinHash': '',
      });
      (backup['libraries'] as Map)['viewer'] = {
        'history': [],
        'favorites': [drama('3', title: '访客剧').toJson()],
        'followStates': {},
        'source': '',
        'playback': {},
        'downloadPreferences': {},
        'recentSearches': [],
      };
      final summary = await store.importBackup(
        jsonEncode(backup),
        preserveDisplayMode: true,
        mode: RecordImportMode.merge,
      );
      expect(summary?.favorites, 2);
      expect(
        store.favorites.map((d) => d.id),
        containsAll([show.id, remoteShow.id]),
      );
      expect(store.favorites.map((d) => d.id), isNot(contains('hongguo:3')));
      expect(store.displayMode, 'pad');
      expect(store.profiles, hasLength(1));
    });

    test('merge config address: empty takes remote, different keeps', () async {
      final other = await openStore({}, null, temporaryFiles());
      final backup = await other.exportBackup();

      final empty = await openStore({}, null, temporaryFiles());
      final summary = await empty.importBackup(
        backup,
        mode: RecordImportMode.merge,
        remoteConfigAddress: 'https://remote.example/c.json',
      );
      expect(summary?.configFromRemote, isTrue);
      expect(empty.vodConfigAddress, 'https://remote.example/c.json');

      final summary2 = await empty.importBackup(
        backup,
        mode: RecordImportMode.merge,
        remoteConfigAddress: 'https://other.example/c.json',
      );
      expect(summary2?.configFromRemote, isFalse);
      expect(empty.vodConfigAddress, 'https://remote.example/c.json');
    });
  });
}
