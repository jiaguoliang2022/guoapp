import 'dart:async';
import 'dart:io';
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';

import 'aggregate_search.dart';
import 'android_exo_player.dart';
import 'app_language.dart';
import 'core_bridge.dart';
import 'danmaku_controller.dart';
import 'danmaku_style.dart';
import 'direct_playback.dart';
import 'diary_service.dart';
import 'drama_skip_range.dart';
import 'follow_state.dart';
import 'interpolation_guard.dart';
import 'ios_mpv_queue_player.dart';
import 'local_store.dart';
import 'media_controls.dart';
import 'models.dart';
import 'playback_loader.dart';
import 'playback_preferences.dart';
import 'playback_preloader.dart';
import 'playback_recovery.dart';
import 'playback_skip.dart';
import 'playback_stagger.dart';
import 'window_on_top.dart';

/// 60 帧补帧开启时写的全部 mpv 参数。
@visibleForTesting
const interpolationMpvProperties = <String, String>{
  'video-sync': 'display-resample',
  'interpolation': 'yes',
  'tscale': 'mitchell',
  'display-fps-override': '60',
};

/// 补帧关闭/降级时逐项复位到 mpv 默认，与开启表同键集，
/// 不留 display-resample/tscale/display-fps 残留影响后续播放。
@visibleForTesting
const interpolationResetMpvProperties = <String, String>{
  'video-sync': 'audio',
  'interpolation': 'no',
  'tscale': 'oversample',
  'display-fps-override': '0',
};

/// 画质增强开启时写的全部 mpv 参数。
@visibleForTesting
const qualityEnhanceMpvProperties = <String, String>{
  'scale': 'lanczos',
  'cscale': 'lanczos',
  'dscale': 'mitchell',
  'sigmoid-upscaling': 'yes',
  'correct-downscaling': 'yes',
  'deband': 'yes',
  'deband-iterations': '2',
  'deband-threshold': '48',
  'sharpen': '0.4',
};

/// 画质增强关闭时逐项复位到 mpv 默认，与开启表同键集。
@visibleForTesting
const qualityEnhanceResetMpvProperties = <String, String>{
  'scale': 'bilinear',
  'cscale': 'bilinear',
  'dscale': 'bilinear',
  'sigmoid-upscaling': 'no',
  'correct-downscaling': 'yes',
  'deband': 'no',
  'deband-iterations': '1',
  'deband-threshold': '48',
  'sharpen': '0',
};

/// 自动换源超时（Jordan 2026-12-20 要求加长）：找候选站
/// 总窗口、单站搜索、候选详情各一段。慢站源（py/js 冷启动）
/// 15 秒窗口常常还没搜到候选就放弃，30 秒给足冷启动时间；
/// 凑够 3 个候选仍立即先用，不白等。
@visibleForTesting
const autoSwitchCandidateWindow = Duration(seconds: 30);
@visibleForTesting
const autoSwitchPerSourceTimeout = Duration(seconds: 20);
@visibleForTesting
const autoSwitchDetailTimeout = Duration(seconds: 30);

final _mpvHardwareLog = RegExp(
  r'hwdec|videotoolbox|hardware decod|software decoding|CVOpenGLESTexture',
  caseSensitive: false,
);

Size? videoDisplaySize(VideoParams parameters) {
  final width = (parameters.dw ?? 0) > 0 ? parameters.dw! : parameters.w ?? 0;
  final height = (parameters.dh ?? 0) > 0 ? parameters.dh! : parameters.h ?? 0;
  if (width <= 0 || height <= 0) return null;
  final rotation = (parameters.rotate ?? 0) % 180;
  return rotation == 90
      ? Size(height.toDouble(), width.toDouble())
      : Size(width.toDouble(), height.toDouble());
}

bool _hasVideoTrack(Tracks tracks) => tracks.video.any(
  (track) =>
      track.id != 'auto' &&
      track.id != 'no' &&
      track.albumart != true &&
      track.image != true,
);

bool audioOnly(Tracks tracks) {
  bool real(String id) => id != 'auto' && id != 'no';
  return tracks.audio.any((track) => real(track.id)) && !_hasVideoTrack(tracks);
}

final _diagnosticAddress = RegExp(r'[a-z]+://\S+', caseSensitive: false);

String _diagnostic(Object error) {
  final text = error.toString().replaceAll(_diagnosticAddress, '[地址]');
  return text.length > 300 ? text.substring(0, 300) : text;
}

String _diagnosticPlaybackTarget(String? address) {
  if (address == null || address.isEmpty) return 'unknown';
  final uri = Uri.tryParse(address);
  if (uri == null) return 'unknown';
  if (uri.scheme == 'file') return 'local_file';
  if (!const {'http', 'https', 'tcp', 'tls'}.contains(uri.scheme)) {
    return 'unknown';
  }
  final host = uri.host;
  if (host.isEmpty) return 'unknown';
  if (host.toLowerCase() == 'localhost' ||
      InternetAddress.tryParse(host)?.isLoopback == true) {
    return 'loopback port=${uri.port}';
  }
  return 'remote';
}

class PlaybackSession extends ChangeNotifier {
  PlaybackSession({
    required this.repository,
    required this.store,
    required this.detail,
    required this._player,
    this._standby,
    this._nativeFallback,
    required int index,
    double position = 0,
    bool autoplay = true,
    this.preview = false,
  }) : _engaged = autoplay,
       _index = index,
       _epoch = store.profileEpoch {
    // 入口下标先钳进集数范围：恢复/历史给的下标可能超过
    // 当前线路集数，不钳 episode getter 直接 RangeError 灰屏。
    _index = _clampedIndex;
    final preferences = store.playbackPreferences;
    _speed = preferences.speed;
    _quality = preferences.quality;
    _danmakuEnabled = preferences.danmaku;
    _videoFit = preferences.videoFit;
    _skipRange = store.dramaSkip(detail.drama.id);
    _unmutedVolume = clampVolume(
      store.playerVolume,
      boost: preferences.volumeBoost,
    ).clamp(1.0, volumeBoostMax);
    _applyVolume(_unmutedVolume);
    _loader = PlaybackLoader(repository);
    _preloader = PlaybackPreloader(
      repository,
      isIncognito: store.isIncognito,
      // Python 爬虫站预载只备下一集；模块/红果滚动窗口不变。
      maxDepth: repository.isPythonSpiderSource(detail.drama.source)
          ? 1
          : PlaybackPreloader.windowDepth,
    )..addListener(_prime);
    danmaku = DanmakuController(repository)
      ..setEnabled(_danmakuEnabled)
      ..setMergeWindow(preferences.danmakuMerge)
      ..setBlockedWords(preferences.danmakuWords)
      ..setBlockEnabled(preferences.danmakuBlockEnabled);
    store.addListener(_accessChanged);
    store.addListener(_syncDanmakuOptions);
    store.addListener(_syncVolumeBoost);
    store.addListener(_syncMedia);
    if (Platform.isIOS && !kReleaseMode) {
      for (final target in [_player, ?_standby]) {
        _mpvLogSubscriptions.add(
          target.stream.log.listen((log) => _logMpvHardware(target, log)),
        );
      }
    }
    _bind();
    _saveTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      // 周期保存是后台任务：经错峰调度延后启动，避开与
      // 预载/预热同 tick 的启动尖峰；退出/切集的主动保存
      // 仍走 saveProgress() 立即执行，不受影响。
      _stagger.schedule(
        'save-progress',
        () => saveProgress(quiet: true),
        minDelay: const Duration(milliseconds: 900),
      );
    });
    if (Platform.isMacOS || Platform.isLinux) _exitTrackedSessions.add(this);
    unawaited(play(index, position: position, playWhenReady: autoplay));
  }

  static final _exitTrackedSessions = <PlaybackSession>{};
  Future<void>? _disposal;

  static Future<void> disposeForAppExit() async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (_exitTrackedSessions.isNotEmpty) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) break;
      try {
        await Future.wait([
          for (final session in _exitTrackedSessions.toList())
            session._disposeForAppExit().catchError((Object _) {}),
        ]).timeout(remaining);
      } on TimeoutException {
        break;
      }
    }
  }

  void _bind() {
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    final size = videoDisplaySize(player.state.videoParams);
    if (size != null) _videoSize = size;
    _audioDetected = audioOnly(player.state.tracks);
    _buffering(player.state.buffering);
    final stream = player.stream;
    final queue = _queuePlayer;
    final standby = _standby;
    _subscriptions.addAll([
      if (queue != null) queue.onQueueTransition.listen(_handleQueueTransition),
      stream.error.listen(_playerError),
      // standby 预开后异步报错（签名过期/断流）此前无人听，
      // 切过去才发现是坏的；听见就丢弃并冷却，不反复预开。
      if (standby != null)
        standby.stream.error.listen((error) => _standbyError(standby, error)),
      stream.completed.listen((completed) {
        _syncHealthTimer();
        _completed(completed);
      }),
      stream.position.listen((position) {
        if (!_closed && _openedIndex == _index && position > Duration.zero) {
          if (!_isUnexpectedPositionDrop(position)) {
            _resumePosition = position.inMilliseconds / 1000;
          }
          _checkSkip();
          final session = _plan?.session;
          if (session != null &&
              session.isNotEmpty &&
              session != _videoOutputSession &&
              position >= const Duration(seconds: 2)) {
            unawaited(_logVideoOutput(player.state.videoParams));
          }
        }
        _releaseQueuedDurationIfChanged();
        _guardAppliedIntro();
        _checkOutroSkip(position);
        _sync();
      }),
      stream.playing.listen((playing) {
        if (!playing) {
          endBoost();
          _networkSpeed = 0;
        }
        _sync();
      }),
      stream.buffering.listen((buffering) {
        _buffering(buffering);
        _sync();
        // 缓冲恢复后补 prime：seek 重新缓冲期间 _prime 让路
        // 没预开 standby，槽位还在，这里接上不丢无缝衔接。
        if (!buffering) _prime();
      }),
      stream.buffer.listen((_) => _syncPreload()),
      stream.duration.listen((duration) {
        if (_awaitingQueuedDuration &&
            duration > Duration.zero &&
            !_awaitingIosQueuedPosition) {
          _awaitingQueuedDuration = false;
        }
        _checkSkip();
        _guardAppliedIntro();
        _sync();
      }),
      stream.rate.listen((_) {
        _checkSkip();
        _sync();
      }),
      stream.tracks.listen((tracks) {
        final next = _hasVideoTrack(tracks)
            ? false
            : audioOnly(tracks)
            ? true
            : _audioDetected;
        if (next == _audioDetected) return;
        _audioDetected = next;
        _notify();
      }),
      stream.videoParams.listen((parameters) {
        final size = videoDisplaySize(parameters);
        if (size == null || _closed) return;
        _videoSize = size;
        _audioDetected = false;
        _notify();
        unawaited(_logVideoOutput(parameters));
      }),
    ]);
  }

  int? _networkSpeed;
  bool _speedReading = false;
  Duration? _speedResumeAt;
  DateTime? _speedResumeDeadline;

  void _holdNetworkSpeed() {
    _speedResumeAt = player.state.position;
    _speedResumeDeadline = DateTime.now().add(const Duration(seconds: 15));
  }

  final _mpvLogSubscriptions = <StreamSubscription<PlayerLog>>[];
  String _videoOutputSession = '';

  bool get incognito => store.isIncognito(detail.drama.source);

  void _diary(String message) {
    if (!incognito) DiaryService.add(message);
  }

  Future<void> _recordVideoDiagnostic(String message) {
    if (incognito) return Future<void>.value();
    return repository.recordVideoDiagnostic(
      message,
      source: detail.drama.source,
    );
  }

  void _logMpvHardware(Player target, PlayerLog log) {
    final message = log.text.trim();
    if (_closed ||
        (!_mpvHardwareLog.hasMatch(log.prefix) &&
            !_mpvHardwareLog.hasMatch(message))) {
      return;
    }
    final role = identical(target, _player) ? 'active' : 'standby';
    unawaited(
      _recordVideoDiagnostic(
        'mpv player=$role [${log.prefix}/${log.level}] $message',
      ),
    );
  }

  Future<void> _logVideoOutput(VideoParams parameters) async {
    final platform = player.platform;
    if (!player.state.playing ||
        player.state.buffering ||
        player.state.position < const Duration(seconds: 2)) {
      return;
    }
    final session = _plan?.session ?? '';
    if (session.isEmpty || session == _videoOutputSession) return;
    if (platform is SeamlessQueuePlayer && platform is! NativePlayer) {
      final queue = platform as SeamlessQueuePlayer;
      _videoOutputSession = session;
      final info = await queue.videoDiagnostics().catchError(
        (Object _) => null,
      );
      if (_closed || _plan?.session != session || player.platform != platform) {
        return;
      }
      if (info != null) {
        final plan = _plan;
        await _recordVideoDiagnostic(
          'backend=${info['backend']} software=${info['software']} '
          'low_memory=${info['lowMemory']} session=$session '
          'decrypt=${plan?.decryptedUrl.isNotEmpty ?? false} '
          'local=${plan?.local ?? false} '
          'video=${info['videoCodec']} audio=${info['audioCodec']} '
          'fps=${info['fps']} size=${info['width']}x${info['height']} '
          'rendered=${info['renderedFrames']} '
          'dropped=${info['droppedFrames']}',
        );
      }
      return;
    }
    if (platform is! NativePlayer) return;
    _videoOutputSession = session;
    final decoder = store.playbackPreferences.televisionDecoder.name;
    final values = <String, String>{};
    for (final name in [
      'hwdec',
      'hwdec-current',
      'current-vo',
      'video-codec',
      'container-fps',
    ]) {
      try {
        final value = await platform.getProperty(name);
        values[name] = value.isEmpty ? 'unavailable' : value;
      } catch (error) {
        values[name] = tr('读取失败({0})', [error.runtimeType]);
      }
      if (_closed || _plan?.session != session || player.platform != platform) {
        return;
      }
    }
    await _recordVideoDiagnostic(
      'decoder=$decoder session=$session hwdec=${values['hwdec-current']} '
      'hwdec_option=${values['hwdec']} '
      'vo=${values['current-vo']} codec=${values['video-codec']} '
      'fps=${values['container-fps']} format=${parameters.pixelformat} '
      'hw_format=${parameters.hwPixelformat} size=${parameters.w}x${parameters.h}',
    );
  }

  final AppRepository repository;
  final LocalStore store;
  DramaDetail detail;

  /// 刷一刷预览：不写观看历史、不自动连播/预载下一集、
  /// 失败不自动换线换站（会变成别的剧），播完回调 [onPreviewEnded]
  /// 由刷一刷切到下一条。
  final bool preview;
  VoidCallback? onPreviewEnded;

  /// 已真正开始播放（非预开）：CurrentPlayback 只认 engaged 会话，
  /// 预开/预览句柄不能抢占停靠会话的指令目标。
  bool get engaged => _engaged;

  /// start() 时回调（句柄据此注册 CurrentPlayback）；预开句柄
  /// 创建时不注册，用户真正点播才注册。
  VoidCallback? onEngaged;

  bool get _autoAdvance => !preview && store.playbackPreferences.autoAdvance;
  Player _player;
  Player? _standby;
  final Player Function()? _nativeFallback;
  bool _engineFellBack = false;
  late final DanmakuController danmaku;
  late final PlaybackLoader _loader;
  late final PlaybackPreloader _preloader;
  final _recovery = PlaybackRecovery();
  final _cancelRetry = PlaybackCancelRetry();

  /// 开播后台任务错峰：下一季预热/周期进度保存经它启动，
  /// 与开播 5 秒预载启动闸门错开（启动间隔预算 400ms），
  /// 不在同一 tick 扎堆抢带宽/IO。用户主动操作不经它。
  final _stagger = StaggerScheduler();

  /// 本集已自动试过的线路 id：失败自动换线防死循环，换集/手动
  /// 换线时清空。
  final _triedLines = <String>{};

  /// 本集已自动试过的站点 id：失败自动换站防来回跳，换集/手动
  /// 换线/重试时清空。
  final _triedSources = <String>{};
  bool _switchingSource = false;
  Object? _switchSourceOwner;

  PlaybackFailureMode get _failureMode =>
      preview ? PlaybackFailureMode.off : store.playbackPreferences.failureMode;
  final _health = PlaybackHealth();

  /// 持续缓冲 10 秒看门狗：健康检查每秒喂数，触发后走
  /// 现有自动换线（已试记录防循环），见 _checkHealth。
  final _bufferingWatchdog = BufferingWatchdog();
  final _silentStall = SilentStallWatchdog();
  final _hardwareDecode = HardwareDecodeWatchdog();
  int _hardwareDecodeReloads = 0;

  /// 60 帧补帧实际状态（mpv only）：_interpolationActive 由
  /// 采样回读 mpv interpolation 属性确认，不凭开关猜；
  /// _interpolationDegraded 为本会话掉帧降级标记，降级后
  /// 本会话后续集/预开都不再开补帧，下次进播放重试。
  bool _interpolationActive = false;
  bool _interpolationDegraded = false;
  bool _interpolationSampling = false;
  int _interpolationTick = 0;
  final _dropGuard = InterpolationDropGuard();
  final int _epoch;
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  Timer? _saveTimer;
  Timer? _healthTimer;
  Timer? _errorTimer;
  Timer? _boostTimer;
  Timer? _stallTimer;
  Timer? _volumeTimer;
  Timer? _sleepTimer;
  Timer? _standbyIdleTimer;
  Timer? _queueExpiryTimer;
  Timer? _standbyExpiryTimer;
  Timer? _resumeTimer;
  Timer? _seekWatchdog;
  DateTime? _pausedSince;
  DateTime? _sleepAt;
  int _sleepMinutes = 0;
  bool _sleepAtEpisodeEnd = false;
  bool _advancingSeason = false;
  Future<void> _operations = Future<void>.value();
  Future<void> _rates = Future<void>.value();
  Future<void> _speedWrites = Future<void>.value();
  int _index;
  int _openedIndex = -1;
  int _generation = 0;
  int? _openingVideoGeneration;
  String _preloadDecision = '';

  /// 本集滚动窗口已扩到的深度（剧 id + 集下标 + 深度）：
  /// 缓冲健康度在阈值上下抖动时不能反复降深度，否则
  /// prepareMany 会把已备好/在途的远集取消丢弃再重排，
  /// 形成预取-取消循环反而更耗带宽。只升不降，唯有持续
  /// 弱网（见 _weakSince）才把窗口收回近端 2 集。
  String _windowKey = '';
  int _windowDepth = 1;

  /// 当前集持续缓冲不良的起点：弱网判定要持续数秒，
  /// 瞬时抖动/seek 重新缓冲不收窗口。
  DateTime? _weakSince;
  DramaDetail? _nextSeasonDetail;
  bool _nextSeasonLoading = false;
  DateTime _queueRetryAt = DateTime(2000);
  int _seekSequence = 0;
  bool _loading = true;
  bool _online = false;
  bool _localFailure = false;
  bool _loginRequired = false;
  bool _closed = false;
  bool _acceptErrors = false;
  bool _foreground = true;
  bool _visible = true;
  bool _docked = false;

  /// 听剧模式：只留声音。强制走音频页、关视频轨省解码，
  /// 且不依赖全局听书模式开关即可锁屏/后台继续。
  bool _listenOnly = false;
  bool _playIntent = true;
  bool _pendingError = false;
  bool _boosting = false;
  bool _boostLocked = false;
  bool _locked = false;
  bool _engaged;
  bool _staleAudio = false;
  bool _audioDetected = false;
  bool _skipIntroDone = false;
  bool _skipOutroDone = false;

  /// 本集以续播点打开、尚未判定续播点是否已在片尾区间。
  bool _outroResumeCheckPending = false;
  bool _stalled = false;
  String _loadingMessage = tr('正在准备播放');
  String? _error;
  String? _saveWarning;
  String? _savedProgressKey;
  bool _savedQuietly = false;
  PlaybackPlan? _plan;
  PlaybackPlan? _standbyPlan;
  int _standbyIndex = -1;
  String _standbySeasonId = '';
  int _standbyIntroSeconds = 0;
  bool _standbyOpen = false;
  DateTime _standbyAt = DateTime(2000);
  DateTime _standbyRetryAt = DateTime(2000);
  PlaybackPlan? _queuedPlan;
  int _queuedIndex = -1;

  /// 队列里排的是下一季首集时，它的整季详情；切过去时整表换成新季，
  /// 这样跨季与同季切集一样无缝，后续集数/选集也都是新季的。
  DramaDetail? _queuedSeasonDetail;
  int _queuedIntroSeconds = 0;
  String _queuedTag = '';
  DateTime _queuedAt = DateTime(2000);
  int _queueSequence = 0;
  DramaSkipRange _skipRange = DramaSkipRange.none;
  final ValueNotifier<({int id, String message})?> skipNotice = ValueNotifier(
    null,
  );
  int _skipNoticeId = 0;
  int _consumedSkipNoticeId = 0;
  double _requestedStart = 0;
  // 本集打开时的续播点（旧 _checkSkip 片尾续播判定用，与上游
  // _requestedStart 分开保留，auto-merge 曾把字段改名吞掉）。
  double _openedAt = 0;
  int _appliedIntroSeconds = 0;
  bool _awaitingQueuedDuration = false;
  Duration _queuedPreviousDuration = Duration.zero;
  bool _outroArmed = false;
  bool _outroSkipped = false;
  bool _outroSuppressedBySeek = false;
  bool _outroAdvancing = false;

  SeamlessQueuePlayer? get _queuePlayer => switch (_player.platform) {
    final SeamlessQueuePlayer queue => queue,
    _ => null,
  };

  bool get _canFallbackEngine =>
      !_engineFellBack && _nativeFallback != null && _queuePlayer != null;

  String _mediaUrl(Player target, PlaybackPlan plan) =>
      target.platform is SeamlessQueuePlayer && target.platform is! NativePlayer
      ? plan.decryptedOrRawUrl
      : plan.url;
  double _speed = 1;
  int _quality = 0;

  /// 本会话刚改过倍速/画质且尚未落盘：落盘前保存其他偏好时
  /// 以会话值为准；其余时候以设置页的默认值准，避免活会话
  /// 把设置页新改的默认倍速/画质写回旧值。
  bool _speedDirty = false;
  bool _qualityDirty = false;
  bool _danmakuEnabled = true;
  Size? _videoSize;
  VideoFit _videoFit = VideoFit.auto;
  double _resumePosition = 0;
  DateTime? _seekAllowDropUntil;
  double _unmutedVolume = 100;
  final _volumeMaxReady = <Player>{};

  Player get player => _player;

  // 下一季首集预开在 standby 时 _standbyIndex==0，但它不是本季
  // 第 1 集：对外暴露与 swap 都必须核对季 id，否则手动点本季
  // 第 1 集会把下一季内容当本季播、UI 也会错显 standby 画面。
  bool get _standbyIsCurrentSeason =>
      _standbyOpen && _standbySeasonId == detail.drama.id;
  Player? get standby => _standbyIsCurrentSeason ? _standby : null;
  int get standbyIndex => _standbyIsCurrentSeason ? _standbyIndex : -1;

  /// 当前集下标钳制值：换线/换站/换季后新集表可能更短，
  /// _index 定版前 UI 先读 getter 也不能越界灰屏。
  int get _clampedIndex =>
      detail.episodes.isEmpty ? 0 : _index.clamp(0, detail.episodes.length - 1);
  int get index => _clampedIndex;
  Episode get episode => detail.episodes[_clampedIndex];
  bool get loading => _loading;
  String get loadingMessage => _loadingMessage;
  String? get error => _error;
  bool get localFailure => _localFailure;
  bool get loginRequired => _loginRequired;
  String? get saveWarning => _saveWarning;
  bool get ready => !_loading && _error == null;
  @visibleForTesting
  bool get healthTimerActive => _healthTimer?.isActive ?? false;
  int get videoGeneration => _generation;
  bool get openingVideo => _openingVideoGeneration == _generation;
  bool get videoOpened {
    final platform = player.platform;
    return ready &&
        _openedIndex == _index &&
        !(platform is IOSMpvQueuePlayer &&
            (platform.awaitingQueuedPosition ||
                platform.hasQueuedNext &&
                    _isUnexpectedPositionDrop(player.state.position)));
  }

  bool get stalled => _stalled;

  bool get paused => !_playIntent;
  bool get boosting => _boosting;
  bool get boostLocked => _boostLocked;
  bool get locked => _locked;
  Size? get videoSize => _videoSize;
  double get aspectRatio => switch (_videoSize) {
    final size? => size.width / size.height,
    null => 9 / 16,
  };
  bool get aspectKnown => _videoSize != null;
  bool get audio => _listenOnly || episode.audio || _audioDetected;
  bool get listenOnly => _listenOnly;

  /// 开关听剧模式。开启后播放页切到音频页，后台/锁屏继续播，
  /// 退出播放页保留到后台小条；关闭恢复正常视频播放。
  void setListenOnly(bool value) {
    if (_closed || _listenOnly == value) return;
    _listenOnly = value;
    _syncVideoVisibility();
    _sync();
    _notify();
  }

  VideoFit get videoFit => _videoFit;
  DramaSkipRange get skipRange => _skipRange;
  double get speed => _speed;
  DateTime? get sleepAt => _sleepAt;
  int get sleepMinutes => _sleepMinutes;
  bool get sleepAtEpisodeEnd => _sleepAtEpisodeEnd;
  int get quality => _quality;

  /// 实际在播档位：当前播放计划解析出的真实档位，与已选 [quality]
  /// 可以不同（已选自动由源决定、已选档位本集没有时回退到邻近档）。
  /// 未就绪（加载中/报错/尚无计划）返回 0，UI 不得据此标「在播」。
  int get actualQuality => ready ? _plan?.quality ?? 0 : 0;

  /// 补帧实际状态：开关关=off；ExoPlayer 等非 mpv 内核=
  /// unavailable（不误报）；mpv 回读确认在播=active；
  /// 掉帧已自动降级=degraded。
  InterpolationState get interpolationState {
    if (!store.playbackPreferences.frameInterpolation60) {
      return InterpolationState.off;
    }
    if (_interpolationDegraded) return InterpolationState.degraded;
    if (player.platform is! NativePlayer) {
      return InterpolationState.unavailable;
    }
    return _interpolationActive && ready
        ? InterpolationState.active
        : InterpolationState.unavailable;
  }

  /// 补帧徽标文案：只有实际在播/已降级才显，其余为空。
  String get interpolationLabel => switch (interpolationState) {
    InterpolationState.active => tr('60帧补帧'),
    InterpolationState.degraded => tr('补帧已降级'),
    _ => '',
  };

  /// 画质按钮文案带补帧状态（如「自动（1080P） · 60帧补帧」）。
  String get qualityLabelWithInterpolation {
    final label = interpolationLabel;
    return label.isEmpty ? qualityLabel : '$qualityLabel · $label';
  }

  bool get local => _plan?.local == true;

  /// 可选清晰度：当前档不在本集档位表里时也补进去，
  /// 否则菜单里没有任何一项是选中态、看不出当前画质。
  List<int> get qualities {
    final available = _plan?.qualities ?? const <int>[];
    if (_quality <= 0 || available.contains(_quality)) return available;
    return [...available, _quality]..sort((a, b) => b.compareTo(a));
  }

  bool get danmakuSupported =>
      _plan?.hasDanmaku == true || SourceSite.byId(detail.drama.source).danmaku;
  bool get danmakuEnabled => _danmakuEnabled;
  bool get directPlayback => isDirectSource(detail.drama.source);

  /// Python 爬虫站：同一实例调用串行（爬虫服务层队列），
  /// 预载只备下一集，不滚动连跑远集取链；模块站不受影响。
  bool get _pythonSpider =>
      repository.isPythonSpiderSource(detail.drama.source);

  /// 本剧片头/片尾：按剧记忆优先，否则用全局默认。
  SkipRule get skipRule =>
      SkipMemory(store.preferences).ruleOf(detail.drama) ??
      SkipRule(
        introSeconds: store.playbackPreferences.skipIntroSeconds,
        outroSeconds: store.playbackPreferences.skipOutroSeconds,
      );
  bool get skipRemembered =>
      SkipMemory(store.preferences).ruleOf(detail.drama) != null;

  /// 听书模式生效值：全局开关（默认关）或本会话经听剧页
  /// 显式进入听剧。关时返回播放页即停、切后台暂停。
  bool get listenMode => _backgroundPlayback;
  bool get volumeBoost => store.playbackPreferences.volumeBoost;
  double get volumeMax => volumeCap(boost: volumeBoost);
  bool get docked => _docked;
  bool get usable => _usable;
  PlaybackPreferences get preferences => _preferences;
  DanmakuStyle get danmakuStyle => DanmakuStyle.of(store.playbackPreferences);
  bool get hasPrevious => _clampedIndex > 0;
  bool get hasNext => _clampedIndex + 1 < detail.episodes.length;

  /// 本季没下一集但有可连播的下一季时，下一集入口仍可用（跨季连播）。
  bool get hasNextOrSeason => hasNext || detail.nextSeason != null;
  String get qualityLabel {
    final plan = _plan;
    if (plan != null && plan.local) {
      return plan.quality > 0 ? tr('本地 {0}P', [plan.quality]) : tr('本地');
    }
    if (_quality > 0) return '${_quality}P';
    return plan != null && plan.quality > 0
        ? tr('自动（{0}P）', [plan.quality])
        : tr('自动');
  }

  bool _isUnexpectedPositionDrop(Duration position) {
    if (_openedIndex != _index || _resumePosition < 15) return false;
    final allowUntil = _seekAllowDropUntil;
    if (allowUntil != null && DateTime.now().isBefore(allowUntil)) {
      return false;
    }
    return position.inMilliseconds / 1000 < _resumePosition - 10;
  }

  Duration _effectivePosition(Duration position) =>
      _isUnexpectedPositionDrop(position)
      ? Duration(milliseconds: (_resumePosition * 1000).round())
      : position;

  double get currentPosition =>
      _openedIndex == _index &&
          player.state.position > Duration.zero &&
          !_isUnexpectedPositionDrop(player.state.position)
      ? player.state.position.inMilliseconds / 1000
      : _resumePosition;

  bool get _usable => !_closed && store.profileEpoch == _epoch;
  bool _current(int ticket) => _usable && ticket == _generation;

  PlaybackPreferences get _preferences => store.playbackPreferences.copyWith(
    speed: _speedDirty ? _speed : store.playbackPreferences.speed,
    quality: _qualityDirty ? _quality : store.playbackPreferences.quality,
    danmaku: _danmakuEnabled,
    videoFit: _videoFit,
  );

  double get _rate => _boosting ? store.playbackPreferences.boostSpeed : _speed;

  void _buffering(bool buffering) {
    _stallTimer?.cancel();
    if (buffering) {
      _stallTimer = Timer(const Duration(milliseconds: 500), () {
        if (_closed || !player.state.buffering) return;
        _stalled = true;
        // 再缓冲节流（305）：已开播集持续缓冲满 500ms，
        // 取消在途预加载解析/预取，把带宽与 Python 串行
        // 队列让给当前集；已备好槽位保留，缓冲结束由
        // _syncPreload/_prime 补排。500ms 内抖动不取消，
        // 避免取消-重排循环。已预开 standby/已入队下一集
        // 不丢（丢了要整集重解析，无缝衔接打折）。
        if (ready && _openedIndex == _index && _playIntent) {
          _preloader.pause();
        }
        _notify();
      });
    } else {
      _bufferingWatchdog.reset();
      if (_stalled) {
        _stalled = false;
        _notify();
      }
    }
  }

  bool get _shouldMonitorHealth =>
      !_closed &&
      _acceptErrors &&
      _playIntent &&
      _foreground &&
      !_loading &&
      _error == null &&
      !player.state.completed;

  void _syncHealthTimer() {
    if (_shouldMonitorHealth) {
      if (_healthTimer == null) {
        _silentStall.reset();
        _hardwareDecode.reset();
        _healthTimer = Timer.periodic(
          const Duration(seconds: 1),
          (_) => _checkHealth(),
        );
      }
    } else {
      _healthTimer?.cancel();
      _healthTimer = null;
      _silentStall.reset();
      _hardwareDecode.reset();
      _health.reset();
      // 不监测期间（加载/暂停/后台/报错）缓冲不累计，
      // 恢复监测后从零计 10 秒，不拿旧账立刻换线。
      _bufferingWatchdog.reset();
    }
  }

  void _checkHealth() {
    if (!_shouldMonitorHealth) {
      _syncHealthTimer();
      return;
    }
    // 持续缓冲 10 秒提前换线（305）：不等 20 秒位置停滞。
    // 本地/直连/已关自动换线（含预览）不触发，仍走原有
    // 停滞恢复；触发后合并现有防循环：先记已试线路，
    // 只挑未试线路，全试过落回 _recover 换站/报错。
    if (_bufferingWatchdog.tick(
      buffering: player.state.buffering,
      eligible:
          ready &&
          _openedIndex == _index &&
          !local &&
          !directPlayback &&
          _failureMode != PlaybackFailureMode.off,
      position: player.state.position,
      now: DateTime.now(),
    )) {
      _diary(
        '[Play] 持续缓冲 10 秒，提前换线 '
        '位置=${player.state.position.inSeconds}s 线路=${detail.lineId}',
      );
      if (!_canFallbackEngine && _failureMode.triesLine) {
        _triedLines.add(detail.lineId);
        final nextLine = nextUntriedLineId(
          detail.playLines,
          detail.lineId,
          _triedLines,
        );
        if (nextLine != null) {
          _diary('[Play] 缓冲看门狗自动换线 ${detail.lineId} -> $nextLine');
          switchLine(nextLine, auto: true);
          return;
        }
      }
      // 无未试线路/只换站/可切内核：交现有恢复链
      // （备用路由/刷新/换站/报错，已试记录防死循环）。
      unawaited(_recover('buffering_stalled_10s'));
      return;
    }
    if (_health.stalled(
      position: player.state.position,
      playing:
          (player.state.playing || player.state.buffering) &&
          _playIntent &&
          !player.state.completed,
      foreground: _foreground,
      now: DateTime.now(),
    )) {
      _diary(
        '[Play] 停滞检测 位置=${player.state.position.inSeconds}s '
        '播放=${player.state.playing} 缓冲=${player.state.buffering}',
      );
      unawaited(_recover('position_stalled_20s'));
    }
    if (_silentStall.tick(
      playing: player.state.playing,
      buffering: player.state.buffering,
      playIntent: _playIntent,
      completed: player.state.completed,
      position: player.state.position,
      now: DateTime.now(),
    )) {
      _diary(
        '[Play] 静默停滞检测 位置=${player.state.position.inSeconds}s '
        '播放=${player.state.playing} 缓冲=${player.state.buffering}',
      );
      unawaited(_recover('silent_stall'));
      return;
    }
    // 补帧掉帧采样节流：健康检查 1 秒一轮，隔轮采样，
    // 属性回读不进每秒热路径。
    if (++_interpolationTick % 2 == 0) {
      unawaited(_sampleInterpolation());
    }
    unawaited(_sampleHardwareDecode());
  }

  /// 硬件解码掉线巡检（Windows/macOS 实测 hwdec-current 会在
  /// 长连播中途变空、pixelformat 转 null）：掉线后整集
  /// 1080p HEVC 软解，画面一卡一卡，退出重进才恢复。连续
  /// 2 次回读不到硬解即恢复（软解卡住时每轮都要秒级响应，
  /// 不能等攒满 3 次），最多 2 次；用户本就选软解或本集
  /// 无视频轨不介入。掉线时播放器常已在缓冲/停住，不能
  /// 要求正在播，否则卡住这段永远采不到。
  Future<void> _sampleHardwareDecode() async {
    if (_closed || (!Platform.isWindows && !Platform.isMacOS)) return;
    if (store.playbackPreferences.televisionDecoder ==
        TelevisionDecoder.software) {
      return;
    }
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    if (!ready || audio || player.state.completed) return;
    if (player.state.position < const Duration(seconds: 2)) return;
    final String current;
    try {
      current = await platform.getProperty('hwdec-current');
    } catch (_) {
      return;
    }
    if (_closed || player.platform != platform) return;
    if (!_hardwareDecode.sample(current)) return;
    if (_hardwareDecodeReloads >= 2) return;
    _hardwareDecodeReloads++;
    _diary('[Play] 硬件解码掉线（hwdec-current=$current），重开当前集恢复硬解');
    final target = player.state.position;
    // 第一次重开媒体即可；仍掉线说明播放器/输出已坏，只有
    // 全新实例能恢复（实测退出重进才好转），改换备用播放器。
    if (_hardwareDecodeReloads == 1) {
      await _reopen(target);
    } else {
      await _reloadWithFreshPlayer(target.inMilliseconds / 1000);
    }
  }

  /// 补帧状态回读 + 掉帧采样（mpv only）。ExoPlayer 直接
  /// 返回，状态恒 unavailable，绝不误报补帧中/掉帧降级。
  Future<void> _sampleInterpolation() async {
    if (_closed || _interpolationSampling || _interpolationDegraded) return;
    if (!store.playbackPreferences.frameInterpolation60) return;
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    if (!ready || audio || !player.state.playing || player.state.buffering) {
      return;
    }
    final position = player.state.position.inMilliseconds / 1000;
    if (position < 2) return;
    _interpolationSampling = true;
    try {
      final interpolation = await platform.getProperty('interpolation');
      if (_closed || player.platform != platform) return;
      if (interpolation != 'yes') {
        // 开关开着但 mpv 没真开（属性被内核拒绝/未生效）：
        // 如实 unavailable，不显徽标。
        if (_interpolationActive) {
          _interpolationActive = false;
          _dropGuard.reset();
          _notify();
        }
        return;
      }
      if (!_interpolationActive) {
        _interpolationActive = true;
        _notify();
      }
      var dropped = 0;
      for (final name in ['frame-drop-count', 'decoder-frame-drop-count']) {
        try {
          dropped += int.tryParse(await platform.getProperty(name)) ?? 0;
        } catch (_) {}
      }
      if (_closed || player.platform != platform) return;
      if (_dropGuard.sample(positionSeconds: position, droppedTotal: dropped)) {
        await _degradeInterpolation(platform);
      }
    } catch (_) {
      // 属性回读失败不打扰播放，下轮再采样。
    } finally {
      _interpolationSampling = false;
    }
  }

  /// 掉帧严重自动降级：关补帧恢复 audio 同步，本会话不再
  /// 重开（预开/下一集 _configure 同样尊重降级标记），
  /// 提示用户且徽标转「补帧已降级」。
  Future<void> _degradeInterpolation(NativePlayer platform) async {
    _interpolationDegraded = true;
    _interpolationActive = false;
    _dropGuard.reset();
    _diary('[Play] 补帧掉帧严重，本次播放自动降级关闭60帧补帧');
    for (final target in [platform, _standby?.platform]) {
      if (target is! NativePlayer) continue;
      try {
        for (final property in interpolationResetMpvProperties.entries) {
          await target.setProperty(property.key, property.value);
        }
      } catch (_) {}
    }
    if (_closed) return;
    _emitSkipNotice(tr('掉帧严重，本次播放已自动关闭60帧补帧'));
    _notify();
  }

  bool get _keepsWindowOnTop => _engaged && _playIntent && _error == null;

  void _notify() {
    if (_closed) return;
    _syncHealthTimer();
    unawaited(syncWindowOnTopPlaying(this, _keepsWindowOnTop));
    notifyListeners();
    _syncMedia();
  }

  void _accessChanged() {
    if (_closed) return;
    if (store.profileEpoch != _epoch || store.locked) {
      _preloader.clear();
      _dropStandby();
      _dropQueuedNext();
      _playIntent = false;
      endBoost();
      unawaited(player.pause());
      _notify();
    }
    if (store.profileEpoch != _epoch ||
        store.locked ||
        !store.allowsSource(detail.drama.source)) {
      danmaku.setPlan(null);
    }
  }

  void _syncDanmakuOptions() {
    if (_closed) return;
    final preferences = store.playbackPreferences;
    danmaku.setMergeWindow(preferences.danmakuMerge);
    danmaku.setBlockedWords(preferences.danmakuWords);
    // 设置页的弹幕开关承诺与播放页同步：活会话（停靠小条/听剧）
    // 不能只认创建时的缓存值，否则关了还显示、且会话保存其他
    // 偏好时会把旧值写回去。
    if (preferences.danmaku != _danmakuEnabled) {
      _danmakuEnabled = preferences.danmaku;
      danmaku.setEnabled(_danmakuEnabled);
      _syncDanmaku();
      _notify();
    }
    // 自动连播/预加载偏好中途关闭时，立即丢弃已排队的下一集与预载，
    // 不能等播完才发现设置没生效（上游 e8c6928）。
    danmaku.setBlockEnabled(preferences.danmakuBlockEnabled);
    if (!preferences.preload) {
      _preloader.clear();
      _dropStandby();
      _dropQueuedNext();
    } else if (!preferences.autoAdvance) {
      _dropQueuedNext();
    }
    // 预开下一集中途明确关闭时，丢弃已预开的 standby 且不再预开；
    // preopen 为 null 是按设备默认，创建句柄时已决定，不在这里猜。
    if (preferences.preopen == false) _dropStandby();
  }

  void _sync() {
    _syncDanmaku();
    _syncPreload();
    _syncMedia();
  }

  bool get _backgroundPlayback =>
      _listenOnly || store.playbackPreferences.listenMode;

  bool get _videoHidden =>
      _listenOnly ||
      Platform.isIOS && (_docked || !_visible && _backgroundPlayback);

  void _syncMedia() {
    if (_closed) return;
    final controls = MediaControls.instance;
    if (preview || !_engaged || !_usable || store.locked) {
      controls.release(this);
      return;
    }
    if (!_playIntent && !controls.owns(this)) return;
    final state = player.state;
    final playing = _playIntent && state.playing;
    if (!_backgroundPlayback) {
      controls.track(this, playing, _mediaCommand);
      return;
    }
    final opened = ready && _openedIndex == _index;
    controls.update(
      this,
      MediaState(
        title: detail.drama.title,
        subtitle: episode.title,
        artwork: repository.knownCover(detail.drama) ?? '',
        active: _playIntent && _error == null,
        playing: playing,
        position: opened ? state.position : Duration.zero,
        duration: opened ? state.duration : Duration.zero,
        rate: state.rate,
        hasPrevious: hasPrevious,
        // 系统媒体下一集走 next()，本季末集也要能跨季，不能只看 hasNext。
        hasNext: hasNextOrSeason,
      ),
      _mediaCommand,
    );
  }

  void _mediaCommand(MediaCommand command, Duration? position) {
    if (_closed) return;
    switch (command) {
      case MediaCommand.play:
        if (paused) togglePlayback();
      case MediaCommand.pause:
        _pause();
      case MediaCommand.toggle:
        if (paused) {
          togglePlayback();
        } else {
          _pause();
        }
      case MediaCommand.next:
        unawaited(next());
      case MediaCommand.previous:
        unawaited(previous());
      case MediaCommand.seek:
        if (position != null) unawaited(seekTo(position));
    }
  }

  void pause() => _pause();

  void _pause() {
    if (!_usable || !_playIntent) return;
    if (ready && player.state.playing) {
      togglePlayback();
      return;
    }
    _stop();
    _cancelResumeWatchdog();
    _pausedSince = DateTime.now();
    _notify();
  }

  void _syncDanmaku() {
    if (_closed) return;
    final state = player.state;
    danmaku.update(
      position: state.position,
      duration: state.duration,
      speed: state.rate,
      playing: state.playing && _playIntent && !state.completed,
      buffering: state.buffering,
      foreground: _foreground && !_docked,
      available:
          ready &&
          _openedIndex == _index &&
          _usable &&
          !store.locked &&
          store.allowsSource(detail.drama.source),
    );
  }

  /// 整集缓存/预载共用的稳定 cache key：剧 id + 集号 + 清晰度。
  /// 播放地址是带会话 token 的代理 URL，不能作缓存 key。
  String _cacheKey(Drama drama, Episode episode) =>
      'ep:${drama.id}:${episode.id.isNotEmpty ? episode.id : episode.number}:$_quality';

  Map<String, Object?> _mediaExtras(
    String tag,
    Drama drama,
    Episode episode, {
    PlaybackPlan? plan,
  }) => {
    'tag': tag,
    'cacheKey': _cacheKey(drama, episode),
    'preCache': store.playbackPreferences.preload,
    if (plan != null && plan.subtitles.isNotEmpty)
      'subtitles': [for (final subtitle in plan.subtitles) subtitle.toJson()],
  };

  Future<void> _applySubtitles(Player target, PlaybackPlan plan) async {
    if (target.platform is AndroidExoPlayer || plan.subtitles.isEmpty) return;
    final subtitle = plan.subtitles.first;
    try {
      await target.setSubtitleTrack(
        SubtitleTrack.uri(
          subtitle.url,
          title: subtitle.title.isEmpty ? null : subtitle.title,
          language: subtitle.language.isEmpty ? null : subtitle.language,
        ),
      );
    } catch (_) {}
  }

  /// 闸门暂时不满足时停排队，但不取消已在解析/预取的下一集：
  /// 取消会浪费已花的解析与流量，缓冲抖动时还会形成取消-重排循环。
  void _pausePreloadUnlessLoading() {
    if (!_preloader.busy) _preloader.pause();
  }

  int _effectiveEndMs(int durationMs) {
    if (durationMs <= 0 || _skipRange.outroSeconds <= 0) return durationMs;
    final trigger = outroTriggerSeconds(
      introSeconds: _skipRange.introSeconds,
      outroSeconds: _skipRange.outroSeconds,
      durationSeconds: durationMs ~/ 1000,
    );
    return trigger != null ? trigger * 1000 : durationMs;
  }

  void _emitSkipNotice(String message) {
    if (_closed) return;
    skipNotice.value = (id: ++_skipNoticeId, message: message);
  }

  String? takePendingSkipNotice() {
    if (_closed) return null;
    final notice = skipNotice.value;
    if (notice == null || notice.id <= _consumedSkipNoticeId) return null;
    _consumedSkipNoticeId = notice.id;
    return notice.message;
  }

  bool get _awaitingIosQueuedPosition {
    final platform = player.platform;
    return platform is IOSMpvQueuePlayer && platform.awaitingQueuedPosition;
  }

  void _releaseQueuedDurationIfChanged() {
    if (!_awaitingQueuedDuration || _awaitingIosQueuedPosition) return;
    final duration = player.state.duration;
    if (duration > Duration.zero && duration != _queuedPreviousDuration) {
      _awaitingQueuedDuration = false;
    }
  }

  void _applyIntroNotice(int introSeconds, {bool deferGuard = false}) {
    final fromOutro = _outroAdvancing;
    _outroAdvancing = false;
    if (introSeconds <= 0) return;
    _appliedIntroSeconds = introSeconds;
    if (!deferGuard) _guardAppliedIntro();
    if (_appliedIntroSeconds > 0 && _engaged) {
      _emitSkipNotice(fromOutro ? tr('已跳过片尾并跳过片头') : tr('已跳过片头'));
    }
  }

  void _resetSkipEpisodeState() {
    _appliedIntroSeconds = 0;
    _awaitingQueuedDuration = false;
    _queuedPreviousDuration = Duration.zero;
    _outroArmed = false;
    _outroSkipped = false;
    _outroSuppressedBySeek = false;
  }

  void _syncOutroStateAfterRangeChange() {
    _outroSuppressedBySeek = false;
    final trigger = outroTriggerSeconds(
      introSeconds: _skipRange.introSeconds,
      outroSeconds: _skipRange.outroSeconds,
      durationSeconds: player.state.duration.inSeconds,
    );
    if (trigger == null) {
      _outroArmed = false;
      _outroSkipped = false;
    } else if (currentPosition < trigger - 1) {
      _outroArmed = true;
      _outroSkipped = false;
    } else {
      _outroArmed = false;
    }
  }

  void _guardAppliedIntro() {
    if (_closed ||
        !ready ||
        _openedIndex != _index ||
        _appliedIntroSeconds <= 0 ||
        _awaitingQueuedDuration) {
      return;
    }
    final duration = player.state.duration;
    if (duration <= Duration.zero) return;
    if (duration.inSeconds <=
        _appliedIntroSeconds + dramaSkipIntroTailGuardSeconds) {
      _appliedIntroSeconds = 0;
      unawaited(seekTo(Duration.zero));
    }
  }

  void _checkOutroSkip(Duration position) {
    if (_closed ||
        !ready ||
        _openedIndex != _index ||
        !_playIntent ||
        player.state.buffering ||
        player.state.completed ||
        _outroSkipped ||
        _outroSuppressedBySeek ||
        _skipRange.outroSeconds <= 0) {
      return;
    }
    final trigger = outroTriggerSeconds(
      introSeconds: _skipRange.introSeconds,
      outroSeconds: _skipRange.outroSeconds,
      durationSeconds: player.state.duration.inSeconds,
    );
    if (trigger == null) return;
    final posSec = _effectivePosition(position).inMilliseconds / 1000.0;
    if (posSec < trigger - 1) {
      _outroArmed = true;
      return;
    }
    if (!_outroArmed || posSec < trigger) return;
    _outroSkipped = true;
    final canAdvance =
        _foreground &&
        store.playbackPreferences.autoAdvance &&
        !_sleepAtEpisodeEnd &&
        (hasNext || detail.nextSeason != null);
    if (!canAdvance) return;
    _outroAdvancing = true;
    _emitSkipNotice(tr('已跳过片尾'));
    if (hasNext) {
      unawaited(play(_index + 1));
    } else {
      unawaited(_playNextSeason());
    }
  }

  int captureIntroSeconds() => _effectivePosition(
    player.state.position,
  ).inSeconds.clamp(0, dramaSkipMaxSeconds);

  int? captureOutroSeconds() {
    final duration = player.state.duration;
    if (duration <= Duration.zero) return null;
    return (duration - _effectivePosition(player.state.position)).inSeconds
        .clamp(0, dramaSkipMaxSeconds);
  }

  Future<void> setSkipRange(DramaSkipRange next) async {
    if (!_usable) throw StateError(tr('当前用户已变更'));
    final normalized = next.normalized();
    if (normalized == _skipRange) return;
    final previous = _skipRange;
    final introChanged = normalized.introSeconds != previous.introSeconds;
    _skipRange = normalized;
    _syncOutroStateAfterRangeChange();
    if (introChanged) {
      _dropStandby();
      _dropQueuedNext();
    }
    _syncPreload();
    _notify();
    try {
      await store.setDramaSkip(
        detail.drama.id,
        normalized,
        source: detail.drama.source,
      );
      if (!_usable) throw StateError(tr('当前用户已变更'));
    } catch (_) {
      if (_usable && _skipRange == normalized) {
        _skipRange = previous;
        _syncOutroStateAfterRangeChange();
        if (introChanged) {
          _dropStandby();
          _dropQueuedNext();
        }
        _syncPreload();
        _notify();
      }
      rethrow;
    }
  }

  Future<void> setIntroSeconds(int seconds) =>
      setSkipRange(_skipRange.copyWith(introSeconds: seconds));

  Future<void> setOutroSeconds(int seconds) =>
      setSkipRange(_skipRange.copyWith(outroSeconds: seconds));

  Future<void> clearSkipRange() => setSkipRange(DramaSkipRange.none);

  void _syncPreload() {
    if (_closed || preview) return;
    // 直连播放无站源解析，下一集切集时直接构造计划，不预载。
    if (directPlayback) {
      _preloader.pause();
      return;
    }
    if (!store.playbackPreferences.preload) {
      _tracePreload('disabled');
      _preloader.clear();
      _dropStandby();
      _dropQueuedNext();
      return;
    }
    if (!_foreground ||
        !ready ||
        _openedIndex != _index ||
        !_usable ||
        !_engaged ||
        store.locked ||
        (!hasNext && detail.nextSeason == null)) {
      _tracePreload('ineligible');
      _preloader.pause();
      return;
    }
    final state = player.state;
    final duration = state.duration.inMilliseconds;
    final effectiveEnd = _effectiveEndMs(duration);
    final position = state.position.inMilliseconds;
    // 预加载闸门：进度达到 5% 才值得去解析并预取下一集，避免点开就退白耗
    // 流量与播放凭证；拖进度条到中后段自然满足，不再等累计播放时长。
    // 设了片尾跳过时 5% 闸门按有效结尾（触发点）算，否则大片尾
    // 会把闸门推到触发点之后，下一集来不及备好。
    if (duration > 0 && position < 2000 && position * 50 < effectiveEnd) {
      _tracePreload('warmup');
      // 拖回 5% 以内也要停掉已排的预载，不能只挡新排队、
      // 让旧的继续解析预取。已备好的槽位保留（pause 不清槽）。
      _preloader.pause();
      return;
    }
    final ahead = state.buffer.inMilliseconds - position;
    final localReady = !state.buffering && !state.completed;
    // 窗口启动点：开播 5 秒内就排队（短集按片长十分之一更早），
    // 拖动切集常发生在开播几秒内，排太晚目标集还没入槽只能
    // 现解析转圈。带宽由 5% 闸门+健康深度+Go 预取让路/限速
    // 兜底，提前排队不等于抢带宽：解析逐集串行、预取全局
    // 单路且给当前取流让路。
    final prepareAt = effectiveEnd > 0 && effectiveEnd ~/ 10 < 5000
        ? effectiveEnd ~/ 10
        : 5000;
    // standby/队列里的下一集过期先丢弃，下面窗口重排新鲜的；
    // 已预开/已入队不挡窗口继续往后排（旧逻辑在此 return，
    // 下一集被取走后后面的集永远排不上，窗口只有 1 集深）。
    if (_standbyPlan != null && _planExpired(_standbyPlan!, _standbyAt)) {
      _dropStandby();
    }
    if (_queuedPlan != null && _planExpired(_queuedPlan!, _queuedAt)) {
      _dropQueuedNext();
    }
    if (_queuePlayer != null && (_sleepAtEpisodeEnd || !_autoAdvance)) {
      _dropQueuedNext();
      return;
    }
    // 弱网持续判定：播放中缓冲领先不足 3 秒/正在缓冲持续
    // 4 秒以上，窗口收回近端 2 集并释放远集槽位与在途解析，
    // 不拖垮当前播放；瞬时抖动只挡新排队、不收窗口。
    // iOS mpv 队列播放器的缓冲领先上报不可信（既有口径），
    // 弱网只看 buffering，深度另有保底，见下。
    final iosQueue = player.platform is IOSMpvQueuePlayer;
    final weak =
        !local &&
        state.playing &&
        (state.buffering || (!iosQueue && ahead < 3000));
    if (weak) {
      _weakSince ??= DateTime.now();
      final trimDepth = _pythonSpider ? 1 : 2;
      if (_windowDepth > trimDepth &&
          DateTime.now().difference(_weakSince!) >=
              const Duration(seconds: 4)) {
        _windowDepth = trimDepth;
        _tracePreload('weak_trim');
        _schedulePreload(depth: trimDepth, retainOnly: true);
        return;
      }
    } else {
      _weakSince = null;
    }
    // 启动闸门：到启动点且（本地就绪 / 缓冲领先 3 秒 / 已播
    // 满 5 秒、缓冲不落后于播放头且不在缓冲）即排队。播满
    // 5 秒仍不排只会让开播
    // 几秒内的切集现解析；此时深度由健康度压到近端，
    // Go 预取又给当前取流让路，不会拖垮当前集。正在缓冲
    // 时等缓冲结束（buffering 监听与 position tick 会再来）。
    final canStart =
        duration > 0 &&
        position >= prepareAt &&
        (local
            ? localReady
            : iosQueue
            ? state.playing && !state.buffering && _playIntent
            : !state.buffering &&
                  (ahead >= 3000 || (position >= 5000 && ahead >= 0)));
    if (!canStart) {
      _tracePreload('wait');
      // 闸门掉下来只挡新排队，不取消在途预载：缓冲领先在
      // 阈值上下抖动时反复取消重排，窗口永远备不好。
      _pausePreloadUnlessLoading();
      return;
    }
    _tracePreload('schedule');
    // 健康深度：远集是奢侈提前量，只在当前集缓冲健康时才排。
    // 缓冲领先越足窗口越深（播过半时门槛减半，片尾前补满）；
    // 下一集本身不受门控，无缝切集不打折。本地集不占带宽，
    // 直接满窗。深度只升不降（弱网持续才收，见上），避免
    // 健康度抖动把已备好的远集反复取消重排。
    final depthKey = '${detail.drama.id}\u0000$_index';
    if (_windowKey != depthKey) {
      _windowKey = depthKey;
      _windowDepth = 1;
      _weakSince = null;
    }
    var healthyDepth = _healthyWindowDepth(
      ahead: ahead,
      position: position,
      effectiveEnd: effectiveEnd,
      buffering: state.buffering,
    );
    // iOS ahead 不可信会把深度压到 1：播放且不缓冲时保底 3 集，
    // 带宽仍由 Go 让路/限速/距离预算兜底，持续缓冲会收窗。
    if (iosQueue && healthyDepth < 3) healthyDepth = 3;
    // Python 爬虫站深度封顶 1：只备下一集，缓冲再健康也
    // 不滚动连跑远集 playerContent（同实例串行逐集取链）。
    if (_pythonSpider) healthyDepth = 1;
    if (healthyDepth > _windowDepth) _windowDepth = healthyDepth;
    _schedulePreload(depth: _windowDepth);
    // 槽位早已备好、只是 prime 被缓冲/冷却挡住时，靠这里
    // 在闸门恢复的 tick 补 prime，不等下一次预载完成通知。
    _prime();
  }

  /// 缓冲健康度决定的窗口深度（1-5）：领先不足只保下一集，
  /// 领先越足越往后排；播过半后门槛降低，赶在片尾前补满。
  int _healthyWindowDepth({
    required int ahead,
    required int position,
    required int effectiveEnd,
    required bool buffering,
  }) {
    if (local) return PlaybackPreloader.windowDepth;
    if (buffering) return 1;
    final pastHalf = effectiveEnd > 0 && position * 2 >= effectiveEnd;
    if (ahead >= 20000 || (pastHalf && ahead >= 12000)) return 5;
    if (ahead >= 15000 || (pastHalf && ahead >= 8000)) return 4;
    if (ahead >= 12000 || (pastHalf && ahead >= 5000)) return 3;
    if (ahead >= 8000) return 2;
    return 1;
  }

  void _schedulePreload({required int depth, bool retainOnly = false}) {
    // Python 站兜底封顶：任何调用方传的深度都不超过 1。
    if (_pythonSpider && depth > 1) depth = 1;
    // 滚动窗口：当前集之后 depth 集（满窗 5）逐集串行解析
    // 入槽+首段预取（Go 按距离分预算，远集只取起播首段）。
    // prepareMany 会释放窗口外槽位、取消窗口外在途解析：
    // 播一集窗口前移补一集，跳集到窗口外按新位置重建。
    final primedNext =
        (_standbyPlan != null &&
            _standbySeasonId == detail.drama.id &&
            _standbyIndex == _index + 1) ||
        (_queuedPlan != null &&
            _queuedSeasonDetail == null &&
            _queuedIndex == _index + 1);
    // 队列入队失败冷却期内不重解析下一集（退避口径不变），
    // 窗口后面的集照常排；冷却过后 tick 补排下一集。
    final queueBackoff =
        _queuePlayer != null && DateTime.now().isBefore(_queueRetryAt);
    final targets = <PreloadTarget>[];
    for (var step = 1; step <= depth; step++) {
      // 下一集已被 standby 预开/队列取走：它就是窗口第 1 集，
      // 不重复解析，槽位留给后面的集。
      if (step == 1 && (primedNext || queueBackoff)) continue;
      final index = _index + step;
      if (index < detail.episodes.length) {
        targets.add((
          drama: detail.drama,
          episode: detail.episodes[index],
          quality: _quality,
          online: _online,
          distance: step,
        ));
      }
    }
    final season = detail.nextSeason;
    final remaining = detail.episodes.length - _index - 1;
    // 下一季首集按它距当前集的距离进窗口：距离在窗内才排
    // 解析，刚好在窗外先把分集表拉回来，窗口前移一步即入槽。
    // Python 站只在本季最后一集（下一集即下一季首集）才
    // 预热下一季详情：提前 detailContent 与当前播放/下一集
    // 取链抢同一爬虫实例串行队列，没必要。
    if (season != null &&
        remaining <= depth &&
        (!_pythonSpider || remaining == 0)) {
      // 下一季预热与本 tick 的 prepareMany 错峰：预载先行
      // （无缝衔接优先），预热延后 1.2 秒经预算槽启动，
      // 不与预载解析同 tick 抢同一爬虫实例/带宽。
      _stagger.schedule(
        'warm-next-season',
        () => _warmNextSeason(season),
        minDelay: const Duration(milliseconds: 1200),
      );
      final cached = _nextSeasonDetail;
      final primedSeason =
          (_queuedPlan != null &&
              _queuedSeasonDetail != null &&
              _queuedIndex == 0) ||
          (_standbyPlan != null &&
              _standbySeasonId == season.drama.id &&
              _standbyIndex == 0);
      if (remaining < depth &&
          !primedSeason &&
          cached != null &&
          cached.drama.id == season.drama.id &&
          cached.episodes.isNotEmpty) {
        targets.add((
          drama: cached.drama,
          episode: cached.episodes.first,
          quality: _quality,
          online: _online,
          distance: remaining + 1,
        ));
      }
    }
    if (retainOnly) {
      _preloader.retainOnly(targets);
      return;
    }
    if (targets.isEmpty) {
      // 窗口只剩已预开的下一集：释放窗外残留槽位/在途解析。
      _preloader.retainOnly(const []);
      return;
    }
    _preloader.prepareMany(targets);
  }

  /// 提前把下一季的分集表拉回来，本季播完时直接接上，不再等一次网络往返。
  Future<void> _warmNextSeason(DramaSeason season) async {
    if (_closed ||
        _nextSeasonLoading ||
        _nextSeasonDetail?.drama.id == season.drama.id) {
      return;
    }
    _nextSeasonLoading = true;
    try {
      final next = await repository.detail(season.drama);
      if (_closed || detail.nextSeason?.drama.id != season.drama.id) return;
      if (next.episodes.isEmpty) return;
      _nextSeasonDetail = DramaDetail(
        repository.catalogUpdates.current(season.drama).merge(next.drama),
        next.episodes,
        warning: next.warning,
        seasons: detail.seasons,
        playLines: next.playLines,
        lineId: next.lineId,
      );
      _diary('[Play] ${season.label}已提前准备好，共 ${next.episodes.length} 集');
      _notify();
    } catch (error) {
      _diary('[Play] 提前准备${season.label}失败：${_diagnostic(error)}');
    } finally {
      _nextSeasonLoading = false;
    }
  }

  void _tracePreload(String decision) {
    if (player.platform is! IOSMpvQueuePlayer) return;
    final key = '$_generation:$_index:$decision';
    if (_preloadDecision == key) return;
    _preloadDecision = key;
    final state = player.state;
    unawaited(
      _recordVideoDiagnostic(
        'preload $decision index=$_index position_ms=${state.position.inMilliseconds} '
        'duration_ms=${state.duration.inMilliseconds} buffer_ms=${state.buffer.inMilliseconds} '
        'ahead_ms=${(state.buffer - state.position).inMilliseconds} '
        'playing=${state.playing} buffering=${state.buffering} foreground=$_foreground '
        'engaged=$_engaged local=${_plan?.local}',
      ).catchError((Object _) {}),
    );
  }

  void _playerError(String error) {
    if (_closed || !_acceptErrors || error.trim().isEmpty) return;
    final target = _diagnosticAddress.firstMatch(error)?.group(0);
    final plan = _plan;
    final planned = plan?.local == true
        ? 'local_file'
        : _diagnosticPlaybackTarget(plan?.url);
    _diary(
      '[Play] 播放器报错：${_diagnostic(error)} '
      'error_target=${_diagnosticPlaybackTarget(target)} plan_target=$planned',
    );
    // 只有解码/格式类错误（换引擎才有救）立即切 mpv；
    // 网络/源站类瞬时错误先走 900ms 自愈判定，Exo 自己
    // 恢复了就不切——任意报错永久切 mpv 会丢无缝队列，
    // 且切引擎本身是原生 surface 重建的崩溃面。判定仍
    // 坏时 _recover 里照样切引擎，不耽误真故障。
    if (_canFallbackEngine && _isEngineFatalError(error)) {
      unawaited(_fallbackEngine('player_error'));
      return;
    }
    _queueRecovery('player_error');
  }

  bool _isEngineFatalError(String error) {
    final upper = error.toUpperCase();
    return upper.contains('UNSUPPORTED') ||
        upper.contains('DECODER') ||
        upper.contains('PARSING') ||
        upper.contains('VIDEO_FRAME_PROCESSOR') ||
        upper.contains('AUDIO_TRACK') ||
        upper.contains('DRM');
  }

  void _resetSkip() {
    _skipIntroDone = false;
    _skipOutroDone = false;
  }

  /// 片头/片尾跳过：每集各触发一次，判定见 evaluateSkip。
  void _checkSkip() {
    // 上游按剧片头片尾已为本剧设置时以它为准（_checkOutroSkip +
    // play 起播点），旧的全局默认/按剧记忆不再叠加触发，避免双跳。
    if (_skipRange.enabled) return;
    if (_closed ||
        _loading ||
        _error != null ||
        !_foreground ||
        !_playIntent ||
        _openedIndex != _index ||
        !player.state.playing ||
        player.state.completed) {
      return;
    }
    final rule = skipRule;
    final position = player.state.position.inMilliseconds / 1000;
    final duration = player.state.duration.inMilliseconds / 1000;
    // 续播点本身已在片尾区间（上次停播存的就是这个位置）：
    // 预置 outroDone 让它自然播完走 _completed，否则一续播就
    // 立刻停播、存回同一位置，反复进出永远播不完也存不了
    // finished。只在打开后首次拿到时长时判定，手动拖进片尾
    // 区间仍正常触发跳过。
    if (_outroResumeCheckPending && duration > 0) {
      _outroResumeCheckPending = false;
      if (rule.outroSeconds > 0 &&
          duration > rule.outroSeconds &&
          _openedAt > 0 &&
          duration - _openedAt <= rule.outroSeconds) {
        _skipOutroDone = true;
      }
    }
    if (rule.isEmpty) return;
    // 自然播过/续播越过片头后，手动拖回片头内也不再重复跳。
    if (rule.introSeconds > 0 && position >= rule.introSeconds) {
      _skipIntroDone = true;
    }
    switch (evaluateSkip(
      positionSeconds: position,
      durationSeconds: duration,
      rule: rule,
      introDone: _skipIntroDone,
      outroDone: _skipOutroDone,
      audio: audio,
      hasNext: hasNext || detail.nextSeason != null,
    )) {
      case SkipAction.none:
        return;
      case SkipAction.seekIntro:
        _skipIntroDone = true;
        _diary('[Play] 跳过片头 ${rule.introSeconds}s');
        unawaited(seekTo(Duration(seconds: rule.introSeconds)));
      case SkipAction.advanceOutro:
        _skipOutroDone = true;
        _diary('[Play] 跳过片尾 ${rule.outroSeconds}s，下一集');
        if (_sleepAtEpisodeEnd || !_autoAdvance) {
          if (_sleepAtEpisodeEnd) _clearSleep();
          _stop();
          _notify();
          if (preview) onPreviewEnded?.call();
        } else if (hasNext) {
          unawaited(play(_index + 1));
        } else {
          unawaited(_playNextSeason());
        }
      case SkipAction.stopOutro:
        _skipOutroDone = true;
        _diary('[Play] 跳过片尾 ${rule.outroSeconds}s，本剧结束');
        if (_sleepAtEpisodeEnd) _clearSleep();
        _stop();
        _notify();
        if (preview) onPreviewEnded?.call();
    }
  }

  void _completed(bool completed) {
    if (!completed || _loading || _closed || !_acceptErrors || _error != null) {
      return;
    }
    final platform = player.platform;
    if (platform is IOSMpvQueuePlayer && platform.hasQueuedNext) return;
    final duration = player.state.duration;
    final position = player.state.position;
    // 上游片头守卫：片头几乎吃完整集时从 0 重播且不再套片头；
    // 但暂停中拖到片尾不能擅自恢复（我们定版口径），故加 _playIntent。
    if (_playIntent &&
        _appliedIntroSeconds > 0 &&
        duration > Duration.zero &&
        duration.inSeconds <=
            _appliedIntroSeconds + dramaSkipIntroTailGuardSeconds) {
      _appliedIntroSeconds = 0;
      unawaited(play(_index, position: 0, applyIntro: false));
      return;
    }
    // 暂停中拖到片尾触发 completed 不能擅自连播/恢复：
    // 播放意图为假时只走停播分支（与 _checkSkip 同口径）。
    final autoAdvance = _autoAdvance && _playIntent;
    if (_playIntent &&
        (duration <= Duration.zero
            ? position <= Duration.zero
            : position < duration - const Duration(seconds: 2))) {
      _queueRecovery('early_completion');
    } else if (_foreground && autoAdvance && hasNext && !_sleepAtEpisodeEnd) {
      unawaited(play(_index + 1));
    } else if (_foreground &&
        autoAdvance &&
        !_sleepAtEpisodeEnd &&
        detail.nextSeason != null) {
      unawaited(_playNextSeason());
    } else {
      if (_sleepAtEpisodeEnd) _clearSleep();
      _stop();
      _notify();
      if (preview) onPreviewEnded?.call();
    }
  }

  void _stop() {
    _playIntent = false;
    _syncHealthTimer();
    endBoost();
    unawaited(player.pause());
    unawaited(saveProgress());
    // 停播（片尾/播完/睡眠/暂停）后 standby 不再无限期占着
    // 播放器与下一集计划：统一走 idle 释放，1 分钟内恢复播放
    // 则由 _setPlaying 取消。
    _scheduleStandbyIdle();
  }

  void syncSeasons(List<DramaSeason> seasons) {
    if (_closed ||
        seasons.isEmpty ||
        identical(seasons, detail.seasons) ||
        !seasons.any((season) => season.drama.id == detail.drama.id)) {
      return;
    }
    _nextSeasonDetail = null;
    _nextSeasonLoading = false;
    detail = DramaDetail(
      detail.drama,
      detail.episodes,
      warning: detail.warning,
      seasons: seasons,
      playLines: detail.playLines,
      lineId: detail.lineId,
    );
    // 季表是异步到的：不通知的话，directPlay 跳过详情页后
    // 播放页的相关季条/选集面板全季入口要等下一次无关通知
    // 才出现，暂停或加载中可能一直没有。
    _notify();
  }

  /// 继续观看秒开的 SWR 新详情同步：缓存选集先起播，
  /// 后台刷新回来的新选集表无感替换（后续集/选集面板
  /// 用新表），正在播的当前集不打断。缓存集 id 已过期
  /// （新表同集 raw 已变）且当前集正解析中或已报错时，
  /// 用新表同集同进度自动重试一次，不让用户对着旧 id
  /// 反复点重试。预开未 engaged 的句柄只换表不起播。
  void syncRefreshedDetail(DramaDetail fresh) {
    if (!_usable || fresh.drama.id != detail.drama.id) return;
    var episodes = fresh.episodes;
    var lineId = fresh.lineId;
    if (detail.lineId.isNotEmpty) {
      final line = fresh.playLines
          .where((item) => item.id == detail.lineId)
          .firstOrNull;
      if (line != null && line.episodes.isNotEmpty) {
        episodes = line.episodes;
        lineId = line.id;
      }
    }
    if (episodes.isEmpty) return;
    final number = episode.number;
    final oldRaw = '${episode.raw}';
    var index = episodes.indexWhere((item) => item.number == number);
    if (index < 0) index = _clampedIndex.clamp(0, episodes.length - 1);
    final changed = '${episodes[index].raw}' != oldRaw;
    detail = DramaDetail(
      detail.drama.merge(fresh.drama),
      episodes,
      warning: fresh.warning.isNotEmpty ? fresh.warning : detail.warning,
      seasons: detail.seasons.isNotEmpty ? detail.seasons : fresh.seasons,
      playLines: fresh.playLines.isNotEmpty
          ? fresh.playLines
          : detail.playLines,
      lineId: lineId.isNotEmpty ? lineId : detail.lineId,
    );
    _index = index;
    // 旧表预备的下一集/队列计划可能带过期 id，丢弃重备；
    // 当前已打开的播放不受影响。
    _dropStandby();
    _dropQueuedNext();
    _preloader.clear();
    _notify();
    if (changed && _engaged && (_error != null || _loading)) {
      unawaited(retry());
    }
  }

  /// 切换播放线路：保持当前集号与进度，地址随新线路重新解析。
  void switchLine(String lineId, {bool auto = false}) {
    if (!_usable || lineId == detail.lineId) return;
    final line = detail.playLines
        .where((item) => item.id == lineId)
        .firstOrNull;
    if (line == null || line.episodes.isEmpty) return;
    if (!auto) {
      // 手动换线重新计数；自动换线保留已试记录防来回跳。
      _triedLines.clear();
      _triedSources.clear();
    }
    _triedLines.add(lineId);
    final number = episode.number;
    final position = currentPosition;
    var index = line.episodes.indexWhere((episode) => episode.number == number);
    if (index < 0) index = _clampedIndex.clamp(0, line.episodes.length - 1);
    // 先按旧线路集号存进度再换表：play() 内的 saveProgress
    // 此时 detail 已是新线路、_openedIndex 还是旧下标，
    // 线路集号错位时会把进度存到错误集上。
    unawaited(saveProgress());
    detail = DramaDetail(
      detail.drama,
      line.episodes,
      warning: detail.warning,
      seasons: detail.seasons,
      playLines: detail.playLines,
      lineId: line.id,
    );
    // 换表后立刻把 _index 定到新线路的钳制下标再 notify：
    // 新线路集数更少时旧 _index 越界，UI 读 episode 直接
    // RangeError 灰屏（play() 异步定版救不回这一帧）。
    _index = index;
    _openedIndex = -1;
    _dropStandby();
    // 队列里排的是旧线路的下一集，不丢会串到旧线路续播，
    // 且下标错位时还可能被 play() 当成本集 commit。
    _dropQueuedNext();
    _preloader.clear();
    unawaited(
      store.setPlayLine(detail.drama.id, line.id).catchError((_) => false),
    );
    _notify();
    // 暂停中换线只换地址不擅自开播（自动换线同理）。
    unawaited(
      play(
        index,
        position: position,
        playWhenReady: _playIntent,
        autoSwitch: auto,
      ),
    );
  }

  bool get switchingSeason => _advancingSeason;

  Future<void> _playNextSeason() async {
    final season = detail.nextSeason;
    if (season == null) return;
    _diary('[Play] 本季播完，切换到${season.label}');
    await _switchSeason(
      season,
      resume: false,
      preloaded: _nextSeasonDetail?.drama.id == season.drama.id
          ? _nextSeasonDetail
          : null,
    );
  }

  Future<bool> playSeason(DramaSeason season) async {
    if (season.drama.id == detail.drama.id) return true;
    _diary('[Play] 手动切换到${season.label}');
    return _switchSeason(season, resume: true);
  }

  Future<bool> _switchSeason(
    DramaSeason season, {
    required bool resume,
    DramaDetail? preloaded,
  }) async {
    if (_advancingSeason || !_usable) return false;
    _advancingSeason = true;
    final ticket = _generation;
    // 换季若已把下一季首集开进 standby 播放器，就别丢掉它。
    final keepStandby =
        _standbyOpen &&
        _standbyIndex == 0 &&
        _standbySeasonId == season.drama.id;
    if (!keepStandby) _dropStandby();
    // 队列里排的是旧季的下一集，换季等待期间也不能让它串播。
    _dropQueuedNext();
    if (preloaded == null) _preloader.clear();
    _notify();
    try {
      await saveProgress();
      final next = preloaded ?? await repository.detail(season.drama);
      if (!_current(ticket) || !_foreground) return false;
      if (next.episodes.isEmpty) {
        throw AppFailure(tr('{0}暂时没有可播放的分集', [season.label]));
      }
      final watch = resume ? store.watched(season.drama.id) : null;
      var index = resumeEpisodeIndex(next.episodes, watch);
      final position =
          watch != null &&
              !watch.finished &&
              watch.episode == next.episodes[index].number
          ? watch.position
          : 0.0;
      final remembered = store.playLineOf(season.drama.id);
      final line =
          next.playLines.where((item) => item.id == remembered).firstOrNull ??
          next.playLines.firstOrNull;
      final episodes = line?.episodes ?? next.episodes;
      if (line != null) {
        // 续播下标是按默认集表算的，记住的线路集数可能更少/
        // 集号错位：按集号对齐，对不上钳到末集，不越界灰屏。
        final aligned = episodes.indexWhere(
          (episode) => episode.number == next.episodes[index].number,
        );
        index = aligned >= 0 ? aligned : index.clamp(0, episodes.length - 1);
      }
      detail = DramaDetail(
        repository.catalogUpdates.current(season.drama).merge(next.drama),
        episodes,
        warning: next.warning,
        seasons: detail.seasons,
        playLines: next.playLines,
        lineId: line?.id ?? '',
      );
      _nextSeasonDetail = null;
      _skipRange = store.dramaSkip(detail.drama.id);
      _resetSkipEpisodeState();
      _dropQueuedNext();
      _openedIndex = -1;
      _index = index;
      _online = false;
      _resetSkip();
      _notify();
      // 手动换季尊重暂停；自动接下一季时 _playIntent 本就为真。
      await play(index, position: position, playWhenReady: _playIntent);
      return true;
    } catch (error) {
      _outroAdvancing = false;
      _diary('[Play] 切换${season.label}失败：${_diagnostic(error)}');
      if (_current(ticket)) _stop();
      _notify();
      return false;
    } finally {
      _advancingSeason = false;
    }
  }

  void _clearSleep() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepAt = null;
    _sleepMinutes = 0;
    _sleepAtEpisodeEnd = false;
  }

  void setSleepTimer({int minutes = 0, bool episodeEnd = false}) {
    if (_closed) return;
    _clearSleep();
    if (episodeEnd) {
      _sleepAtEpisodeEnd = true;
      _dropQueuedNext();
    } else if (minutes > 0) {
      final after = Duration(minutes: minutes);
      _sleepMinutes = minutes;
      _sleepAt = DateTime.now().add(after);
      _sleepTimer = Timer(after, () {
        _clearSleep();
        if (!_closed) _stop();
        _notify();
      });
    }
    _notify();
  }

  void _queueRecovery(String reason) {
    if (_closed || !_acceptErrors || _error != null) return;
    _pendingError = true;
    if (!_foreground || (_errorTimer?.isActive ?? false)) return;
    final ticket = _generation;
    final position = player.state.position;
    _errorTimer = Timer(const Duration(milliseconds: 900), () {
      if (!_foreground) return;
      if (!_current(ticket) || !_acceptErrors) {
        // 已切集/已进入恢复：这个 pending 不能留着，
        // 否则下次切前台会对新集误触发一次恢复。
        _pendingError = false;
        return;
      }
      _pendingError = false;
      final state = player.state;
      if (state.playing &&
          !state.buffering &&
          (state.width ?? 0) > 0 &&
          state.position > position + const Duration(milliseconds: 300)) {
        return;
      }
      unawaited(_recover(reason));
    });
  }

  Future<void> _recover(String reason) async {
    final current = _plan;
    if (_closed ||
        !_acceptErrors ||
        !_foreground ||
        current == null ||
        _error != null) {
      return;
    }
    _acceptErrors = false;
    _syncHealthTimer();
    danmaku.setPlan(null);
    _errorTimer?.cancel();
    _pendingError = false;
    if (_canFallbackEngine) {
      await _fallbackEngine(reason);
      return;
    }
    final position = currentPosition;
    final action = current.local
        ? PlaybackRecoveryAction.stop
        : _recovery.next(current, allowAlternative: _failureMode.triesLine);
    _diary(
      '[Play] 自动恢复 原因=$reason 处理=${action.name} 线路=${current.routeIndex + 1}/${current.routeCount}',
    );
    if (action != PlaybackRecoveryAction.stop) {
      await play(_index, position: position, recovery: action);
      return;
    }
    // 按设置处理：自动=先换线后换站，只换线/只换站各走一路，
    // 关闭则直接停下来报错。同集同进度续播，已试记录防死循环。
    if (!current.local && _failureMode.triesLine) {
      _triedLines.add(detail.lineId);
      final nextLine = nextUntriedLineId(
        detail.playLines,
        detail.lineId,
        _triedLines,
      );
      if (nextLine != null) {
        _diary('[Play] 自动换线 ${detail.lineId} -> $nextLine');
        _acceptErrors = true;
        switchLine(nextLine, auto: true);
        return;
      }
    }
    if (!current.local && _failureMode.triesSource) {
      final ticket = _generation;
      if (await _switchSourceAuto(position, ticket)) return;
      if (!_current(ticket)) return;
    }
    _resumePosition = position;
    final ticket = _generation;
    try {
      await _serialize(() async {
        if (!_current(ticket)) return;
        try {
          await saveProgress();
          _openedIndex = -1;
          await player.stop();
        } finally {
          await _release(current.session);
        }
      });
    } catch (_) {}
    if (!_current(ticket)) return;
    _loading = false;
    _localFailure = current.local;
    _loginRequired = false;
    final symptom = switch (reason) {
      'position_stalled_20s' || 'silent_stall' => tr('画面长时间没有进度'),
      'buffering_stalled_10s' => tr('持续缓冲没有恢复'),
      'early_completion' => tr('视频提前结束'),
      'open_exception' => tr('视频打开失败'),
      _ => tr('播放器报错'),
    };
    _error = directPlayback
        ? tr('{0}，这个文件或网址没能播放。可重试，或换一个文件/网址。', [symptom])
        : current.local
        ? tr('{0}，本地视频没能播放。可重试或重新下载，也可以改为在线播放。', [symptom])
        : _failureMode == PlaybackFailureMode.off
        ? tr('{0}，自动换线/换站已关闭。可重试、手动换线或换源。', [symptom])
        : _triedSources.length > 1
        ? tr('{0}，全部线路和站源都试过了。可重试或换一集。', [symptom])
        : detail.playLines.length > 1
        ? tr('{0}，全部线路都试过了。可重试、换源或换一集。', [symptom])
        : tr('{0}，自动恢复未成功。可重试、换一集或选择其他清晰度。', [symptom]);
    // 报错停下后 standby 同样走 idle 释放（见 _scheduleStandbyIdle
    // 对 _error 的判定）；1 分钟内重试成功则保留。
    _scheduleStandbyIdle();
    _notify();
  }

  /// 解析播放地址阶段就失败（爬虫详情/播放解析报错等）时按设置
  /// 自动换线/换站；本地文件、需登录、直连不换。
  Future<bool> _autoSwitchAfterLoadFailure(
    Object error,
    double position,
    int ticket,
  ) async {
    final mode = _failureMode;
    if (mode == PlaybackFailureMode.off ||
        !_foreground ||
        directPlayback ||
        (error is AppFailure &&
            (error.code == 'local_media' || error.code == 'source_login'))) {
      return false;
    }
    if (mode.triesLine) {
      _triedLines.add(detail.lineId);
      final nextLine = nextUntriedLineId(
        detail.playLines,
        detail.lineId,
        _triedLines,
      );
      if (nextLine != null) {
        _diary('[Play] 解析失败自动换线 ${detail.lineId} -> $nextLine');
        switchLine(nextLine, auto: true);
        return true;
      }
    }
    if (mode.triesSource) return _switchSourceAuto(position, ticket);
    return false;
  }

  /// 自动换站：其他站点聚搜精确同名剧，挑未试过的站点取详情，
  /// 同集号同进度续播；候选详情失败/无同集就试下一候选，
  /// 最多试 5 个站点。全部不行返回 false 交上层报错。
  Future<bool> _switchSourceAuto(double position, int ticket) async {
    if (_switchingSource || !_foreground || directPlayback) {
      return false;
    }
    _switchingSource = true;
    final owner = Object();
    _switchSourceOwner = owner;
    _loading = true;
    _loadingMessage = tr('正在自动换站');
    _error = null;
    _acceptErrors = false;
    _notify();
    try {
      _triedSources.add(detail.drama.source);
      final title = detail.drama.title;
      final number = episode.number;
      final candidates = await _sourceCandidates(title);
      if (!_current(ticket) || !_foreground) return false;
      for (final candidate in candidates.take(5)) {
        _triedSources.add(candidate.source);
        final DramaDetail next;
        try {
          next = await repository
              .detail(candidate)
              .timeout(autoSwitchDetailTimeout);
        } catch (_) {
          continue;
        }
        if (!_current(ticket) || !_foreground) return false;
        // 候选搜索/详情耗时较长，期间用户在设置里改成只换线/关闭
        // 就不再换站，不能等切过去才发现开关没生效。
        if (!_failureMode.triesSource) return false;
        final remembered = store.playLineOf(candidate.id);
        final line =
            next.playLines.where((item) => item.id == remembered).firstOrNull ??
            next.playLines.firstOrNull;
        final episodes = line?.episodes ?? next.episodes;
        final index = episodes.indexWhere(
          (episode) => episode.number == number,
        );
        if (index < 0) continue;
        await saveProgress();
        if (!_current(ticket) || !_foreground) return false;
        _diary('[Play] 自动换站 ${detail.drama.source} -> ${candidate.source}');
        detail = DramaDetail(
          repository.catalogUpdates.current(candidate).merge(next.drama),
          episodes,
          warning: next.warning,
          seasons: next.seasons,
          playLines: next.playLines,
          lineId: line?.id ?? '',
        );
        _nextSeasonDetail = null;
        _nextSeasonLoading = false;
        _skipRange = store.dramaSkip(detail.drama.id);
        // 换站集表可能更短：notify 前先把 _index 定到同集号
        // 下标，旧下标越界会让 UI 读 episode 灰屏。
        _index = index;
        _openedIndex = -1;
        _online = false;
        _triedLines.clear();
        if (detail.lineId.isNotEmpty) _triedLines.add(detail.lineId);
        _dropStandby();
        // 队列里排的是旧站点的下一集，换站后不能串播。
        _dropQueuedNext();
        _preloader.clear();
        _resetSkip();
        _notify();
        // 先释放换站守卫再 play：新站解析失败时 play 内部会
        // 再走自动换线/换站，守卫还占着会让换站直接返回
        // false、停在报错，剩下的候选站永远试不到。
        // 已试站点记录防来回跳。
        if (identical(_switchSourceOwner, owner)) {
          _switchSourceOwner = null;
          _switchingSource = false;
        }
        // 暂停中自动换站只换地址不擅自开播。
        await play(
          index,
          position: position,
          playWhenReady: _playIntent,
          autoSwitch: true,
        );
        return true;
      }
      return false;
    } finally {
      if (identical(_switchSourceOwner, owner)) {
        _switchSourceOwner = null;
        _switchingSource = false;
      }
    }
  }

  /// 聚搜候选：站点可能上百个，不等全部搜完——凑够 3 个未试
  /// 候选、已搜 80 站或 30 秒窗口到点就先用手里的。
  Future<List<Drama>> _sourceCandidates(String title) async {
    final aggregate = AggregateSearch(
      repository,
      store,
      perSourceTimeout: autoSwitchPerSourceTimeout,
    );
    var latest = const <Drama>[];
    final done = Completer<List<Drama>>();
    void finish() {
      if (!done.isCompleted) done.complete(latest);
    }

    final timer = Timer(autoSwitchCandidateWindow, finish);
    final subscription = aggregate
        .search(title, excludeSource: detail.drama.source, exactTitle: title)
        .listen(
          (progress) {
            final variants =
                progress.groups.firstOrNull?.variants ?? const <Drama>[];
            latest = untriedSourceCandidates(variants, _triedSources);
            if (latest.length >= 3 ||
                progress.done >= 80 ||
                progress.finished) {
              finish();
            }
          },
          onError: (_) => finish(),
          onDone: finish,
        );
    try {
      return await done.future;
    } finally {
      timer.cancel();
      await subscription.cancel();
    }
  }

  Future<void> _release(String session) async {
    if (session.isEmpty) return;
    await repository.release(session).catchError((Object _) {});
  }

  Future<void> _serialize(Future<void> Function() operation) {
    final next = _operations.catchError((Object _) {}).then((_) => operation());
    _operations = next;
    return next;
  }

  Future<void> _configure(Player target, PlaybackPlan plan) async {
    final platform = target.platform;
    if (platform is! NativePlayer) return;
    final decoder = store.playbackPreferences.televisionDecoder;
    final hwdec = switch (decoder) {
      TelevisionDecoder.software => 'no',
      TelevisionDecoder.hardwareDirect when Platform.isAndroid => 'mediacodec',
      TelevisionDecoder.hardware when Platform.isAndroid => 'mediacodec-copy',
      TelevisionDecoder.hardware when Platform.isIOS || Platform.isMacOS =>
        'videotoolbox-copy',
      TelevisionDecoder.hardware when Platform.isLinux => 'auto-copy',
      TelevisionDecoder.optimized || TelevisionDecoder.hardwareDirect
          when Platform.isIOS =>
        'videotoolbox,videotoolbox-copy',
      _ when Platform.isIOS => 'videotoolbox-copy',
      _ when Platform.isWindows => 'd3d11va',
      _ when Platform.isAndroid => 'auto-safe',
      _ when Platform.isMacOS => 'auto-safe',
      _ when Platform.isLinux => 'auto-safe',
      _ => null,
    };
    if (hwdec != null) {
      await platform.setProperty('hwdec', hwdec);
      if (Platform.isIOS) {
        String configured;
        try {
          configured = await platform.getProperty('hwdec');
          if (configured.isEmpty) configured = 'unavailable';
        } catch (error) {
          configured = tr('读取失败({0})', [error.runtimeType]);
        }
        final role = identical(target, _player) ? 'active' : 'standby';
        unawaited(
          _recordVideoDiagnostic(
            'configure player=$role session=${plan.session} '
            'decoder=${decoder.name} hwdec_requested=$hwdec '
            'hwdec_option=$configured',
          ),
        );
      }
    }
    if (Platform.isAndroid) {
      await platform.setProperty('hwdec-codecs', 'all');
      await platform.setProperty('vd-lavc-skiploopfilter', 'nonkey');
      await platform.setProperty('vd-lavc-threads', '4');
      await platform.setProperty('vd-lavc-fast', 'yes');
      await platform.setProperty('video-sync', 'audio');
      await platform.setProperty('framedrop', 'vo');
    }
    await platform.setProperty(
      'demuxer-lavf-o',
      [
        'seg_max_retry=3',
        'strict=experimental',
        'allowed_extensions=ALL',
        plan.local
            ? 'protocol_whitelist=[file,crypto,data]'
            : 'protocol_whitelist=[http,https,tcp,tls,crypto,data,file]',
        if (plan.decryptionKey.isNotEmpty)
          'decryption_key=${plan.decryptionKey}',
      ].join(','),
    );
    // 60 帧补帧与画质增强（mpv 内核；ExoPlayer 不走这里）。
    // 补帧：display-resample 把帧率对齐显示刷新并插值平滑，
    // 目标 60 帧；关掉恢复 audio 同步。增强：高质量缩放+
    // 去色带+sigmoid 上采样，低清源更锐利、渐变不结块。
    final prefs = store.playbackPreferences;
    if (identical(target, _player)) {
      // 新开一集先撤下在播徽标，采样回读确认后再亮，
      // 不拿上一集状态冒充本集。
      _interpolationActive = false;
      _dropGuard.reset();
    }
    // 开/关都整表写：关时逐项复位到 mpv 默认，不留上一集
    // 或上次开启的缩放/tscale/display-fps 残留。
    final interpolationProperties =
        prefs.frameInterpolation60 && !_interpolationDegraded
        ? interpolationMpvProperties
        : interpolationResetMpvProperties;
    for (final property in interpolationProperties.entries) {
      await platform.setProperty(property.key, property.value);
    }
    final enhanceProperties = prefs.qualityEnhance
        ? qualityEnhanceMpvProperties
        : qualityEnhanceResetMpvProperties;
    for (final property in enhanceProperties.entries) {
      await platform.setProperty(property.key, property.value);
    }
    // 起播参数（305 借鉴 Mnyyds/guoapp）：不等初始缓存
    // 攒满就出画，再缓冲只等 0.5 秒缓存就续播，与
    // ExoPlayer 200/800ms 同口径。弱网下再缓冲次数可能
    // 变多，靠持续缓冲 10 秒看门狗提前换线兜底；弱网
    // 真机对比待验。standby 预开同写（暂停打开不受影响，
    // swap 后即按此续播）。
    await platform.setProperty('cache-pause-initial', 'no');
    await platform.setProperty('cache-pause-wait', '0.5');
    await platform.setProperty('network-timeout', '20');
    if (Platform.isLinux) {
      await platform.setProperty('audio-stream-silence', 'yes');
    }
    // 无条件按 _videoHidden 写 vid：只在 iOS/听剧时写的话，
    // 非 iOS 听剧期间新开的集 vid=no，关听剧后没人写回 auto，
    // 永久黑屏只剩声音。
    await platform.setProperty('vid', _videoHidden ? 'no' : 'auto');
  }

  Future<void> play(
    int index, {
    double position = 0,
    PlaybackRecoveryAction? recovery,
    bool playWhenReady = true,
    bool autoSwitch = false,
    bool applyIntro = true,
  }) async {
    if (!_usable || index < 0 || index >= detail.episodes.length) return;
    if (recovery == null) _cancelRetry.reset();
    _queueRetryAt = DateTime(2000);
    _standbyRetryAt = DateTime(2000);
    endBoost();
    _staleAudio = false;
    _cancelResumeWatchdog();
    // 新开一集/换线后缓冲重新计 10 秒，不继承上一集账。
    _bufferingWatchdog.reset();
    if (index != _index) {
      _online = false;
      _hardwareDecodeReloads = 0;
      // 自动换线/换站时集号不变但下标可能变，已试记录不能清，
      // 否则会在失败线路/站点间来回跳。
      if (!autoSwitch) {
        _triedLines.clear();
        _triedSources.clear();
      }
    }
    // 切集时先查 standby/队列凭证过期：定时器之外再兜一层，
    // 过期计划绝不 swap/advance 过去播坏地址，丢弃走正常解析。
    if (_standbyPlan != null && _planExpired(_standbyPlan!, _standbyAt)) {
      _dropStandby();
    }
    if (_queuedPlan != null && _planExpired(_queuedPlan!, _queuedAt)) {
      _dropQueuedNext();
    }
    final skipIntro =
        applyIntro &&
        recovery == null &&
        position <= 0 &&
        _skipRange.introSeconds > 0;
    final introSeconds = skipIntro ? _skipRange.introSeconds : 0;
    final effectivePosition = skipIntro ? introSeconds.toDouble() : position;
    if (recovery == null &&
        position == 0 &&
        _standbyIsCurrentSeason &&
        _standbyIndex == index &&
        _standbyIntroSeconds == introSeconds &&
        !_online) {
      return _swap(index, playWhenReady);
    }
    if (recovery == null &&
        position == 0 &&
        _queuedPlan != null &&
        _queuedIndex == index &&
        // 跨季队列项的片头是新季的设置，与本季 introSeconds 无关。
        (_queuedSeasonDetail != null || _queuedIntroSeconds == introSeconds) &&
        !_online) {
      final queue = _queuePlayer;
      if (queue != null) {
        final entryGeneration = _generation;
        final queuedTag = _queuedTag;
        final advanced = await queue
            .advanceNextItem(play: _foreground && playWhenReady)
            .catchError((Object _) => false);
        if (advanced) {
          // await 期间已有别的切集接管（队列已丢/已提交）时
          // 不能再 commit 一次，把新集状态覆盖回去。
          if (_generation == entryGeneration && _queuedTag == queuedTag) {
            _commitQueuedTransition(index: index, playWhenReady: playWhenReady);
          }
          return;
        }
        // 连点下一集：第一次已 commit 到本集，第二次 advance
        // 失败后不能落到下面把本集从头重开。
        if (_generation != entryGeneration && _index == index) return;
      }
    }
    _dropStandby();
    _dropQueuedNext();
    // 先占 generation 再等预载：此前等完才 ++，连点两集时
    // 两边都在等、generation 都没变，先等完的先占位，
    // 后点的反而被判过期丢弃（最后一次点击丢失）。
    final ticket = ++_generation;
    final warmed = recovery == null
        ? await _preloader.takeOrWait(
            detail.drama,
            detail.episodes[index],
            quality: _quality,
            online: _online,
          )
        : null;
    if (!_current(ticket)) {
      // 等预载期间用户又切了别的集，本次作废不覆盖。
      if (warmed != null) {
        unawaited(repository.release(warmed.session).catchError((Object _) {}));
      }
      return;
    }
    // takeOrWait 等的只是解析阶段：Go plan 解析完即返回入槽、
    // 预取后台跑，命中槽位直接播，不陪等预取收尾。超时且
    // 目标集仍在解析时不 pause 取消：取消了等于白等、还要
    // 从头解析；让它跑完入槽，本次先正常解析，后续
    // prepareMany 会清掉用不上的槽位。
    if (warmed != null ||
        !_preloader.isActiveFor(
          detail.drama,
          detail.episodes[index],
          quality: _quality,
          online: _online,
        )) {
      _preloader.pause();
    }
    _seekSequence++;
    _seekWatchdog?.cancel();
    danmaku.setPlan(null);
    _acceptErrors = false;
    _pendingError = false;
    _errorTimer?.cancel();
    _health.reset();
    _resetSkipEpisodeState();
    if (recovery == null) {
      _hardwareDecodeReloads = 0;
      _recovery.reset();
      _playIntent = playWhenReady;
      if (index != _index || position == 0) _resetSkip();
    }
    _requestedStart = position;
    _resumePosition = effectivePosition;
    _seekAllowDropUntil = null;
    _openedAt = position;
    _outroResumeCheckPending = position > 0;
    _index = index;
    _audioDetected = false;
    _loading = true;
    _error = null;
    _localFailure = false;
    _loginRequired = false;
    _loadingMessage = switch (recovery) {
      PlaybackRecoveryAction.alternative => tr('正在切换备用线路'),
      PlaybackRecoveryAction.refresh => tr('正在重新获取播放地址'),
      _ => tr('正在准备播放'),
    };
    _notify();
    PlaybackPlan? prepared;
    PlaybackPlan? retained;
    var installed = false;
    try {
      await _serialize(() async {
        if (!_current(ticket)) return;
        unawaited(saveProgress());
        _openedIndex = -1;
        await player.stop();
        final previous = _plan;
        _plan = null;
        if (recovery == PlaybackRecoveryAction.alternative) {
          retained = previous;
        } else if (previous != null) {
          unawaited(_release(previous.session));
        }
      });
      if (!_current(ticket)) return;
      prepared = retained != null
          ? await _loader.fallback(retained!)
          : warmed != null
          ? await _loader.use(warmed)
          : await _loader.load(
              detail.drama,
              detail.episodes[index],
              quality: _quality,
              online: _online,
            );
      if (prepared == null) return;
      final plan = prepared;
      await _serialize(() async {
        if (!_current(ticket)) {
          await _release(plan.session);
          return;
        }
        if (plan.url.isEmpty) throw AppFailure(tr('站源未返回播放地址，请重试'));
        await _configure(player, plan);
        await _limitCache(player, !_engaged);
        await _selectAudio(player, true);
        _plan = plan;
        installed = true;
        _acceptErrors = true;
        if (Platform.isIOS) {
          _openingVideoGeneration = ticket;
          _notify();
        }
        final startPlaying = _foreground && _playIntent;
        await player.open(
          Media(
            _mediaUrl(player, plan),
            httpHeaders: plan.headers,
            start: effectivePosition > 0
                ? Duration(milliseconds: (effectivePosition * 1000).round())
                : null,
            extras: _mediaExtras(
              'ep:$index:${++_queueSequence}',
              detail.drama,
              detail.episodes[index],
              plan: plan,
            ),
          ),
          play: startPlaying,
        );
        if (!_current(ticket)) return;
        _openedIndex = index;
        _cancelRetry.reset();
        _health.reset();
        await _applySubtitles(player, plan);
        await _setRate(_rate);
        if (!_current(ticket)) return;
        _loading = false;
        _hardwareDecode.reset();
        _applyIntroNotice(skipIntro ? introSeconds : 0);
        final keepPlaying = _foreground && _playIntent;
        if (Platform.isIOS && startPlaying != keepPlaying) {
          await (keepPlaying ? player.play() : player.pause());
          if (!_current(ticket)) return;
        }
        _notify();
        danmaku.setPlan(plan);
        _syncDanmaku();
      });
    } catch (error) {
      if (_current(ticket)) {
        if (prepared != null && identical(_plan, prepared)) {
          _acceptErrors = true;
          if (_canFallbackEngine) {
            await _fallbackEngine('open_exception');
          } else {
            _queueRecovery('open_exception');
          }
        } else {
          if (prepared != null) await _release(prepared.session);
          if (_current(ticket) &&
              await _autoSwitchAfterLoadFailure(error, position, ticket)) {
            return;
          }
          if (_current(ticket)) {
            _outroAdvancing = false;
            final retryDelay = _diagnostic(error) == 'context canceled'
                ? _cancelRetry.next()
                : null;
            if (retryDelay != null) {
              _diary(
                '[Play] 播放请求被取消，${retryDelay.inMilliseconds}ms 后重试',
              );
              unawaited(
                _retryAfterCancel(ticket, index, position, retryDelay),
              );
              return;
            }
            _diary('[Play] 无法播放：${_diagnostic(error)}');
            _loading = false;
            _localFailure = error is AppFailure && error.code == 'local_media';
            _loginRequired =
                error is AppFailure && error.code == 'source_login';
            _error = error is AppFailure
                ? error.message
                : tr('无法播放这一集，请重试或换一集。');
            _notify();
          }
        }
      } else if (prepared != null && !installed) {
        await _release(prepared.session);
      }
    } finally {
      if (_openingVideoGeneration == ticket) _openingVideoGeneration = null;
      if (warmed != null && !installed) await _release(warmed.session);
      if (retained != null) await _release(retained!.session);
    }
  }

  Future<void> _retryAfterCancel(
    int ticket,
    int index,
    double position,
    Duration delay,
  ) async {
    await Future<void>.delayed(delay);
    if (!_current(ticket)) return;
    await play(
      index,
      position: position,
      recovery: PlaybackRecoveryAction.refresh,
    );
  }

  /// 换一个全新播放器实例继续当前集（硬解掉线重开媒体无效时）。
  /// Windows/macOS 主窗默认带 standby 播放器，直接互换角色：
  /// 旧实例连视频输出一起丢给 standby 位停掉，新实例重新建
  /// 解码/渲染输出，等效退出重进的恢复效果。没有 standby
  /// （低内存）时退回重开媒体。
  Future<void> _reloadWithFreshPlayer(double position) async {
    final plan = _plan;
    final next = _standby;
    if (plan == null ||
        next == null ||
        _closed ||
        identical(next, _player) ||
        player.state.duration <= Duration.zero) {
      await _reopen(Duration(milliseconds: (position * 1000).round()));
      return;
    }
    // 只清预开记录，不丢播放器：_dropStandby 会停掉并释放
    // 这个即将接管的实例。
    _standbyExpiryTimer?.cancel();
    _standbyExpiryTimer = null;
    _cancelStandbyIdle();
    _standbySeasonId = '';
    _standbyPlan = null;
    _standbyIndex = -1;
    _standbyIntroSeconds = 0;
    _standbyOpen = false;
    final ticket = ++_generation;
    final previous = _player;
    final volume = previous.state.volume;
    _seekSequence++;
    _seekWatchdog?.cancel();
    _pendingError = false;
    _errorTimer?.cancel();
    _health.reset();
    _hardwareDecode.reset();
    _videoOutputSession = '';
    _player = next;
    _standby = previous;
    _resumePosition = position;
    _openedIndex = _index;
    _acceptErrors = true;
    _bind();
    _notify();
    final stopping = previous.stop().catchError((Object _) {});
    try {
      await _configure(next, plan);
      if (!_current(ticket)) return;
      await _limitCache(next, !_engaged);
      await _prepareVolumeMax(next);
      await next.setVolume(clampVolume(volume, boost: volumeBoost));
      await next.open(
        Media(
          _mediaUrl(next, plan),
          httpHeaders: plan.headers,
          start: position > 0
              ? Duration(milliseconds: (position * 1000).round())
              : null,
          extras: _mediaExtras(
            'ep:$_index:${++_queueSequence}',
            detail.drama,
            detail.episodes[_index],
            plan: plan,
          ),
        ),
        play: _foreground && _playIntent,
      );
      if (!_current(ticket)) return;
      await _applySubtitles(next, plan);
      _openedIndex = _index;
      _health.reset();
    } catch (_) {
      if (_current(ticket)) _queueRecovery('open_exception');
    } finally {
      await stopping;
    }
  }

  Future<void> _swap(int index, bool playWhenReady) async {
    final plan = _standbyPlan!;
    final next = _standby!;
    final introSeconds = _standbyIntroSeconds;
    final previous = _player;
    final previousPlan = _plan;
    final volume = previous.state.volume;
    unawaited(saveProgress());
    _preloader.pause();
    final ticket = ++_generation;
    _seekSequence++;
    _seekWatchdog?.cancel();
    _pendingError = false;
    _errorTimer?.cancel();
    _health.reset();
    _recovery.reset();
    _resetSkipEpisodeState();
    _playIntent = playWhenReady;
    _requestedStart = 0;
    _openedAt = 0;
    _resumePosition = introSeconds.toDouble();
    _seekAllowDropUntil = null;
    _index = index;
    _audioDetected = false;
    _resetSkip();
    _error = null;
    _localFailure = false;
    _loginRequired = false;
    _loading = false;
    _standbyExpiryTimer?.cancel();
    _standbyExpiryTimer = null;
    _standbyPlan = null;
    _standbyIndex = -1;
    _standbySeasonId = '';
    _standbyIntroSeconds = 0;
    _standbyOpen = false;
    _player = next;
    _standby = previous;
    _plan = plan;
    _bind();
    _openedIndex = index;
    _acceptErrors = true;
    _applyIntroNotice(introSeconds);
    final stopping = previous.stop().catchError((Object _) {});
    if (previousPlan != null) unawaited(_release(previousPlan.session));
    danmaku.setPlan(plan);
    _notify();
    _syncDanmaku();
    try {
      await _limitCache(next, false);
      await _prepareVolumeMax(next);
      await next.setVolume(clampVolume(volume, boost: volumeBoost));
      await _setRate(_rate);
      await stopping;
      await _selectAudio(next, true);
      await _applySubtitles(next, plan);
      if (_current(ticket) && _foreground && _playIntent) await next.play();
    } catch (_) {
      if (_current(ticket)) _queueRecovery('open_exception');
    }
  }

  void _prime() {
    if (_closed || !_preloader.ready || !store.playbackPreferences.preload) {
      return;
    }
    // 预开节流门（305）：当前集缓冲领先 ≥8 秒才预开下一集
    // （standby 预开/队列入队/下一季首集同门），不抢当前集
    // 带宽；本地集、iOS mpv 队列（领先量不可信）、剩余
    // 不足 8 秒（短剧片尾）、用户暂停（无播放截止期，
    // 暂停中继续预开是既有定版）例外，见
    // preloadPrimeAllowed。
    // 门挡住不丢槽位：buffer/position tick 经 _syncPreload
    // 反复补 prime，领先够了自然预开。解析预载窗口
    // （后 5 集/Python 只下一集）不受此门影响。
    final primeState = player.state;
    final primeDurationMs = primeState.duration.inMilliseconds;
    if (!preloadPrimeAllowed(
      aheadMs:
          primeState.buffer.inMilliseconds - primeState.position.inMilliseconds,
      remainingMs: primeDurationMs > 0
          ? _effectiveEndMs(primeDurationMs) -
                primeState.position.inMilliseconds
          : 0,
      buffering: primeState.buffering,
      local: local,
      aheadTrustworthy: player.platform is! IOSMpvQueuePlayer,
      paused: !_playIntent,
    )) {
      return;
    }
    final next = _index + 1;
    if (next >= detail.episodes.length) {
      _primeNextSeason();
      return;
    }
    final queue = _queuePlayer;
    if (queue != null) {
      if (_queuedIndex >= 0 ||
          _sleepAtEpisodeEnd ||
          !_autoAdvance ||
          !ready ||
          _openedIndex != _index ||
          // 入队失败冷却期内槽位已重备好也不能立刻再入队，
          // 否则解析-入队失败循环；冷却过后 _syncPreload 补 prime。
          DateTime.now().isBefore(_queueRetryAt)) {
        return;
      }
      final plan = _preloader.take(
        detail.drama,
        detail.episodes[next],
        quality: _quality,
        online: _online,
      );
      if (plan == null) return;
      final tag = 'ep:$next:${++_queueSequence}';
      final intro = _skipRange.intro;
      _queuedIndex = next;
      _queuedIntroSeconds = _skipRange.introSeconds;
      _queuedPlan = plan;
      _queuedTag = tag;
      _queuedAt = DateTime.now();
      _armQueueExpiry();
      unawaited(
        (queue is IOSMpvQueuePlayer
                ? queue.setNextPlan(plan, tag: tag, start: intro)
                : queue.setNextItem(
                    _mediaUrl(player, plan),
                    headers: plan.headers,
                    tag: tag,
                    cacheKey: _cacheKey(detail.drama, detail.episodes[next]),
                    preCache: store.playbackPreferences.preload,
                    subtitles: plan.subtitles,
                    start: intro,
                  ))
            .then((_) {
              if (queue is IOSMpvQueuePlayer && _queuedTag == tag) {
                _diary('[Play] mpv 下一集已提前入队 index=$next');
                unawaited(
                  _recordVideoDiagnostic(
                    'queue ready index=$next prefetched_bytes=${plan.prefetchedBytes} mpv=${queue.runtimeVersion}',
                  ).catchError((Object _) {}),
                );
              }
            })
            .catchError((Object error) {
              unawaited(
                _recordVideoDiagnostic(
                  'queue failed index=$next error=${_diagnostic(error)}',
                ).catchError((Object _) {}),
              );
              if (_queuedTag == tag) {
                _queueRetryAt = DateTime.now().add(const Duration(seconds: 8));
                _dropQueuedNext();
              }
            }),
      );
      return;
    }
    final standby = _standby;
    if (standby == null ||
        _standbyIndex >= 0 ||
        DateTime.now().isBefore(_standbyRetryAt) ||
        store.playbackPreferences.preopen == false) {
      return;
    }
    // 当前集正在重新缓冲（多为拖动 seek 后）时不预开下一集
    // 抢带宽/解码；槽位保留，缓冲结束由 buffering 监听补 prime。
    if (player.state.buffering) return;
    _standbyIndex = next;
    final plan = _preloader.take(
      detail.drama,
      detail.episodes[next],
      quality: _quality,
      online: _online,
    );
    if (plan == null) {
      _standbyIndex = -1;
      return;
    }
    _standbyPlan = plan;
    _standbySeasonId = detail.drama.id;
    _standbyIntroSeconds = _skipRange.introSeconds;
    _armStandbyExpiry(plan);
    unawaited(
      _open(
        standby,
        plan,
        drama: detail.drama,
        episode: detail.episodes[next],
        start: _skipRange.intro,
      ),
    );
  }

  /// 本季最后一集时，把下一季第 1 集提前备好：一口气跨季连播，
  /// 播完直接接上，不走换季加载。队列播放器（Exo/iOS）排进播放
  /// 队列，standby 播放器（mpv）预开，两种都与同季切集同路。
  void _primeNextSeason() {
    final season = detail.nextSeason;
    final cached = _nextSeasonDetail;
    if (season == null ||
        cached == null ||
        cached.drama.id != season.drama.id ||
        cached.episodes.isEmpty ||
        !ready ||
        _openedIndex != _index) {
      return;
    }
    // 记住的播放线路优先，与手动换季一致；排队的首集必须来自该线路。
    final remembered = store.playLineOf(season.drama.id);
    final line = cached.playLines
        .where((item) => item.id == remembered)
        .firstOrNull;
    final seasonDetail = DramaDetail(
      cached.drama,
      line?.episodes ?? cached.episodes,
      warning: cached.warning,
      seasons: detail.seasons,
      playLines: cached.playLines,
      lineId: line?.id ?? cached.lineId,
    );
    if (seasonDetail.episodes.isEmpty) return;
    final queue = _queuePlayer;
    if (queue != null) {
      // 队列项可以早排：播放器自己决定何时缓冲下一项，不占解码器，
      // 不必等片尾 90 秒（等太晚计划槽位 2 分钟过期还要重解析）。
      if (_queuedIndex >= 0 ||
          _sleepAtEpisodeEnd ||
          !_autoAdvance ||
          DateTime.now().isBefore(_queueRetryAt) ||
          store.playbackPreferences.preopen == false) {
        return;
      }
      final plan = _preloader.take(
        seasonDetail.drama,
        seasonDetail.episodes.first,
        quality: _quality,
        online: _online,
      );
      if (plan == null) return;
      final tag = 'season:${season.drama.id}:0:${++_queueSequence}';
      // 下一季首集的片头按新季自己的按剧设置，不能套本季 _skipRange。
      final nextSkip = store.dramaSkip(seasonDetail.drama.id);
      _queuedIndex = 0;
      _queuedIntroSeconds = nextSkip.introSeconds;
      _queuedPlan = plan;
      _queuedTag = tag;
      _queuedAt = DateTime.now();
      _armQueueExpiry();
      _queuedSeasonDetail = seasonDetail;
      _diary('[Play] ${season.label}首集已排入队列，跨季连播');
      unawaited(
        (queue is IOSMpvQueuePlayer
                ? queue.setNextPlan(plan, tag: tag, start: nextSkip.intro)
                : queue.setNextItem(
                    _mediaUrl(player, plan),
                    headers: plan.headers,
                    tag: tag,
                    start: nextSkip.intro,
                    cacheKey: _cacheKey(
                      seasonDetail.drama,
                      seasonDetail.episodes.first,
                    ),
                    preCache: store.playbackPreferences.preload,
                    subtitles: plan.subtitles,
                  ))
            .catchError((Object error) {
              if (_queuedTag == tag) {
                _queueRetryAt = DateTime.now().add(const Duration(seconds: 8));
                _dropQueuedNext();
              }
            }),
      );
      return;
    }
    final standby = _standby;
    final state = player.state;
    if (!state.playing ||
        state.buffering ||
        state.duration <= Duration.zero ||
        state.position <
            Duration(
                  milliseconds: _effectiveEndMs(state.duration.inMilliseconds),
                ) -
                const Duration(seconds: 90)) {
      return;
    }
    if (standby == null ||
        _standbyIndex >= 0 ||
        DateTime.now().isBefore(_standbyRetryAt) ||
        store.playbackPreferences.preopen == false) {
      return;
    }
    _standbyIndex = 0;
    final plan = _preloader.take(
      seasonDetail.drama,
      seasonDetail.episodes.first,
      quality: _quality,
      online: _online,
    );
    if (plan == null) {
      _standbyIndex = -1;
      return;
    }
    _standbyPlan = plan;
    _standbySeasonId = season.drama.id;
    _standbyIntroSeconds = store.dramaSkip(season.drama.id).introSeconds;
    _armStandbyExpiry(plan);
    unawaited(
      _open(
        standby,
        plan,
        drama: seasonDetail.drama,
        episode: seasonDetail.episodes.first,
        start: Duration(seconds: _standbyIntroSeconds),
      ),
    );
  }

  void _handleQueueTransition(({String tag, bool auto}) event) {
    if (_closed || _queuedPlan == null || event.tag != _queuedTag) return;
    if (player.platform is IOSMpvQueuePlayer) {
      _diary('[Play] mpv 队列切集 index=$_queuedIndex auto=${event.auto}');
      unawaited(
        _recordVideoDiagnostic(
          'queue transition index=$_queuedIndex auto=${event.auto}',
        ).catchError((Object _) {}),
      );
    }
    _commitQueuedTransition(index: _queuedIndex, playWhenReady: _playIntent);
  }

  void _commitQueuedTransition({
    required int index,
    required bool playWhenReady,
  }) {
    final plan = _queuedPlan;
    if (plan == null || _closed) return;
    final introSeconds = _queuedIntroSeconds;
    _queueRetryAt = DateTime(2000);
    final previousPlan = _plan;
    // 手动切集（advance）与自动连播一样先存上一集进度；
    // player 位置已切到下一集时靠 _effectivePosition 的
    // 异常回落保护取续播点。
    unawaited(saveProgress());
    _queueExpiryTimer?.cancel();
    _queueExpiryTimer = null;
    _queuedPlan = null;
    _queuedIndex = -1;
    _queuedIntroSeconds = 0;
    _queuedTag = '';
    final seasonDetail = _queuedSeasonDetail;
    _queuedSeasonDetail = null;
    if (seasonDetail != null) {
      // 跨季：整表换成新季，后续预载/选集/进度都按新季走。
      // 换表即钳 _index 到新季范围，中间任何 getter 都不越界。
      detail = seasonDetail;
      _index = seasonDetail.episodes.isEmpty
          ? 0
          : index.clamp(0, seasonDetail.episodes.length - 1);
      _skipRange = store.dramaSkip(detail.drama.id);
      _nextSeasonDetail = null;
      _nextSeasonLoading = false;
      _triedLines.clear();
      _triedSources.clear();
      _diary('[Play] 已跨季连播到 ${seasonDetail.drama.title}');
    }
    _preloader.pause();
    _triedLines.clear();
    _triedSources.clear();
    ++_generation;
    _seekSequence++;
    _seekWatchdog?.cancel();
    _pendingError = false;
    _errorTimer?.cancel();
    _health.reset();
    _recovery.reset();
    _resetSkipEpisodeState();
    _playIntent = playWhenReady;
    _requestedStart = 0;
    _openedAt = 0;
    _resumePosition = introSeconds.toDouble();
    _seekAllowDropUntil = null;
    _index = detail.episodes.isEmpty
        ? 0
        : index.clamp(0, detail.episodes.length - 1);
    _openedIndex = _index;
    _audioDetected = false;
    _resetSkip();
    _error = null;
    _localFailure = false;
    _loginRequired = false;
    _loading = false;
    _plan = plan;
    _acceptErrors = true;
    if (introSeconds > 0) {
      _awaitingQueuedDuration = true;
      _queuedPreviousDuration = player.state.duration;
    }
    _applyIntroNotice(introSeconds, deferGuard: true);
    if (previousPlan != null) unawaited(_release(previousPlan.session));
    unawaited(_applySubtitles(player, plan));
    danmaku.setPlan(plan);
    _notify();
    _syncDanmaku();
  }

  void _standbyError(Player target, Object error) {
    if (_closed || !identical(_standby, target) || _standbyPlan == null) {
      return;
    }
    _diary('[Play] standby 预开报错，丢弃并冷却 30 秒：${_diagnostic(error)}');
    _standbyRetryAt = DateTime.now().add(const Duration(seconds: 30));
    _dropStandby();
  }

  /// 计划有效期：min(8 分钟, 凭证 expiresAt-5 秒)。
  /// expiresAt 为 0（无凭证期限）时只按 8 分钟。
  Duration _planTtl(PlaybackPlan plan) {
    var ttl = const Duration(minutes: 8);
    if (plan.expiresAt > 0) {
      final auth = DateTime.fromMillisecondsSinceEpoch(
        plan.expiresAt,
      ).subtract(const Duration(seconds: 5)).difference(DateTime.now());
      if (auth < ttl) ttl = auth;
    }
    return ttl;
  }

  bool _planExpired(PlaybackPlan plan, DateTime armedAt) =>
      DateTime.now().difference(armedAt) > const Duration(minutes: 8) ||
      (plan.expiresAt > 0 &&
          DateTime.now().isAfter(
            DateTime.fromMillisecondsSinceEpoch(
              plan.expiresAt,
            ).subtract(const Duration(seconds: 5)),
          ));

  /// 队列项过期清理不能只靠 _syncPreload tick：暂停时
  /// position/buffer 流停了没人调用，签名过期的队列项会
  /// 一直占着。排队时按 min(8 分钟, 凭证到期-5 秒) 挂
  /// 定时器，到期丢弃并 _syncPreload 重新排新鲜的。
  void _armQueueExpiry() {
    _queueExpiryTimer?.cancel();
    final plan = _queuedPlan;
    if (plan == null) return;
    final ttl = _planTtl(plan);
    _queueExpiryTimer = Timer(ttl.isNegative ? Duration.zero : ttl, () {
      _queueExpiryTimer = null;
      if (_closed || !identical(_queuedPlan, plan)) return;
      _diary('[Play] 队列下一集已过期，清理并重排');
      _dropQueuedNext();
      _syncPreload();
    });
  }

  /// standby 同口径：预开时按凭证到期挂定时器，不只靠
  /// _syncPreload tick 查 8 分钟（暂停时 tick 停，过期
  /// standby 会被 swap 过去播坏地址）。到期丢弃并重排。
  void _armStandbyExpiry(PlaybackPlan plan) {
    _standbyExpiryTimer?.cancel();
    _standbyAt = DateTime.now();
    final ttl = _planTtl(plan);
    _standbyExpiryTimer = Timer(ttl.isNegative ? Duration.zero : ttl, () {
      _standbyExpiryTimer = null;
      if (_closed || !identical(_standbyPlan, plan)) return;
      _diary('[Play] standby 下一集已过期，清理并重排');
      _dropStandby();
      _syncPreload();
    });
  }

  void _dropQueuedNext() {
    _queueExpiryTimer?.cancel();
    _queueExpiryTimer = null;
    _queuedSeasonDetail = null;
    final plan = _queuedPlan;
    final hadQueued =
        _queuedIndex >= 0 || plan != null || _queuedTag.isNotEmpty;
    _queuedPlan = null;
    _queuedIndex = -1;
    _queuedIntroSeconds = 0;
    _queuedTag = '';
    if (hadQueued) {
      unawaited(_queuePlayer?.clearNextItem().catchError((Object _) {}));
    }
    if (plan != null) unawaited(_release(plan.session));
  }

  Future<void> _open(
    Player standby,
    PlaybackPlan plan, {
    Drama? drama,
    Episode? episode,
    Duration start = Duration.zero,
  }) async {
    // 预开竞态：每个 await 后查 plan 仍是当前 standby，
    // 期间被丢弃/换集/过期就立即停掉，不让旧预开继续占
    // 解码器与带宽、更不能在 swap 后误停正在播的播放器。
    bool stale() => _closed || !identical(_standbyPlan, plan);
    Future<bool> abortIfStale() async {
      if (!stale()) return false;
      if (_standbyPlan == null &&
          identical(_standby, standby) &&
          !identical(_player, standby)) {
        await standby.stop().catchError((Object _) {});
      }
      return true;
    }

    try {
      if (await abortIfStale()) return;
      await _configure(standby, plan);
      if (await abortIfStale()) return;
      await _limitCache(standby, true);
      if (await abortIfStale()) return;
      await _selectAudio(standby, false);
      if (await abortIfStale()) return;
      await standby.open(
        Media(
          plan.url,
          httpHeaders: plan.headers,
          start: start > Duration.zero ? start : null,
          extras: drama != null && episode != null
              ? {
                  'cacheKey': _cacheKey(drama, episode),
                  'preCache': store.playbackPreferences.preload,
                  if (plan.subtitles.isNotEmpty)
                    'subtitles': [
                      for (final subtitle in plan.subtitles) subtitle.toJson(),
                    ],
                }
              : null,
        ),
        play: false,
      );
      if (await abortIfStale()) return;
      await _applySubtitles(standby, plan);
      if (await abortIfStale()) return;
    } catch (_) {
      if (stale()) {
        await abortIfStale();
        return;
      }
      if (identical(_standbyPlan, plan)) {
        // 预开失败加冷却：不加的话 _syncPreload 立刻重排，
        // 解析+预开失败循环烧流量与站源凭证。
        _standbyRetryAt = DateTime.now().add(const Duration(seconds: 30));
        _dropStandby();
      }
      return;
    }
    if (_closed || !identical(_standbyPlan, plan)) return;
    _standbyOpen = true;
    _standbyAt = DateTime.now();
    _notify();
  }

  void _dropStandby() {
    _standbyExpiryTimer?.cancel();
    _standbyExpiryTimer = null;
    _cancelStandbyIdle();
    _standbySeasonId = '';
    final plan = _standbyPlan;
    final opened = _standbyOpen || plan != null;
    _standbyPlan = null;
    _standbyIndex = -1;
    _standbyIntroSeconds = 0;
    _standbyOpen = false;
    if (opened) unawaited(_standby?.stop().catchError((Object _) {}));
    if (plan != null) unawaited(_release(plan.session));
  }

  Future<void> _limitCache(Player target, bool limited) async {
    final platform = target.platform;
    if (platform is! NativePlayer) return;
    await platform.setProperty(
      'demuxer-max-bytes',
      '${(limited ? 4 : 64) * 1024 * 1024}',
    );
    // demuxer-max-back-bytes 默认 50MB：只限前向缓存时，
    // 已播内容仍在播放器里驻留几十 MB，standby 预开与当前
    // 播放叠加后内存只涨不落。回退只留够短回跳的量。
    await platform.setProperty(
      'demuxer-max-back-bytes',
      '${(limited ? 2 : 16) * 1024 * 1024}',
    );
  }

  Future<int?> networkSpeed() async {
    final platform = player.platform;
    if (_closed || local) return null;
    if (platform is! NativePlayer && platform is! SeamlessQueuePlayer) {
      return null;
    }
    if (_speedReading || _loading || !_foreground || !player.state.playing) {
      return _networkSpeed;
    }
    final resumeAt = _speedResumeAt;
    if (resumeAt != null) {
      final progressed =
          player.state.position > resumeAt + const Duration(milliseconds: 500);
      if (!progressed && DateTime.now().isBefore(_speedResumeDeadline!)) {
        return _networkSpeed;
      }
      _speedResumeAt = null;
      _speedResumeDeadline = null;
    }
    if (player.state.buffering) return _networkSpeed;
    _speedReading = true;
    try {
      final int? speed;
      if (platform is SeamlessQueuePlayer) {
        speed = await (platform as SeamlessQueuePlayer)
            .networkSpeedBytesPerSecond();
      } else {
        final value = await (platform as NativePlayer).getProperty(
          'cache-speed',
        );
        speed = double.tryParse(value)?.round();
      }
      if (speed != null) _networkSpeed = speed;
      return _networkSpeed;
    } catch (_) {
      return _networkSpeed;
    } finally {
      _speedReading = false;
    }
  }

  Future<void> _selectAudio(Player target, bool enabled) async {
    final platform = target.platform;
    if (platform is! NativePlayer || (!Platform.isIOS && !Platform.isLinux)) {
      return;
    }
    await platform.setProperty('aid', enabled ? 'auto' : 'no');
  }

  Future<void> _fallbackEngine(String reason) async {
    final create = _nativeFallback;
    if (_closed || _engineFellBack || create == null || _queuePlayer == null) {
      return;
    }
    final ticket = ++_generation;
    _engineFellBack = true;
    _acceptErrors = false;
    _pendingError = false;
    _errorTimer?.cancel();
    final position = currentPosition;
    final plan = _plan;
    final previous = _player;
    _diary('[Play] ExoPlayer 播放失败（$reason），改用 mpv 继续播放');
    _dropQueuedNext();
    _dropStandby();
    final next = create();
    _player = next;
    _bind();
    _notify();
    var failed = false;
    try {
      await _prepareVolumeMax(next);
      await next.setVolume(clampVolume(_unmutedVolume, boost: volumeBoost));
      if (!_current(ticket)) return;
      if (plan != null) {
        await _configure(next, plan);
        if (!_current(ticket)) return;
        await _limitCache(next, !_engaged);
        if (!_current(ticket)) return;
        await next.open(
          Media(
            _mediaUrl(next, plan),
            httpHeaders: plan.headers,
            start: position > 0
                ? Duration(milliseconds: (position * 1000).round())
                : null,
            extras: _mediaExtras(
              'ep:$_index:${++_queueSequence}',
              detail.drama,
              detail.episodes[_index],
              plan: plan,
            ),
          ),
          play: _foreground && _playIntent,
        );
        if (!_current(ticket)) return;
        _openedIndex = _index;
        _health.reset();
        await _applySubtitles(next, plan);
        await _setRate(_rate);
        if (!_current(ticket)) return;
        _loading = false;
        danmaku.setPlan(plan);
        _syncDanmaku();
      }
    } catch (_) {
      failed = true;
      if (_current(ticket)) {
        _acceptErrors = true;
        _syncHealthTimer();
        _queueRecovery('engine_fallback');
      }
    } finally {
      unawaited(previous.dispose().catchError((Object _) {}));
    }
    if (failed || !_current(ticket)) return;
    _acceptErrors = true;
    _notify();
  }

  void start(int index, {double position = 0}) {
    if (!_usable) return;
    final wasEngaged = _engaged;
    _engaged = true;
    // 预开句柄此时才真正成为当前播放，注册 CurrentPlayback
    // （预览会话由注册方守卫挡下）。
    onEngaged?.call();
    if (index != _index ||
        (position - _requestedStart).abs() > .5 ||
        _error != null) {
      unawaited(play(index, position: position));
      return;
    }
    _playIntent = true;
    if (!wasEngaged) unawaited(_limitCache(player, false));
    if (ready) {
      unawaited(player.play());
      if (!wasEngaged && _appliedIntroSeconds > 0) {
        _emitSkipNotice(tr('已跳过片头'));
      }
    }
    _notify();
  }

  Future<void> retry() {
    _triedLines.clear();
    _triedSources.clear();
    return play(_index, position: currentPosition, playWhenReady: true);
  }

  Future<void> retryFromStart() {
    _triedLines.clear();
    _triedSources.clear();
    return play(_index, applyIntro: false);
  }

  Future<void> switchOnline() {
    _online = true;
    return retry();
  }

  /// 报错浮层能不能给手动换源入口：本地/直连/需登录
  /// 换站没意义，其余（包括失败模式关闭时）都给——手动点
  /// 就是明确同意，不受自动换线/换站开关限制。
  bool get canSwitchSourceManually =>
      !preview && !directPlayback && !_localFailure && !_loginRequired;

  /// 手动换源：聚搜同名剧换到其他站点同集续播（与自动换站
  /// 同一路径）。找不到可用站点时恢复报错态，不留空白页。
  Future<void> switchSourceManually() async {
    if (!canSwitchSourceManually || _switchingSource) return;
    final error = _error;
    _triedLines.clear();
    _triedSources.clear();
    final ok = await _switchSourceAuto(currentPosition, _generation);
    if (ok || _closed) return;
    _loading = false;
    _error = error ?? tr('其他站源没有找到同名剧');
    _notify();
  }

  Future<bool> next() async {
    if (hasNext) {
      await play(_index + 1);
      return true;
    }
    // 本季最后一集：下一集就是下一季首集。已排进队列时 play(0)
    // 会命中队列无缝切过去；没排上则走换季加载。
    if (detail.nextSeason == null) return false;
    if (_queuedSeasonDetail != null && _queuedIndex == 0 && !_online) {
      await play(0);
    } else {
      // standby 已预开下一季首集时 _switchSeason 会保留它直接 swap。
      await _playNextSeason();
    }
    return true;
  }

  Future<bool> previous() async {
    if (!hasPrevious) return false;
    await play(_index - 1);
    return true;
  }

  void togglePlayback() {
    // 加载中 player.state.playing 还不是意图：点暂停/播放要翻
    // _playIntent，open 时按意图决定播停。此前 toggle 在
    // !ready 时被静默吞掉，加载完仍擅自开播。
    if (!ready && _loading && _error == null) {
      if (!_usable) return;
      _playIntent = !_playIntent;
      _notify();
      return;
    }
    // 缓冲/卡顿时 ExoPlayer 的 isPlaying 为 false（playWhenReady
    // 仍为真），按 player.state.playing 翻转会把「暂停」误判成
    // 继续播放（中心钮/OK 按了不暂停）。翻转一律以意图为准。
    _setPlaying(!_playIntent, toggle: true);
  }

  void setPlaying(bool playing) => _setPlaying(playing);

  void _setPlaying(bool playing, {bool toggle = false}) {
    if (!_usable) return;
    if (!ready) {
      if (!toggle && _loading && _error == null && _playIntent != playing) {
        _playIntent = playing;
        _notify();
      }
      return;
    }
    endBoost();
    _playIntent = playing;
    _health.reset();
    if (_playIntent) {
      _cancelStandbyIdle();
      final paused = _takePausedSeconds();
      if (paused >= 5) _diary('[Play] 恢复播放，已暂停 $paused 秒');
      if (!local && paused >= 5) _armResumeWatchdog();
      _holdNetworkSpeed();
    } else {
      _cancelResumeWatchdog();
      _pausedSince = DateTime.now();
      _scheduleStandbyIdle();
    }
    if (_playIntent && player.state.completed) {
      unawaited(play(_index));
      return;
    }
    if (_playIntent && _staleAudio) {
      _staleAudio = false;
      final position = _effectivePosition(player.state.position);
      if (player.state.duration > Duration.zero && position > Duration.zero) {
        final target = player;
        final generation = _generation;
        unawaited(
          target
              .seek(position)
              .then((_) async {
                if (_current(generation) &&
                    _playIntent &&
                    !target.state.playing) {
                  await target.play();
                }
              })
              .catchError((Object _) {}),
        );
      } else {
        unawaited(player.play());
      }
    } else {
      // 不用 playOrPause()：它按内核当前 playing 再翻一次，
      // 缓冲时 playing=false 会把刚下的暂停指令翻回播放。
      unawaited(playing ? player.play() : player.pause());
    }
    if (!_playIntent) unawaited(saveProgress());
    _syncDanmaku();
    _notify();
  }

  int _takePausedSeconds() {
    final since = _pausedSince;
    _pausedSince = null;
    if (since == null) return 0;
    return DateTime.now().difference(since).inSeconds;
  }

  void _armResumeWatchdog() {
    _cancelResumeWatchdog();
    final position = player.state.position;
    _resumeTimer = Timer(const Duration(seconds: 5), () {
      _resumeTimer = null;
      if (_closed || !_playIntent) return;
      final current = player.state.position;
      if (current > position) return;
      if (current != position &&
          _isUnexpectedPositionDrop(current) &&
          current > const Duration(seconds: 1)) {
        return;
      }
      _diary('[Play] 恢复后 5 秒没有进展，重新加载当前集');
      unawaited(_reviveCurrent());
    });
  }

  void _cancelResumeWatchdog() {
    _resumeTimer?.cancel();
    _resumeTimer = null;
  }

  Future<void> _reviveCurrent() =>
      _reopen(Duration(milliseconds: (_resumePosition * 1000).round()));

  Future<void> _reopen(Duration target) async {
    final position = target.inMilliseconds / 1000;
    final generation = _generation;
    final index = _index;
    final plan = _plan;
    if (plan == null || plan.local || plan.url.isEmpty) {
      if (!local) await play(index, position: position);
      return;
    }
    var failed = false;
    // 与 play() 的 open 同走 _serialize 且核对 generation：
    // 看门狗触发重开时用户可能已切集，不串行会与新集 open
    // 交错、把旧集画面盖回新集，_openedIndex 还错记成新集。
    await _serialize(() async {
      if (!_current(generation) || !identical(_plan, plan)) return;
      _resumePosition = position;
      _seekAllowDropUntil = null;
      try {
        _health.reset();
        _staleAudio = false;
        // 重开也要按当前 plan 重写 demuxer 配置：解密 key/
        // protocol_whitelist/vid 可能还是上一集/standby 的，
        // 不重写会串 key 解不开或白名单挡住本集协议。
        await _configure(player, plan);
        if (!_current(generation) || !identical(_plan, plan)) return;
        await player.open(
          Media(
            _mediaUrl(player, plan),
            httpHeaders: plan.headers,
            start: position > 0
                ? Duration(milliseconds: (position * 1000).round())
                : null,
            extras: _mediaExtras(
              'ep:$index:${++_queueSequence}',
              detail.drama,
              detail.episodes[index],
              plan: plan,
            ),
          ),
          play: _foreground && _playIntent,
        );
        if (!_current(generation)) return;
        await _applySubtitles(player, plan);
        _dropQueuedNext();
        _openedIndex = index;
      } catch (_) {
        failed = true;
      }
    });
    // play() 内部也要 _serialize，必须在串行段外调用防自锁。
    if (failed && _current(generation)) {
      await play(index, position: position);
    }
  }

  void _scheduleStandbyIdle() {
    _cancelStandbyIdle();
    if (_standby == null) return;
    _standbyIdleTimer = Timer(const Duration(minutes: 1), () {
      _standbyIdleTimer = null;
      // 报错停下时 _playIntent 可能仍为真，同样要释放；
      // 已重试恢复播放（无 error 且有播放意图）才保留。
      if (_closed || (_playIntent && _error == null) || _standbyIndex < 0) {
        return;
      }
      _dropStandby();
    });
  }

  void _cancelStandbyIdle() {
    _standbyIdleTimer?.cancel();
    _standbyIdleTimer = null;
  }

  Future<bool> seekTo(Duration target) async {
    if (!_usable || !ready) return false;
    // 显式拖动后不再按续播点预置片尾跳过（见 _checkSkip）。
    _outroResumeCheckPending = false;
    _appliedIntroSeconds = 0;
    _awaitingQueuedDuration = false;
    final trigger = outroTriggerSeconds(
      introSeconds: _skipRange.introSeconds,
      outroSeconds: _skipRange.outroSeconds,
      durationSeconds: player.state.duration.inSeconds,
    );
    if (trigger != null) {
      final targetSec = target.inMilliseconds / 1000.0;
      if (targetSec >= trigger) {
        _outroArmed = false;
        _outroSuppressedBySeek = true;
      } else if (targetSec < trigger - 1) {
        _outroSuppressedBySeek = false;
        _outroArmed = true;
        _outroSkipped = false;
      }
    }
    // seek 到缓冲外要重新拉流：暂停在途下一集解析给当前集
    // 让带宽（已入槽的保留，pause 不清槽）；缓冲领先恢复后
    // _syncPreload 会重新排队。缓冲内 seek 不打扰预载。
    // Go 后台预取另有分片级让路，不靠这里取消。
    final seekState = player.state;
    if (_preloader.busy &&
        (target > seekState.buffer + const Duration(seconds: 1) ||
            target < seekState.position - const Duration(seconds: 15))) {
      _preloader.pause();
    }
    _cancelResumeWatchdog();
    final ticket = ++_seekSequence;
    final generation = _generation;
    final previousResume = _resumePosition;
    _resumePosition = target.inMilliseconds / 1000;
    _seekAllowDropUntil = DateTime.now().add(const Duration(seconds: 3));
    danmaku.beginSeek();
    var succeeded = false;
    try {
      await player.seek(target);
      succeeded = true;
    } catch (error) {
      if (!_closed && ticket == _seekSequence && generation == _generation) {
        _resumePosition = previousResume;
        _seekAllowDropUntil = null;
      }
      _diary('[Play] 跳转失败 目标=${target.inSeconds}s：$error');
    } finally {
      if (!_closed && ticket == _seekSequence && generation == _generation) {
        danmaku.endSeek(succeeded ? target : player.state.position);
      }
    }
    if (succeeded && ticket == _seekSequence) _watchSeek(target);
    return succeeded;
  }

  void _watchSeek(Duration target) {
    _seekWatchdog?.cancel();
    final ticket = _seekSequence;
    Duration? settled;
    _seekWatchdog = Timer(const Duration(milliseconds: 2500), () {
      if (!_seekWatchStillValid(ticket)) return;
      settled = player.state.position;
      _seekWatchdog = Timer(const Duration(milliseconds: 2500), () {
        _seekWatchdog = null;
        if (!_seekWatchStillValid(ticket)) return;
        final position = player.state.position;
        if ((position - target).abs() <= const Duration(seconds: 2)) return;
        if (position > settled! + const Duration(milliseconds: 800)) return;
        _diary(
          '[Play] 跳转未生效 目标=${target.inSeconds}s '
          '位置=${position.inSeconds}s，重新打开当前线路',
        );
        unawaited(_reopen(target));
      });
    });
  }

  bool _seekWatchStillValid(int ticket) =>
      !_closed &&
      ticket == _seekSequence &&
      _playIntent &&
      _foreground &&
      !_loading &&
      _error == null;

  Duration? seekBy(int seconds) {
    final duration = player.state.duration;
    if (!ready || duration <= Duration.zero) return null;
    final base = _effectivePosition(player.state.position);
    final target = Duration(
      milliseconds: (base.inMilliseconds + seconds * 1000).clamp(
        0,
        duration.inMilliseconds,
      ),
    );
    unawaited(seekTo(target));
    return target;
  }

  Future<void> _setRate(double value) {
    _rates = _rates
        .catchError((Object _) {})
        .then((_) => player.setRate(value));
    return _rates.catchError((Object _) {});
  }

  void beginBoost() {
    if (!ready || _boostTimer != null || _boosting) return;
    _boostTimer = Timer(const Duration(milliseconds: 350), () {
      _boostTimer = null;
      if (_closed ||
          !ready ||
          !player.state.playing ||
          player.state.completed) {
        return;
      }
      _boosting = true;
      unawaited(_setRate(_rate));
      _notify();
    });
  }

  void holdBoost() {
    if (!_usable || _boosting) return;
    _boostTimer?.cancel();
    _boostTimer = null;
    _boosting = true;
    unawaited(_setRate(_rate));
    _notify();
  }

  void setBoostLocked(bool locked) {
    if (_boostLocked == locked) return;
    if (locked) {
      holdBoost();
      _boostLocked = true;
      _notify();
    } else {
      _boostLocked = false;
      endBoost();
      _notify();
    }
  }

  void setLocked(bool locked) {
    if (_locked == locked) return;
    _locked = locked;
    _notify();
  }

  bool endBoost() {
    if (_boostLocked) return false;
    final boosted = _boosting;
    _boostTimer?.cancel();
    _boostTimer = null;
    _boosting = false;
    if (boosted) {
      unawaited(_setRate(_speed));
      _notify();
    }
    return boosted;
  }

  void setVolume(double value) {
    final volume = clampVolume(value, boost: volumeBoost);
    if (volume > 0) {
      _unmutedVolume = volume;
      _volumeTimer?.cancel();
      _volumeTimer = Timer(const Duration(milliseconds: 500), _saveVolume);
    }
    _applyVolume(volume);
  }

  void _saveVolume() {
    _volumeTimer = null;
    unawaited(store.setPlayerVolume(_unmutedVolume).catchError((Object _) {}));
  }

  /// mpv 默认 volume-max=130，先放开到 200 才能真正超过；ExoPlayer
  /// 路径由原生 LoudnessEnhancer 提供增益，不走这里。
  Future<void> _prepareVolumeMax(Player target) async {
    final platform = target.platform;
    if (platform is! NativePlayer || !_volumeMaxReady.add(target)) return;
    try {
      await platform.setProperty('volume-max', '${volumeBoostMax.round()}');
    } catch (_) {
      _volumeMaxReady.remove(target);
    }
  }

  void _applyVolume(double volume) {
    if (!player.state.playing) _staleAudio = true;
    final target = player;
    if (target.platform is NativePlayer && !_volumeMaxReady.contains(target)) {
      unawaited(
        _prepareVolumeMax(
          target,
        ).then((_) => target.setVolume(volume)).catchError((Object _) {}),
      );
    } else {
      unawaited(target.setVolume(volume));
    }
  }

  void _syncVolumeBoost() {
    if (_closed || volumeBoost) return;
    if (_unmutedVolume > 100) _unmutedVolume = 100;
    if (player.state.volume > 100) setVolume(100);
  }

  double changeVolume(double delta) {
    final volume = clampVolume(player.state.volume + delta, boost: volumeBoost);
    setVolume(volume);
    return volume;
  }

  double toggleMute() {
    final current = player.state.volume;
    if (current > 0) _unmutedVolume = current;
    final target = current > 0
        ? 0.0
        : clampVolume(_unmutedVolume, boost: volumeBoost);
    _applyVolume(target);
    return target;
  }

  Future<void> _savePreferences(PlaybackPreferences preferences) async {
    if (!_usable) throw StateError(tr('当前用户已变更'));
    await store.setPlaybackPreferences(preferences);
    if (!_usable) throw StateError(tr('当前用户已变更'));
  }

  Future<void> setSpeed(double rawValue) async {
    final value = clampCustomSpeed(rawValue);
    if (value == _speed) return;
    if (!_usable) throw StateError(tr('当前用户已变更'));
    // 先乐观生效再落盘：TV 左右键连发/滑杆连点时下一档的
    // 基数必须是刚设的值，等落盘完成才更新 _speed 会让
    // 快速连按全部算在同一档上、步进丢失。落盘串行化，
    // 避免两次写盘完成顺序颠倒把旧值写回去。
    final previous = _speed;
    _speed = value;
    _speedDirty = true;
    _notify();
    if (!_boosting) unawaited(_setRate(value));
    final preferences = _preferences;
    final write = _speedWrites
        .catchError((Object _) {})
        .then((_) => _savePreferences(preferences));
    _speedWrites = write;
    try {
      await write;
      if (_speed == value) _speedDirty = false;
    } catch (_) {
      if (!_closed && _speed == value) {
        _speed = previous;
        _speedDirty = false;
        _notify();
        if (!_boosting) unawaited(_setRate(previous));
      }
      rethrow;
    }
  }

  Future<void> setVideoFit(VideoFit value) async {
    if (value == _videoFit) return;
    final previous = _videoFit;
    _videoFit = value;
    _notify();
    try {
      await _savePreferences(_preferences);
    } catch (_) {
      if (_videoFit == value) {
        _videoFit = previous;
        _notify();
      }
      rethrow;
    }
  }

  Future<void> setQuality(int value) async {
    if (value == _quality) return;
    _qualityDirty = true;
    try {
      await _savePreferences(_preferences.copyWith(quality: value));
    } catch (_) {
      _qualityDirty = false;
      rethrow;
    }
    _quality = value;
    _qualityDirty = false;
    _preloader.clear();
    if (_plan?.local == true) {
      _dropStandby();
      _dropQueuedNext();
      _notify();
      return;
    }
    _notify();
    await play(
      _index,
      position: currentPosition,
      // 按播放意图而非瞬时 playing：加载中/缓冲中改清晰度
      // 不能把自动播放意图弄丢，暂停中也不能擅自开播。
      playWhenReady: _error != null || _playIntent,
    );
  }

  Future<void> toggleDanmaku() async {
    if (!danmakuSupported) return;
    final enabled = !_danmakuEnabled;
    await _savePreferences(_preferences.copyWith(danmaku: enabled));
    _danmakuEnabled = enabled;
    danmaku.setEnabled(enabled);
    _syncDanmaku();
    _notify();
  }

  Future<void> setDanmakuScale(double value) async {
    final scale = value.clamp(danmakuScaleMin, danmakuScaleMax);
    await _savePreferences(_preferences.copyWith(danmakuScale: scale));
    _notify();
  }

  Future<void> setDanmakuColor(int value) async {
    await _savePreferences(_preferences.copyWith(danmakuColor: value));
    _notify();
  }

  Future<void> setDanmakuOpacity(double value) async {
    final opacity = value.clamp(.1, 1.0);
    await _savePreferences(_preferences.copyWith(danmakuOpacity: opacity));
    _notify();
  }

  Future<void> setDanmakuBold(bool value) async {
    await _savePreferences(_preferences.copyWith(danmakuBold: value));
    _notify();
  }

  Future<void> setDanmakuStroke(double value) async {
    final stroke = value.clamp(danmakuStrokeMin, danmakuStrokeMax);
    await _savePreferences(_preferences.copyWith(danmakuStroke: stroke));
    _notify();
  }

  Future<void> setDanmakuShadow(double value) async {
    final shadow = value.clamp(danmakuShadowMin, danmakuShadowMax);
    await _savePreferences(_preferences.copyWith(danmakuShadow: shadow));
    _notify();
  }

  Future<void> setDanmakuSpeed(double value) async {
    final speed = value.clamp(danmakuSpeedMin, danmakuSpeedMax);
    await _savePreferences(_preferences.copyWith(danmakuSpeed: speed));
    _notify();
  }

  Future<void> setDanmakuCoverage(DanmakuCoverage value) async {
    await _savePreferences(_preferences.copyWith(danmakuCoverage: value));
    _notify();
  }

  Future<void> setDanmakuMerge(DanmakuMerge value) async {
    await _savePreferences(_preferences.copyWith(danmakuMerge: value));
    _notify();
  }

  Future<void> setDanmakuWords(List<String> words) async {
    final normalized = normalizeDanmakuWords(words);
    await _savePreferences(_preferences.copyWith(danmakuWords: normalized));
    _notify();
  }

  Future<void> setDanmakuBlockEnabled(bool enabled) async {
    await _savePreferences(_preferences.copyWith(danmakuBlockEnabled: enabled));
    _notify();
  }

  /// 开关听书模式（持久化）。与存档值比，不与生效值比：
  /// 听剧会话把生效值顶成开，拿生效值守卫会让关开关
  /// 永远存不进去。关掉后停靠小条由应用层环境同步停掉，
  /// 播放页返回也不再停靠。
  Future<void> setListenMode(bool value) async {
    if (value == store.playbackPreferences.listenMode) return;
    await _savePreferences(_preferences.copyWith(listenMode: value));
    _notify();
  }

  /// 播放页调整片头/片尾：按剧记忆（优先于全局默认），立即生效。
  Future<void> setSkipSeconds({int? introSeconds, int? outroSeconds}) async {
    if (!_usable) throw StateError(tr('当前用户已变更'));
    final next = skipRule.copyWith(
      introSeconds: introSeconds,
      outroSeconds: outroSeconds,
    );
    await SkipMemory(store.preferences).save(detail.drama, next);
    // 调大片头/改片尾后允许本集按新值再触发一次。
    if (introSeconds != null &&
        introSeconds > player.state.position.inSeconds) {
      _skipIntroDone = false;
    }
    if (outroSeconds != null) _skipOutroDone = false;
    _notify();
    _checkSkip();
  }

  /// 清除本剧记忆，回到全局默认。
  Future<void> clearSkipMemory() async {
    if (!_usable) throw StateError(tr('当前用户已变更'));
    await SkipMemory(store.preferences).clear(detail.drama);
    _resetSkip();
    _notify();
    _checkSkip();
  }

  void setDocked(bool docked) {
    if (_closed || _docked == docked) return;
    _docked = docked;
    _syncVideoVisibility();
    _sync();
  }

  void setForeground(bool visible) {
    if (_closed) return;
    _setVisible(visible);
    final foreground = visible || _backgroundPlayback;
    if (_foreground == foreground) return;
    _diary(foreground ? '[Play] 应用回到前台' : '[Play] 应用不可见，暂停播放');
    _foreground = foreground;
    _health.reset();
    _sync();
    if (!foreground) {
      endBoost();
      _playIntent = false;
      _pausedSince = DateTime.now();
      _cancelResumeWatchdog();
      _cancelStandbyIdle();
      _dropStandby();
      _dropQueuedNext();
      _preloader.clear();
      unawaited(player.pause());
      unawaited(saveProgress());
      _notify();
    } else {
      _syncHealthTimer();
      _holdNetworkSpeed();
      if (_pendingError) _queueRecovery('foreground_pending_error');
    }
  }

  void _setVisible(bool visible) {
    if (_visible == visible) return;
    _visible = visible;
    if (!visible && _backgroundPlayback) {
      _diary('[Play] 应用不可见，后台继续播放');
    }
    if (!Platform.isIOS) return;
    if (visible) {
      _dropStandby();
      _preloader.clear();
    }
    _syncVideoVisibility();
  }

  void _syncVideoVisibility() {
    // 无条件按 _videoHidden 写 vid：非 iOS 关听剧时 _listenOnly
    // 已为 false，旧守卫会直接 return，vid=no 永远写不回 auto，
    // 永久黑屏。听剧全平台关视频轨省解码，iOS 后台隐藏同理。
    for (final target in [_player, ?_standby]) {
      final platform = target.platform;
      if (platform is! NativePlayer) continue;
      unawaited(
        platform
            .setProperty('vid', _videoHidden ? 'no' : 'auto')
            .catchError((Object _) {}),
      );
    }
  }

  Future<void> saveProgress({bool quiet = false}) async {
    if (preview ||
        !_engaged ||
        _openedIndex < 0 ||
        _openedIndex >= detail.episodes.length ||
        incognito ||
        store.profileEpoch != _epoch) {
      return;
    }
    final position =
        _effectivePosition(player.state.position).inMilliseconds / 1000;
    final duration = player.state.duration.inMilliseconds / 1000;
    if (position < .1) return;
    // 本地/网址直连不写观看历史（source 未注册本也会被 LocalStore 丢弃，
    // 这里显式隔离，防止以后注册同名站源时写脏历史）。
    if (directPlayback) return;
    final key = '${detail.drama.id}:$_openedIndex:$position:$duration';
    if (_savedProgressKey == key &&
        _saveWarning == null &&
        (quiet || !_savedQuietly)) {
      return;
    }
    final entry = WatchEntry(
      drama: repository.catalogUpdates.current(detail.drama),
      episode: detail.episodes[_openedIndex].number,
      position: position,
      duration: duration,
      updatedAt: DateTime.now(),
    );
    try {
      await store.saveWatch(entry, quiet: quiet);
      _savedProgressKey = key;
      _savedQuietly = quiet;
      if (_saveWarning != null) {
        _saveWarning = null;
        _notify();
      }
    } catch (_) {
      if (_saveWarning == null) {
        _saveWarning = tr('观看进度尚未保存，请检查存储空间后重试。');
        _notify();
      }
    }
  }

  @override
  void dispose() {
    if (_disposal != null) return;
    _disposal = _disposeSession();
    unawaited(_disposal);
    super.dispose();
  }

  Future<void> _disposeForAppExit() {
    dispose();
    return _disposal!;
  }

  Future<void> _disposeSession() async {
    final progress = saveProgress();
    _closed = true;
    unawaited(syncWindowOnTopPlaying(this, false));
    skipNotice.dispose();
    _generation++;
    store.removeListener(_accessChanged);
    store.removeListener(_syncDanmakuOptions);
    store.removeListener(_syncVolumeBoost);
    store.removeListener(_syncMedia);
    MediaControls.instance.release(this);
    _saveTimer?.cancel();
    _saveTimer = null;
    _stagger.dispose();
    _healthTimer?.cancel();
    _healthTimer = null;
    _errorTimer?.cancel();
    _boostTimer?.cancel();
    _stallTimer?.cancel();
    _seekWatchdog?.cancel();
    _volumeTimer?.cancel();
    _sleepTimer?.cancel();
    _standbyIdleTimer?.cancel();
    _queueExpiryTimer?.cancel();
    _standbyExpiryTimer?.cancel();
    _resumeTimer?.cancel();
    if (_volumeTimer != null) _saveVolume();
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    for (final subscription in _mpvLogSubscriptions) {
      unawaited(subscription.cancel());
    }
    danmaku.dispose();
    _preloader.dispose();
    final session = _plan?.session ?? '';
    unawaited(_release(session));
    final standbyPlan = _standbyPlan;
    if (standbyPlan != null) unawaited(_release(standbyPlan.session));
    final queuedPlan = _queuedPlan;
    if (queuedPlan != null) unawaited(_release(queuedPlan.session));
    final standby = _standby;
    unawaited(_loader.close().catchError((Object _) {}));
    try {
      await _operations.catchError((Object _) {});
      await _rates.catchError((Object _) {});
      try {
        await player.dispose().catchError((Object _) {});
      } finally {
        await standby?.dispose().catchError((Object _) {});
      }
      await progress.catchError((Object _) {});
    } finally {
      if (Platform.isMacOS || Platform.isLinux) {
        _exitTrackedSessions.remove(this);
      }
    }
  }
}
