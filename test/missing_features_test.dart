import 'package:duanju_app/models.dart';
import 'package:duanju_app/remote/remote_protocol.dart';
import 'package:duanju_app/reserve/reservation_book.dart';
import 'package:duanju_app/stats/watch_log.dart';
import 'package:duanju_app/stats/watch_stats.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

WatchEntry entry({
  String id = 'hongguo:1',
  int episode = 3,
  double position = 30,
  double duration = 120,
  String category = '甜宠',
  List<String> tags = const [],
  DateTime? updatedAt,
}) => WatchEntry(
  drama: Drama(
    id: id,
    source: 'hongguo',
    title: '测试剧',
    episodes: 10,
    category: category,
    tags: tags,
  ),
  episode: episode,
  position: position,
  duration: duration,
  updatedAt: updatedAt ?? DateTime(2026, 12, 9, 21),
);

void main() {
  group('watch stats', () {
    test('estimates watched seconds from progress', () {
      // 前 2 集看完 + 本集 30 秒。
      expect(WatchStats.estimateSeconds(entry()), 270);
      // 无单集时长时按 2 分钟估。
      expect(WatchStats.estimateSeconds(entry(duration: 0)), 270);
    });

    test('aggregates categories, hours and totals', () {
      final stats = WatchStats.of(
        history: [
          entry(),
          entry(
            id: 'hongguo:2',
            episode: 10,
            position: 120,
            category: '短剧',
            tags: ['逆袭'],
            updatedAt: DateTime(2026, 12, 9, 22),
          ),
        ],
        followingCount: 1,
      );
      expect(stats.dramaCount, 2);
      expect(stats.episodeCount, 13);
      expect(stats.finishedCount, 1);
      // 泛称分类退到标签。
      expect(stats.categories.map((c) => c.name), containsAll(['甜宠', '逆袭']));
      expect(stats.hours[21], 1);
      expect(stats.hours[22], 1);
      expect(stats.top.first.entry.drama.id, 'hongguo:2');
    });

    test('log delta only counts real forward progress', () {
      final previous = entry(position: 30);
      expect(WatchLog.deltaSeconds(previous, entry(position: 60)), 30);
      expect(WatchLog.deltaSeconds(previous, entry(position: 10)), 0);
      expect(WatchLog.deltaSeconds(null, entry()), 0);
      // 跳下一集：上一集剩 90 + 本集 10。
      expect(
        WatchLog.deltaSeconds(previous, entry(episode: 4, position: 10)),
        100,
      );
      // 快进虚高封顶。
      expect(WatchLog.deltaSeconds(previous, entry(position: 9999)), 180);
    });

    test('daily log accumulates and streaks', () async {
      SharedPreferences.setMockInitialValues({});
      final preferences = await SharedPreferences.getInstance();
      final log = WatchLog(preferences, profileId: 'default');
      final today = DateTime(2026, 12, 10, 12);
      await log.add(600, at: today);
      await log.add(300, at: today.subtract(const Duration(days: 1)));
      await log.add(120, at: today.subtract(const Duration(days: 2)));
      expect(log.secondsOn(today), 600);
      expect(log.totalSeconds, 1020);
      expect(log.streak(now: today), 3);
      expect(log.recentDays(7, now: today).last.seconds, 600);
    });
  });

  group('reservations', () {
    test('reserve and cancel keeps cancelled marker', () async {
      SharedPreferences.setMockInitialValues({});
      final preferences = await SharedPreferences.getInstance();
      final book = ReservationBook(preferences, profileId: 'default');
      final drama = entry().drama;
      await book.reserve(drama, note: '等下一季');
      expect(book.isReserved(drama.id), isTrue);
      expect(book.active.single.note, '等下一季');

      await book.cancel(drama.id);
      expect(book.isReserved(drama.id), isFalse);
      expect(book.active, isEmpty);
      expect(book.all.single.cancelled, isTrue);

    });
  });

  group('scan push protocol', () {
    test('push url parsing only accepts receiver qr shape', () {
      final target = parseScanPushUrl(
        'http://192.168.1.8:48768/config?t=abcdefghijklmnopqrstuvwx',
      );
      expect(target?.host, '192.168.1.8');
      expect(target?.port, 48768);
      // 公网地址、303 扫码输入码、短令牌一律拒绝。
      expect(
        parseScanPushUrl('http://8.8.8.8:48768/config?t=abcdefghijklmnopqrstuvwx'),
        isNull,
      );
      expect(
        parseScanPushUrl('http://192.168.1.8:48768/input?t=abcdefghijklmnopqrstuvwx'),
        isNull,
      );
      expect(parseScanPushUrl('http://192.168.1.8:48768/config?t=short'), isNull);
      expect(parseScanPushUrl('https://example.com'), isNull);
    });
  });
}
