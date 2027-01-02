import 'package:duanju_app/playback_recovery.dart';
import 'package:flutter_test/flutter_test.dart';

// 305 C 路：持续缓冲 10 秒看门狗 + 预开下一集节流门纯逻辑。
void main() {
  group('持续缓冲看门狗', () {
    final t0 = DateTime(2026, 12, 22, 8);

    bool tick(
      BufferingWatchdog watchdog,
      int seconds, {
      bool buffering = true,
      bool eligible = true,
      int positionSeconds = 30,
    }) => watchdog.tick(
      buffering: buffering,
      eligible: eligible,
      position: Duration(seconds: positionSeconds),
      now: t0.add(Duration(seconds: seconds)),
    );

    test('持续缓冲满 10 秒触发一次，闩锁不重复', () {
      final watchdog = BufferingWatchdog();
      for (var second = 0; second < 10; second++) {
        expect(tick(watchdog, second), isFalse, reason: '第 $second 秒');
      }
      expect(tick(watchdog, 10), isTrue);
      // 同一段缓冲继续喂数不重复触发（防换线死循环第一道闸）。
      expect(tick(watchdog, 11), isFalse);
      expect(tick(watchdog, 30), isFalse);
    });

    test('缓冲结束重新武装，下一段再满 10 秒可再触发', () {
      final watchdog = BufferingWatchdog();
      for (var second = 0; second <= 10; second++) {
        tick(watchdog, second);
      }
      expect(tick(watchdog, 11, buffering: false), isFalse);
      for (var second = 12; second < 22; second++) {
        expect(tick(watchdog, second), isFalse);
      }
      expect(tick(watchdog, 22), isTrue);
    });

    test('不合资格（暂停/后台/本地/关自动换线）不累计', () {
      final watchdog = BufferingWatchdog();
      for (var second = 0; second <= 20; second++) {
        expect(tick(watchdog, second, eligible: false), isFalse);
      }
      // 恢复合资格后从零计，不拿旧账立刻触发。
      for (var second = 21; second < 31; second++) {
        expect(tick(watchdog, second), isFalse);
      }
      expect(tick(watchdog, 31), isTrue);
    });

    test('缓冲中位置实质推进说明在播，重新计时不误触发', () {
      final watchdog = BufferingWatchdog();
      for (var second = 0; second < 9; second++) {
        expect(tick(watchdog, second), isFalse);
      }
      // 第 9 秒位置推进 5 秒：计时清零。
      expect(tick(watchdog, 9, positionSeconds: 35), isFalse);
      for (var second = 10; second < 19; second++) {
        expect(tick(watchdog, second, positionSeconds: 35), isFalse);
      }
      expect(tick(watchdog, 19, positionSeconds: 35), isTrue);
    });

    test('reset 后重新计时（切集/换线不继承旧账）', () {
      final watchdog = BufferingWatchdog();
      for (var second = 0; second < 9; second++) {
        tick(watchdog, second);
      }
      watchdog.reset();
      for (var second = 9; second < 19; second++) {
        expect(tick(watchdog, second), isFalse);
      }
      expect(tick(watchdog, 19), isTrue);
    });
  });

  group('静默停滞看门狗', () {
    final t0 = DateTime(2026, 12, 30, 8);

    bool tick(
      SilentStallWatchdog watchdog,
      int seconds, {
      bool playing = false,
      bool buffering = false,
      bool playIntent = true,
      bool completed = false,
      int positionSeconds = 30,
    }) => watchdog.tick(
      playing: playing,
      buffering: buffering,
      playIntent: playIntent,
      completed: completed,
      position: Duration(seconds: positionSeconds),
      now: t0.add(Duration(seconds: seconds)),
    );

    test('有播放意图但既不播也不缓冲满 8 秒触发一次', () {
      final watchdog = SilentStallWatchdog();
      for (var second = 0; second < 8; second++) {
        expect(tick(watchdog, second), isFalse, reason: '第 $second 秒');
      }
      expect(tick(watchdog, 8), isTrue);
      expect(tick(watchdog, 9), isFalse);
    });

    test('用户暂停/已播完/正常在播不累计', () {
      final watchdog = SilentStallWatchdog();
      for (var second = 0; second < 20; second++) {
        expect(tick(watchdog, second, playIntent: false), isFalse);
        expect(tick(watchdog, second, completed: true), isFalse);
        expect(tick(watchdog, second, playing: true), isFalse);
        expect(tick(watchdog, second, buffering: true), isFalse);
      }
      for (var second = 20; second < 28; second++) {
        expect(tick(watchdog, second), isFalse);
      }
      expect(tick(watchdog, 28), isTrue);
    });

    test('位置推进重新计时', () {
      final watchdog = SilentStallWatchdog();
      for (var second = 0; second < 7; second++) {
        expect(tick(watchdog, second), isFalse);
      }
      expect(tick(watchdog, 7, positionSeconds: 31), isFalse);
      for (var second = 8; second < 15; second++) {
        expect(tick(watchdog, second, positionSeconds: 31), isFalse);
      }
      expect(tick(watchdog, 15, positionSeconds: 31), isTrue);
    });
  });

  group('预开下一集节流门', () {
    bool allowed({
      int aheadMs = 0,
      int remainingMs = 60000,
      bool buffering = false,
      bool local = false,
      bool aheadTrustworthy = true,
      bool paused = false,
    }) => preloadPrimeAllowed(
      aheadMs: aheadMs,
      remainingMs: remainingMs,
      buffering: buffering,
      local: local,
      aheadTrustworthy: aheadTrustworthy,
      paused: paused,
    );

    test('缓冲领先 ≥8 秒才预开', () {
      expect(allowed(aheadMs: 7999), isFalse);
      expect(allowed(aheadMs: 8000), isTrue);
      expect(allowed(aheadMs: 30000), isTrue);
      expect(allowed(aheadMs: -1000), isFalse);
    });

    test('正在缓冲一律不预开（例外也不放行）', () {
      expect(allowed(aheadMs: 30000, buffering: true), isFalse);
      expect(allowed(local: true, buffering: true), isFalse);
      expect(allowed(aheadTrustworthy: false, buffering: true), isFalse);
      expect(allowed(paused: true, buffering: true), isFalse);
    });

    test('本地集与领先量不可信播放器不按领先量门控', () {
      expect(allowed(local: true), isTrue);
      expect(allowed(aheadTrustworthy: false), isTrue);
    });

    test('暂停中不按领先量门控（暂停续载既有定版）', () {
      // 暂停时当前集无播放截止期，领先 4 秒也预开下一集；
      // 恢复播放后下一集已备好，不等领先攒够 8 秒。
      expect(allowed(aheadMs: 4000, paused: true), isTrue);
      expect(allowed(aheadMs: 0, paused: true), isTrue);
    });

    test('剩余不足 8 秒（短剧片尾）不卡领先量', () {
      expect(allowed(aheadMs: 2000, remainingMs: 8000), isTrue);
      expect(allowed(aheadMs: 2000, remainingMs: 3000), isTrue);
      expect(allowed(aheadMs: 2000, remainingMs: 8001), isFalse);
      // 时长未知（remaining=0）仍按领先量门控。
      expect(allowed(aheadMs: 2000, remainingMs: 0), isFalse);
      expect(allowed(aheadMs: 9000, remainingMs: 0), isTrue);
    });
  });
}
