import 'models.dart';

enum PlaybackRecoveryAction { alternative, refresh, stop }

class PlaybackRecovery {
  static const maxAttempts = 3;
  int _attempts = 0;
  bool _refreshed = false;

  void reset() {
    _attempts = 0;
    _refreshed = false;
  }

  /// [allowAlternative] 为假（只换站/关闭）时不走同线路备用路由，
  /// 只刷新一次播放地址，之后交上层换站或报错。
  PlaybackRecoveryAction next(
    PlaybackPlan plan, {
    bool allowAlternative = true,
  }) {
    if (_attempts >= maxAttempts) {
      return PlaybackRecoveryAction.stop;
    }
    if (allowAlternative && plan.hasAlternative) {
      _attempts++;
      return PlaybackRecoveryAction.alternative;
    }
    if (!_refreshed) {
      _attempts++;
      _refreshed = true;
      return PlaybackRecoveryAction.refresh;
    }
    return PlaybackRecoveryAction.stop;
  }
}

/// 持续缓冲看门狗（305）：已开播后持续 buffering 满 10 秒
/// 且位置没有实质推进，判定当前线路卡死，提前换线，不等
/// 20 秒位置停滞。触发一次后闩锁，缓冲结束/不合资格才
/// 重新武装，避免同一段缓冲反复触发；换线防循环由调用方
/// 的已试线路/站点记录承担（nextUntriedLineId 等）。
class BufferingWatchdog {
  static const timeout = Duration(seconds: 10);

  DateTime? _since;
  Duration _startPosition = Duration.zero;
  bool _fired = false;

  void reset() {
    _since = null;
    _fired = false;
  }

  /// 每秒喂一次。返回 true 表示本 tick 应提前换线。
  /// [eligible] 为假（暂停/后台/加载中/本地/直连/已关自动
  /// 换线等）或不在缓冲时清零重新计时；缓冲中位置推进
  /// 超过 1 秒说明其实在播（个别内核 buffering 上报滞后），
  /// 同样重新计时，不误换线。
  bool tick({
    required bool buffering,
    required bool eligible,
    required Duration position,
    required DateTime now,
  }) {
    if (!buffering || !eligible) {
      reset();
      return false;
    }
    if (_fired) return false;
    final since = _since;
    if (since == null ||
        position > _startPosition + const Duration(seconds: 1)) {
      _since = now;
      _startPosition = position;
      return false;
    }
    if (now.difference(since) >= timeout) {
      _fired = true;
      _since = null;
      return true;
    }
    return false;
  }
}

class SilentStallWatchdog {
  static const timeout = Duration(seconds: 8);

  DateTime? _since;
  Duration? _position;
  bool _fired = false;

  void reset() {
    _since = null;
    _position = null;
    _fired = false;
  }

  bool tick({
    required bool playing,
    required bool buffering,
    required bool playIntent,
    required bool completed,
    required Duration position,
    required DateTime now,
  }) {
    if (!playIntent || completed || playing || buffering) {
      reset();
      return false;
    }
    if (_position != position) {
      _position = position;
      _since = now;
      _fired = false;
      return false;
    }
    if (_fired) return false;
    _since ??= now;
    if (now.difference(_since!) >= timeout) {
      _fired = true;
      return true;
    }
    return false;
  }
}

class PlaybackCancelRetry {
  static const maxAttempts = 3;
  static const step = Duration(milliseconds: 350);

  int _attempts = 0;

  void reset() => _attempts = 0;

  Duration? next() {
    if (_attempts >= maxAttempts) return null;
    _attempts++;
    return step * _attempts;
  }
}

class HardwareDecodeWatchdog {
  static const strikes = 2;

  bool _armed = false;
  int _count = 0;

  void reset() {
    _armed = false;
    _count = 0;
  }

  /// 回读 mpv hwdec-current：先见到硬解才算武装（起播前的
  /// 临时空值、本就解不了硬解的集不会误判），之后连续 2 次
  /// 空/no/unavailable 判定掉线。
  bool sample(String current) {
    final value = current.trim().toLowerCase();
    if (value.isEmpty || value == 'no' || value == 'unavailable') {
      if (!_armed) return false;
      _count++;
      if (_count < strikes) return false;
      reset();
      return true;
    }
    _armed = true;
    _count = 0;
    return false;
  }
}

/// 预开下一集的节流门（305）：当前集缓冲领先 ≥8 秒才预开
/// （standby 预开/队列入队），不与当前集抢带宽。例外：
/// 本地集不占带宽、缓冲领先上报不可信的播放器（iOS mpv
/// 队列）不按领先量门控、剩余时长不足 8 秒时领先量物理
/// 上到不了 8 秒（短剧片尾必须预开，无缝衔接不打折）、
/// 用户已暂停时当前集没有播放截止期可抢（暂停中继续
/// 预开下一集是既有定版，领先量在暂停时也不会被消费
/// 推进、等它攒够 8 秒可能永远等不到），这四类只要求
/// 不在缓冲。解析预载窗口（短剧后 5 集/Python 只下一集）
/// 不受此门影响，门只管真正预开下一集那一步。
const preloadPrimeMinAheadMs = 8000;

bool preloadPrimeAllowed({
  required int aheadMs,
  required int remainingMs,
  required bool buffering,
  required bool local,
  required bool aheadTrustworthy,
  required bool paused,
}) {
  if (buffering) return false;
  if (local || !aheadTrustworthy || paused) return true;
  if (remainingMs > 0 && remainingMs <= preloadPrimeMinAheadMs) {
    return true;
  }
  return aheadMs >= preloadPrimeMinAheadMs;
}

class PlaybackHealth {
  static const stallTimeout = Duration(seconds: 20);
  Duration? _position;
  DateTime? _lastProgress;

  void reset() {
    _position = null;
    _lastProgress = null;
  }

  bool stalled({
    required Duration position,
    required bool playing,
    required bool foreground,
    required DateTime now,
  }) {
    if (!playing || !foreground || position != _position) {
      _position = position;
      _lastProgress = now;
      return false;
    }
    _lastProgress ??= now;
    return now.difference(_lastProgress!) >= stallTimeout;
  }
}

/// 自动换线：当前线路播放失败且恢复耗尽时，挑下一条未试过的
/// 线路（按线路顺序轮转）；全部试过返回 null，停下来报错，
/// 避免死循环。手动换线/换集时调用方清空 tried。
String? nextUntriedLineId(
  List<PlayLine> lines,
  String currentLineId,
  Set<String> tried,
) {
  if (lines.length < 2) return null;
  final start = lines.indexWhere((line) => line.id == currentLineId);
  for (var step = 1; step <= lines.length; step++) {
    final line = lines[(start + step) % lines.length];
    if (line.id != currentLineId &&
        line.episodes.isNotEmpty &&
        !tried.contains(line.id)) {
      return line.id;
    }
  }
  return null;
}

/// 自动换站候选：聚搜同名剧备选中剔除已试过的站点，同站只留
/// 第一份（组内已按 quickSearch/集数排序），保持原顺序。
List<Drama> untriedSourceCandidates(
  List<Drama> variants,
  Set<String> triedSources,
) {
  final seen = <String>{};
  return [
    for (final drama in variants)
      if (!triedSources.contains(drama.source) && seen.add(drama.source)) drama,
  ];
}
