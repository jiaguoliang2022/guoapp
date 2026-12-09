import 'playback_session.dart';

/// 全局当前播放 session 注册点：播放页前台/后台接管时注册，
/// 供小智等任意页面发“暂停/下一集/第N集”指令。
abstract final class CurrentPlayback {
  static PlaybackSession? _session;

  static PlaybackSession? get session => _session;

  static void register(PlaybackSession session) => _session = session;

  static void unregister(PlaybackSession session) {
    if (identical(_session, session)) _session = null;
  }
}
