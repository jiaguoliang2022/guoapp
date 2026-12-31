import 'package:duanju_app/models.dart';
import 'package:duanju_app/playback_preferences.dart';
import 'package:duanju_app/playback_recovery.dart';
import 'package:duanju_app/playback_session.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('播放失败时四档', () {
    test('自动先换线后换站，只换线/只换站/关闭各走一路', () {
      expect(PlaybackFailureMode.auto.triesLine, isTrue);
      expect(PlaybackFailureMode.auto.triesSource, isTrue);
      expect(PlaybackFailureMode.line.triesLine, isTrue);
      expect(PlaybackFailureMode.line.triesSource, isFalse);
      expect(PlaybackFailureMode.source.triesLine, isFalse);
      expect(PlaybackFailureMode.source.triesSource, isTrue);
      expect(PlaybackFailureMode.off.triesLine, isFalse);
      expect(PlaybackFailureMode.off.triesSource, isFalse);
    });

    test('默认自动不落盘，非默认往返一致，坏值回退自动', () {
      expect(
        const PlaybackPreferences().toJson(),
        isNot(contains('failureMode')),
      );
      for (final mode in PlaybackFailureMode.values) {
        final restored = PlaybackPreferences.fromJson(
          PlaybackPreferences(failureMode: mode).toJson(),
        );
        expect(restored.failureMode, mode);
      }
      expect(
        PlaybackPreferences.fromJson(const {'failureMode': 'nope'}).failureMode,
        PlaybackFailureMode.auto,
      );
    });
  });

  group('恢复门控', () {
    const plan = PlaybackPlan(
      url: 'https://media.test/1.m3u8',
      session: 's',
      routeCount: 3,
    );

    test('允许备用路由时先走 alternative', () {
      expect(PlaybackRecovery().next(plan), PlaybackRecoveryAction.alternative);
    });

    test('只换站/关闭时不走备用路由，只刷新一次后停', () {
      final recovery = PlaybackRecovery();
      expect(
        recovery.next(plan, allowAlternative: false),
        PlaybackRecoveryAction.refresh,
      );
      expect(
        recovery.next(plan, allowAlternative: false),
        PlaybackRecoveryAction.stop,
      );
    });
  });

  group('取消重试', () {
    test('三次递增退避后停止，成功后重置', () {
      final retry = PlaybackCancelRetry();
      expect(retry.next(), const Duration(milliseconds: 350));
      expect(retry.next(), const Duration(milliseconds: 700));
      expect(retry.next(), const Duration(milliseconds: 1050));
      expect(retry.next(), isNull);
      retry.reset();
      expect(retry.next(), const Duration(milliseconds: 350));
    });
  });

  group('硬件解码掉线', () {
    test('先见到硬解才武装，连续三次无硬解才判定掉线', () {
      final watchdog = HardwareDecodeWatchdog();
      expect(watchdog.sample(''), isFalse);
      expect(watchdog.sample(''), isFalse);
      expect(watchdog.sample(''), isFalse);
      expect(watchdog.sample('d3d11va'), isFalse);
      expect(watchdog.sample(''), isFalse);
      expect(watchdog.sample('no'), isFalse);
      expect(watchdog.sample(''), isTrue);
      expect(watchdog.sample(''), isFalse);
    });

    test('恢复硬解后重新武装', () {
      final watchdog = HardwareDecodeWatchdog();
      watchdog.sample('d3d11va');
      watchdog.sample('');
      watchdog.sample('d3d11va');
      expect(watchdog.sample(''), isFalse);
      expect(watchdog.sample(''), isFalse);
      expect(watchdog.sample(''), isTrue);
    });
  });

  group('自动换站候选', () {
    Drama drama(String source, String id) =>
        Drama(id: id, source: source, title: '演示剧');

    test('剔除已试站点，同站只留第一份，保持顺序', () {
      final candidates = untriedSourceCandidates(
        [drama('a', '1'), drama('b', '2'), drama('b', '3'), drama('c', '4')],
        {'a'},
      );
      expect(candidates.map((d) => d.id), ['2', '4']);
    });

    test('自动换源超时加长：窗口/详情 30 秒、单站 20 秒', () {
      expect(autoSwitchCandidateWindow, const Duration(seconds: 30));
      expect(autoSwitchPerSourceTimeout, const Duration(seconds: 20));
      expect(autoSwitchDetailTimeout, const Duration(seconds: 30));
    });
  });
}
