import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';

import '../app_language.dart';
import '../core_bridge.dart';
import '../media_controls.dart';
import '../window_on_top.dart';
import 'music_models.dart';
import 'music_store.dart';

enum MusicPlayMode { sequence, shuffle, repeatOne }

/// 听歌播放器：media_kit 音频播放 + 落雪脚本解析地址/歌词/封面。
/// 单例常驻，离开听歌页继续播放；通过 MediaControls 发布媒体会话，
/// Android 侧据此拉起 mediaPlayback 前台服务，实现后台播放与通知栏控制。
class MusicPlayer extends ChangeNotifier {
  MusicPlayer._();

  static final MusicPlayer instance = MusicPlayer._();

  AppRepository? _repository;
  MusicStore? _store;
  Player? _player;
  final List<StreamSubscription<dynamic>> _subscriptions = [];

  List<MusicSong> queue = [];
  int index = -1;
  bool loading = false;
  String? error;
  String qualityUsed = '';
  List<LyricLine> lyrics = [];
  String lyricText = '';
  int _generation = 0;
  int _failStreak = 0;
  int _lastPositionSecond = -1;

  MusicSong? get current =>
      index >= 0 && index < queue.length ? queue[index] : null;
  bool get hasCurrent => current != null;
  bool get playing => _player?.state.playing ?? false;
  Duration get position => _player?.state.position ?? Duration.zero;
  Duration get duration => _player?.state.duration ?? Duration.zero;
  MusicPlayMode get mode => switch (_store?.playMode) {
    'shuffle' => MusicPlayMode.shuffle,
    'repeatOne' => MusicPlayMode.repeatOne,
    _ => MusicPlayMode.sequence,
  };

  void bind(AppRepository repository, MusicStore store) {
    _repository = repository;
    _store = store;
  }

  Player _ensurePlayer() {
    final existing = _player;
    if (existing != null) return existing;
    final player = _player = Player();
    _subscriptions.addAll([
      player.stream.playing.listen((playing) {
        unawaited(syncWindowOnTopPlaying(this, playing));
        _publishMedia();
        notifyListeners();
      }),
      player.stream.position.listen((position) {
        // position 事件高频，整页 ListenableBuilder 会跟着重建；
        // 进度显示以秒为单位，秒变才通知，媒体会话同理。
        if (position.inSeconds == _lastPositionSecond) return;
        _lastPositionSecond = position.inSeconds;
        _publishMedia();
        notifyListeners();
      }),
      player.stream.duration.listen((_) {
        _publishMedia();
        notifyListeners();
      }),
      player.stream.completed.listen((completed) {
        if (completed) unawaited(_onCompleted());
      }),
      player.stream.error.listen((message) {
        if (message.isNotEmpty && hasCurrent && !loading) {
          unawaited(_onPlayError(message));
        }
      }),
    ]);
    return player;
  }

  Future<void> playQueue(List<MusicSong> songs, int start) async {
    if (songs.isEmpty) return;
    queue = List.of(songs);
    _failStreak = 0;
    await _playAt(start.clamp(0, songs.length - 1));
  }

  Future<void> _playAt(int target) async {
    final song = queue[target];
    index = target;
    loading = true;
    error = null;
    lyrics = [];
    lyricText = '';
    qualityUsed = '';
    final generation = ++_generation;
    notifyListeners();
    _publishMedia();
    try {
      final url = await _resolveUrl(song);
      if (generation != _generation) return;
      final player = _ensurePlayer();
      await player.open(Media(url), play: true);
      _failStreak = 0;
      unawaited(_loadLyric(song, generation));
      if (song.img.isEmpty) unawaited(_loadPic(song, generation));
    } catch (failure) {
      if (generation != _generation) return;
      error = failure is AppFailure ? failure.message : '$failure';
      await _onPlayError(error!);
    } finally {
      if (generation == _generation) {
        loading = false;
        notifyListeners();
        _publishMedia();
      }
    }
  }

  /// 依次尝试支持该平台的已启用音源脚本，任一成功即用。
  Future<String> _resolveUrl(MusicSong song) async {
    final repository = _repository;
    final store = _store;
    if (repository == null || store == null) {
      throw AppFailure(tr('播放器尚未就绪'));
    }
    final scripts = store.scriptsFor(song.source, 'musicUrl');
    if (scripts.isEmpty) {
      throw AppFailure(tr('没有可用的{0}音源，请先在「音源」里导入落雪音源脚本', [song.platformName]));
    }
    Object? lastError;
    for (final script in scripts) {
      final quality = pickQuality(
        store.quality,
        script.qualitysOf(song.source),
        song.types,
      );
      try {
        final result = await repository.lxRequest(
          scriptId: script.id,
          script: script.script,
          source: song.source,
          action: 'musicUrl',
          info: {'type': quality, 'musicInfo': song.musicInfo},
        );
        final url = switch (result) {
          String text => text,
          Map map => '${map['url'] ?? ''}',
          _ => '',
        };
        if (url.startsWith('http')) {
          qualityUsed = quality;
          return url;
        }
        lastError = AppFailure(tr('音源「{0}」未返回播放地址', [script.name]));
      } catch (failure) {
        lastError = failure;
      }
    }
    throw lastError ?? AppFailure(tr('无法获取播放地址'));
  }

  Future<void> _loadLyric(MusicSong song, int generation) async {
    final repository = _repository;
    final store = _store;
    if (repository == null || store == null) return;
    for (final script in store.scriptsFor(song.source, 'lyric')) {
      try {
        final result = await repository.lxRequest(
          scriptId: script.id,
          script: script.script,
          source: song.source,
          action: 'lyric',
          info: {'musicInfo': song.musicInfo},
        );
        final text = switch (result) {
          String value => value,
          Map map => '${map['lyric'] ?? ''}',
          _ => '',
        };
        if (text.trim().isEmpty) continue;
        if (generation != _generation) return;
        lyricText = text;
        lyrics = parseLrc(text);
        notifyListeners();
        return;
      } catch (_) {
        // 换下一个脚本试。
      }
    }
  }

  Future<void> _loadPic(MusicSong song, int generation) async {
    final repository = _repository;
    final store = _store;
    if (repository == null || store == null) return;
    for (final script in store.scriptsFor(song.source, 'pic')) {
      try {
        final result = await repository.lxRequest(
          scriptId: script.id,
          script: script.script,
          source: song.source,
          action: 'pic',
          info: {'musicInfo': song.musicInfo},
        );
        if (result is String && result.startsWith('http')) {
          if (generation != _generation || index < 0) return;
          queue[index] = song.copyWith(img: result);
          notifyListeners();
          _publishMedia();
          return;
        }
      } catch (_) {}
    }
  }

  Future<void> _onCompleted() async {
    if (!hasCurrent) return;
    if (mode == MusicPlayMode.repeatOne) {
      await _playAt(index);
    } else {
      await next(auto: true);
    }
  }

  Future<void> _onPlayError(String message) async {
    error = message;
    notifyListeners();
    _failStreak++;
    // 连续失败跳过坏歌，但整队都坏时停下，避免死循环。
    if (_failStreak < queue.length && queue.length > 1) {
      await next(auto: true);
    } else {
      loading = false;
      _publishMedia();
      notifyListeners();
    }
  }

  Future<void> toggle() async {
    final player = _player;
    if (player == null || !hasCurrent) return;
    await player.playOrPause();
  }

  Future<void> next({bool auto = false}) async {
    if (queue.isEmpty) return;
    if (mode == MusicPlayMode.shuffle && queue.length > 1) {
      var target = Random().nextInt(queue.length);
      if (target == index) target = (target + 1) % queue.length;
      await _playAt(target);
      return;
    }
    if (index + 1 < queue.length) {
      await _playAt(index + 1);
    } else if (!auto) {
      await _playAt(0);
    }
  }

  Future<void> previous() async {
    if (queue.isEmpty) return;
    if (position > const Duration(seconds: 3)) {
      await seek(Duration.zero);
      return;
    }
    await _playAt(index > 0 ? index - 1 : queue.length - 1);
  }

  Future<void> seek(Duration target) async {
    await _player?.seek(target);
  }

  /// 测试模拟进度 tick 通知（队列底单 tick 不拆焦回归）。
  @visibleForTesting
  void simulatePositionTick() => notifyListeners();

  void cycleMode() {
    final next = switch (mode) {
      MusicPlayMode.sequence => 'shuffle',
      MusicPlayMode.shuffle => 'repeatOne',
      MusicPlayMode.repeatOne => 'sequence',
    };
    _store?.setPlayMode(next);
    notifyListeners();
  }

  Future<void> stop() async {
    _generation++;
    await _player?.stop();
    queue = [];
    index = -1;
    lyrics = [];
    error = null;
    MediaControls.instance.release(this);
    notifyListeners();
  }

  int get lyricIndex {
    final at = position;
    var current = -1;
    for (var i = 0; i < lyrics.length; i++) {
      if (lyrics[i].time <= at) {
        current = i;
      } else {
        break;
      }
    }
    return current;
  }

  void _publishMedia() {
    final song = current;
    if (song == null) return;
    MediaControls.instance.update(
      this,
      MediaState(
        title: song.name,
        subtitle: song.singer,
        artwork: song.img,
        active: true,
        playing: playing,
        position: position,
        duration: duration,
        rate: 1,
        hasPrevious: queue.length > 1,
        hasNext: queue.length > 1,
      ),
      _mediaCommand,
    );
  }

  void _mediaCommand(MediaCommand command, Duration? target) {
    switch (command) {
      case MediaCommand.play:
        if (!playing) unawaited(toggle());
      case MediaCommand.pause:
        if (playing) unawaited(toggle());
      case MediaCommand.toggle:
        unawaited(toggle());
      case MediaCommand.next:
        unawaited(next());
      case MediaCommand.previous:
        unawaited(previous());
      case MediaCommand.seek:
        if (target != null) unawaited(seek(target));
    }
  }
}
