import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import 'desktop_window_visibility.dart';
import 'playback_session.dart';
import 'ui/player/playback_handle.dart';

/// 退出播放页时是否把会话停靠到底部小条继续播放。
///
/// 听书模式（[listenMode] 生效值，含听剧页显式听剧会话）
/// 是总闸：默认关，关时返回详情页/主界面即停止播放，
/// 不停靠、不后台续播；开时播放中返回才停靠续播。
/// [returnHandleOnExit]（从停靠小条取回播放页）只放宽
/// 暂停/报错态的交还，同样受听书模式总闸限制，关掉
/// 开关后再返回不会把会话重新停靠回去。
bool shouldDockOnExit({
  required bool listenMode,
  required bool returnHandleOnExit,
  required bool paused,
  required bool hasError,
  required bool television,
  required bool usable,
  required bool locked,
  required bool forceDispose,
}) =>
    listenMode &&
    !forceDispose &&
    !television &&
    usable &&
    !locked &&
    (returnHandleOnExit || (!paused && !hasError));

class BackgroundPlaybackController extends ChangeNotifier {
  PlaybackHandle? _handle;
  bool _appVisible = true;
  bool _disposed = false;
  bool _notifyScheduled = false;

  PlaybackHandle? get handle => _handle;
  PlaybackSession? get session => _handle?.session;
  bool get active => _handle != null;

  bool matchesDrama(String dramaId, {int? episodeCount}) {
    final current = _handle?.session;
    if (current == null || current.detail.drama.id != dramaId) return false;
    return episodeCount == null ||
        current.detail.episodes.length == episodeCount;
  }

  void dock(PlaybackHandle handle, {bool deferNotify = false}) {
    if (_disposed || identical(_handle, handle)) return;
    final previous = _handle;
    if (previous != null) {
      previous.session.removeListener(_sessionChanged);
      previous.dispose();
    }
    _handle = handle;
    handle.session.setDocked(true);
    handle.session.addListener(_sessionChanged);
    handle.session.setForeground(_appVisible);
    if (deferNotify) {
      _scheduleNotify();
    } else {
      notifyListeners();
    }
  }

  void _scheduleNotify() {
    if (_notifyScheduled || _disposed) return;
    _notifyScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _notifyScheduled = false;
      if (!_disposed) notifyListeners();
    });
  }

  PlaybackHandle? take() {
    final current = _handle;
    if (current == null) return null;
    _handle = null;
    current.session.removeListener(_sessionChanged);
    current.session.setDocked(false);
    notifyListeners();
    return current;
  }

  PlaybackHandle? takeMatching(
    String dramaId, {
    int? episodeCount,
    int? index,
    int? episodeNumber,
  }) {
    final current = _handle?.session;
    if (current == null || current.detail.drama.id != dramaId) return null;
    if (episodeCount != null &&
        current.detail.episodes.length != episodeCount) {
      return null;
    }
    if (index != null &&
        (index < 0 ||
            index >= current.detail.episodes.length ||
            (episodeNumber != null &&
                current.detail.episodes[index].number != episodeNumber))) {
      return null;
    }
    return take();
  }

  void stop() {
    final current = _handle;
    if (current == null) return;
    _handle = null;
    current.session.removeListener(_sessionChanged);
    current.session.setDocked(false);
    current.dispose();
    notifyListeners();
  }

  void syncAppLifecycle(AppLifecycleState state) {
    _appVisible = desktopAppVisible(state);
    final current = _handle;
    if (current == null) return;
    current.session.setForeground(_appVisible);
  }

  void syncEnvironment({
    required bool locked,
    required bool television,
    required int? profileEpoch,
    required bool listenMode,
  }) {
    final current = _handle;
    if (current == null) return;
    // 听书模式关掉后停靠小条立即停：正常播放停靠的会话
    // 不许在开关关闭后继续出声。听剧页显式进入的听剧
    // 会话是用户当次主动选择，不受全局开关影响，
    // 由小条关闭钮或点播其他剧时停止。
    if (locked ||
        television ||
        profileEpoch == null ||
        !current.session.usable ||
        (!listenMode && !current.session.listenOnly)) {
      stop();
    }
  }

  void _sessionChanged() {
    final current = _handle;
    if (current == null) return;
    if (!current.session.usable) {
      stop();
      return;
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    final current = _handle;
    _handle = null;
    if (current != null) {
      current.session.removeListener(_sessionChanged);
      current.session.setDocked(false);
      current.dispose();
    }
    super.dispose();
  }
}
