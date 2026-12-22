import 'dart:async';

import 'package:flutter/foundation.dart';

import 'core_bridge.dart';
import 'detail_cache_service.dart';
import 'follow_state.dart';
import 'local_store.dart';
import 'models.dart';

class DramaDetails extends ChangeNotifier {
  DramaDetails(this.repository, this.store, Drama drama)
    : _drama = repository.catalogUpdates.current(drama),
      _epoch = store.profileEpoch {
    store.addListener(_onStoreChanged);
    load();
  }
  final AppRepository repository;
  final LocalStore store;
  final int _epoch;
  Drama _drama;
  List<Episode> _episodes = const [];
  List<PlayLine> _playLines = const [];
  String _lineId = '';
  List<DramaSeason> _seasons = const [];
  String _warning = '';
  String? _error;
  String _errorCode = '';
  bool _loading = true;
  bool _refreshing = false;
  bool _seededFromCache = false;
  int _freshRevision = 0;
  Future<void>? _inflightLoad;
  Timer? _metadataTimer;
  int _supplementedGeneration = -1;
  bool _seasonsLoaded = false;
  int _group = 0;
  int _generation = 0;
  bool _disposed = false;

  Drama get drama => _drama;
  List<Episode> get episodes => _episodes;
  List<PlayLine> get playLines => _playLines;
  String get lineId => _lineId;

  /// 切换播放线路：选集随线路更新，并记住选择。
  void selectLine(String lineId) {
    if (lineId == _lineId) return;
    final line = _playLines.where((item) => item.id == lineId).firstOrNull;
    if (line == null) return;
    _lineId = line.id;
    _episodes = line.episodes;
    _group = groupCount == 0 ? 0 : resumeIndex ~/ episodeGroupSize;
    unawaited(store.setPlayLine(_drama.id, line.id).catchError((_) => false));
    _notify();
  }

  List<DramaSeason> get seasons => _seasons;
  String get warning => _warning;
  String? get error => _error;
  String get errorCode => _errorCode;

  /// 首屏加载（无选集可渲染时为真）。缓存命中秒开时为假，
  /// 后台 SWR 刷新走 [refreshing]，不挡渲染与起播。
  bool get loading => _loading;
  bool get refreshing => _refreshing;

  /// 本次详情是否由落盘缓存先行渲染（SWR 替换后仍为真，
  /// 供播放会话同步新选集表/过期 id 重试判定）。
  bool get seededFromCache => _seededFromCache;

  /// 网络新详情成功替换的代次：详情页据此把新选集表
  /// 同步进已起播的会话（无感替换、过期 id 自动重试）。
  int get freshRevision => _freshRevision;
  bool get allowed =>
      store.profileEpoch == _epoch && store.allowsSource(_drama.source);
  WatchEntry? get watch => allowed ? store.watched(_drama.id) : null;
  int get resumeIndex => resumeEpisodeIndex(_episodes, watch);
  int? get currentIndex {
    final number = watch?.episode;
    final index = _episodes.indexWhere((episode) => episode.number == number);
    return index < 0 ? null : index;
  }

  int get groupCount => (_episodes.length / episodeGroupSize).ceil();
  int get group => _group;
  List<Episode> get groupEpisodes => episodesIn(_group);

  List<Episode> episodesIn(int group) =>
      _episodes.skip(group * episodeGroupSize).take(episodeGroupSize).toList();

  String groupLabel(int group) => episodeGroupLabel(_episodes, group);

  void selectGroup(int group) {
    if (group == _group || group < 0 || group >= groupCount) return;
    _group = group;
    _notify();
  }

  Future<void> load() {
    if (!allowed) {
      _loading = false;
      return Future<void>.value();
    }
    // 在途去重：SWR 刷新中点刷新/重试不重复打站源，
    // 等同一结果即可（Python 同实例更不能并发叠加）。
    final existing = _inflightLoad;
    if (existing != null) return existing;
    late final Future<void> future;
    future = _load().whenComplete(() {
      // 切季已换新在途时旧 future 不能把新标记清掉。
      if (identical(_inflightLoad, future)) _inflightLoad = null;
    });
    return _inflightLoad = future;
  }

  Future<void> _load() async {
    final generation = ++_generation;
    _error = null;
    _errorCode = '';
    // 继续观看秒开：7 天内落盘缓存先行渲染选集并起播，
    // 后台 SWR 刷新无感替换。只在无选集时播种（首开/
    // 切季），已有选集的刷新不回退到旧缓存。
    var seeded = false;
    if (_episodes.isEmpty) {
      final cached = await DetailCacheService.forStore(
        store,
        repository,
      ).peek(_drama);
      if (!_current(generation)) return;
      if (cached != null) {
        seeded = true;
        _seededFromCache = true;
        _applyDetail(cached.detail);
        _loading = false;
        _refreshing = true;
        _notify();
      }
    }
    if (!seeded) {
      _loading = _episodes.isEmpty;
      _refreshing = _episodes.isNotEmpty;
      _notify();
    }
    final needSeasons = !_seasons.any((season) => season.drama.id == _drama.id);
    if (needSeasons) _seasonsLoaded = false;
    if (seeded) {
      // 系列/补充元数据延后：秒开起播的 resolve 先走，
      // 不与元数据请求抢站源串行队列。SWR 完成后再排，
      // 5 秒封顶防刷新挂住时季表永不到。
      _deferMetadata(generation, const Duration(seconds: 5), needSeasons);
    } else if (needSeasons) {
      unawaited(_loadSeasons(generation));
    }
    try {
      // 缓存播种后的刷新走预取队列的后台优先级（不抢
      // resolve、Python 同实例串行）；无缓存首开与手动
      // 刷新走前台详情，成功后落盘供下次秒开。
      final detail = seeded
          ? await DetailCacheService.forStore(
              store,
              repository,
            ).refresh(_drama, front: true)
          : await repository.detail(_drama);
      if (!_current(generation)) return;
      final detailEmpty = detail.playLines.isEmpty && detail.episodes.isEmpty;
      if (!detailEmpty) {
        _applyDetail(detail);
        _freshRevision++;
        if (!seeded) {
          unawaited(
            DetailCacheService.forStore(
              store,
              repository,
            ).putFresh(_snapshot()),
          );
        }
      }
      // 空成功不覆盖已有选集：上游瞬时空详情不能把集数
      // 清零，与日历/排行榜刷新保留旧数据同口径；缓存
      // 播种时空成功同样保留缓存选集继续播。
      _loading = false;
      _refreshing = false;
      _notify();
      repository.catalogUpdates.publish(_drama, retryCover: true);
      unawaited(store.refreshDrama(_drama).catchError((Object _) {}));
      if (seeded) {
        _deferMetadata(
          generation,
          const Duration(milliseconds: 800),
          needSeasons,
        );
      } else {
        unawaited(_supplement(generation));
      }
    } catch (error) {
      if (!_current(generation)) return;
      // SWR 失败保留缓存选集：error 只供手动刷新提示，
      // 有选集时详情/播放照常，不清屏不跳戏。
      _error = error is AppFailure ? error.message : error.toString();
      _errorCode = error is AppFailure ? error.code : '';
      _loading = false;
      _refreshing = false;
      _notify();
      repository.catalogUpdates.publish(_drama, retryCover: true);
      if (seeded) {
        _deferMetadata(
          generation,
          const Duration(milliseconds: 800),
          needSeasons,
        );
      }
    }
  }

  void _applyDetail(DramaDetail detail) {
    _drama = repository.catalogUpdates.current(_drama).merge(detail.drama);
    _playLines = detail.playLines;
    final remembered = store.playLineOf(_drama.id);
    final line =
        _playLines.where((item) => item.id == remembered).firstOrNull ??
        _playLines.firstOrNull;
    _lineId = line?.id ?? detail.lineId;
    _episodes = line?.episodes ?? detail.episodes;
    _warning = detail.warning.isNotEmpty ? detail.warning : _warning;
    _group = groupCount == 0 ? 0 : resumeIndex ~/ episodeGroupSize;
  }

  /// 落盘快照以当前选中线路为准：缓存的 chapters 是
  /// 当前线路选集，playLines 全量保留供切线。
  DramaDetail _snapshot() => DramaDetail(
    _drama,
    _episodes,
    warning: _warning,
    playLines: _playLines,
    lineId: _lineId,
  );

  void _deferMetadata(int generation, Duration delay, bool needSeasons) {
    _metadataTimer?.cancel();
    _metadataTimer = Timer(delay, () {
      if (!_current(generation)) return;
      if (needSeasons &&
          !_seasons.any((season) => season.drama.id == _drama.id)) {
        unawaited(_loadSeasons(generation));
      }
      if (_supplementedGeneration != generation) {
        _supplementedGeneration = generation;
        unawaited(_supplement(generation));
      }
    });
  }

  Future<void> _loadSeasons(int generation) async {
    try {
      final seasons = await repository.seasons(_drama);
      if (!_current(generation)) return;
      // 空成功保留已有季列表，不清零。
      if (seasons.isNotEmpty || _seasons.isEmpty) _seasons = seasons;
      _seasonsLoaded = true;
      _notify();
      _seedFollowSeasons();
    } catch (_) {}
  }

  void _seedFollowSeasons() {
    if (!_seasonsLoaded || !allowed) return;
    if (_seasons.isEmpty) {
      if (!SourceSite.byId(_drama.source).seasons ||
          !store.isFavorite(_drama.id)) {
        return;
      }
      final state = store.following(_drama.id);
      if (state == null ||
          (state.seasonsSeeded &&
              state.seasonsCataloged &&
              state.seriesCatalog.isEmpty)) {
        return;
      }
      unawaited(
        store
            .observeFollowSeasons(_drama.id, const [], baseline: true)
            .catchError((Object _) {}),
      );
      return;
    }
    final catalog = catalogFromDramaSeasons(_seasons);
    final targets = <String, List<DramaSeason>>{};
    for (final season in _seasons) {
      final id = season.drama.id;
      if (!store.isFavorite(id)) continue;
      final state = store.following(id);
      if (state == null) continue;
      if (!state.seasonsSeeded ||
          !state.seasonsCataloged ||
          !sameSeriesCatalog(state.seriesCatalog, catalog)) {
        targets[id] = _seasons;
      }
    }
    if (targets.isEmpty) return;
    unawaited(
      store
          .observeFollowSeasonsBatch(targets, baseline: true)
          .catchError((Object _) {}),
    );
  }

  void _onStoreChanged() {
    _seedFollowSeasons();
    _notify();
  }

  Future<void> selectSeason(DramaSeason season) async {
    if (!allowed || season.drama.id == _drama.id) return;
    _drama = repository.catalogUpdates.current(season.drama);
    _episodes = const [];
    _playLines = const [];
    _lineId = '';
    _warning = '';
    _group = 0;
    _seededFromCache = false;
    _metadataTimer?.cancel();
    // 切季作废在途加载的去重：旧季结果靠代次丢弃，
    // 新季必须重新走缓存播种+加载，不能等旧季的 future。
    _generation++;
    _inflightLoad = null;
    _notify();
    await load();
  }

  Future<void> _supplement(int generation) async {
    try {
      final fresh = await repository.supplementMetadata(_drama);
      if (fresh == null || !_current(generation)) return;
      _drama = _drama.merge(fresh);
      _notify();
      repository.catalogUpdates.publish(_drama);
      await store.refreshDrama(_drama);
    } catch (_) {}
  }

  bool _current(int generation) =>
      !_disposed && generation == _generation && allowed;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _metadataTimer?.cancel();
    store.removeListener(_onStoreChanged);
    super.dispose();
  }
}
