import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../drama_details.dart';
import '../../follow_notifications.dart';
import '../../local_profiles.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../review_models.dart';
import '../../reserve/reservation_book.dart';
import '../app_scope.dart';
import '../search/search_page.dart';
import '../theme/app_skin.dart';
import '../downloads/download_picker_page.dart';
import '../player/chip_reveal.dart';
import '../player/docked_playback_bar.dart';
import '../player/episode_order.dart';
import '../player/playback_handle.dart';
import '../player/playback_page.dart';
import '../shell/app_shell.dart';
import '../widgets/cover_backdrop.dart';
import '../widgets/cover_image.dart';
import '../widgets/focus_ring.dart';
import '../widgets/pill_button.dart';
import '../widgets/play_line_chips.dart';
import '../widgets/follow_button.dart';
import '../theme/motion.dart';
import '../widgets/motion/motion_widgets.dart';
import '../widgets/pull_refresh.dart';
import '../widgets/source_switch_sheet.dart';
import '../widgets/status_view.dart';
import '../v3/squircle.dart';
import '../v3/v3_tokens.dart';
import '../widgets/translated_text.dart';
import 'reviews_sheet.dart';
import 'season_strip.dart';
import 'television_detail.dart';
import 'update_read_chip.dart';

class _Metrics {
  const _Metrics({
    required this.cover,
    required this.coverRadius,
    required this.title,
    required this.meta,
    required this.tag,
    required this.note,
    required this.body,
    required this.bodyHeight,
    required this.button,
    required this.buttonText,
    required this.buttonIcon,
    required this.section,
    required this.summary,
    required this.chip,
    required this.chipRadius,
    required this.chipText,
    required this.chipPadding,
    required this.cell,
    required this.cellRadius,
    required this.cellText,
    required this.cellGap,
    this.columns = 0,
    this.cellWidth = 0,
    this.follow = 40,
  });
  final Size cover;
  final double coverRadius;
  final double title;
  final double meta;
  final double tag;
  final double note;
  final double body;
  final double bodyHeight;
  final double button;
  final double buttonText;
  final double buttonIcon;
  final double section;
  final double summary;
  final double chip;
  final double chipRadius;
  final double chipText;
  final double chipPadding;
  final double cell;
  final double cellRadius;
  final double cellText;
  final double cellGap;
  final int columns;
  final double cellWidth;
  final double follow;

  int columnsFor(double width) => columns > 0
      ? columns
      : math.max(4, ((width + cellGap) / (cellWidth + cellGap)).floor());
}

const _phone = _Metrics(
  cover: Size(120, 180),
  coverRadius: 12,
  title: 22,
  meta: 13,
  tag: 12,
  note: 12,
  body: 14,
  bodyHeight: 1.6,
  button: 46,
  buttonText: 15,
  buttonIcon: 20,
  section: 20,
  summary: 14,
  chip: 30,
  chipRadius: 999,
  chipText: 12,
  chipPadding: 13,
  cell: 48,
  cellRadius: 14,
  cellText: 15,
  cellGap: 8,
  columns: 6,
);

const _desktop = _Metrics(
  cover: Size(160, 240),
  coverRadius: 14,
  title: 28,
  meta: 14,
  tag: 12,
  note: 13,
  body: 14,
  bodyHeight: 1.7,
  button: 44,
  buttonText: 14,
  buttonIcon: 20,
  section: 20,
  summary: 13,
  chip: 30,
  chipRadius: 999,
  chipText: 12,
  chipPadding: 13,
  cell: 52,
  cellRadius: 12,
  cellText: 16,
  cellGap: 10,
  cellWidth: 72,
);

const _pad = _Metrics(
  cover: Size(150, 225),
  coverRadius: 14,
  title: 24,
  meta: 14,
  tag: 13,
  note: 13,
  body: 15,
  bodyHeight: 1.6,
  button: 48,
  buttonText: 15,
  buttonIcon: 20,
  section: 20,
  summary: 13,
  chip: 34,
  chipRadius: 999,
  chipText: 13,
  chipPadding: 14,
  cell: 56,
  cellRadius: 12,
  cellText: 17,
  cellGap: 12,
  cellWidth: 76,
  follow: 40,
);

class DetailPage extends StatefulWidget {
  const DetailPage({
    super.key,
    required this.store,
    required this.drama,
    this.autoplay = false,
    this.initialEpisode,
  });
  final LocalStore store;
  final Drama drama;
  final bool autoplay;

  /// autoplay 时直接播指定集（集号，从 1 开始）；为空按观看进度续播。
  final int? initialEpisode;

  @override
  State<DetailPage> createState() => _DetailPageState();
}

class _DetailPageState extends State<DetailPage> with WidgetsBindingObserver {
  DramaDetails? _details;
  PlaybackHandle? _handle;
  bool _watching = false;
  var _currentEpisode = GlobalKey();
  String _keyedDrama = '';
  bool _expanded = false;
  final _played = <Object>{};
  final _groupKeys = <GlobalKey>[];
  PageController? _groupPager;
  String? _groupPagerDrama;
  int? _groupTarget;
  bool _groupDragging = false;
  final _groupScroll = ScrollController();
  int? _revealedGroup;
  final _televisionDetail = GlobalKey<TelevisionDetailState>();
  bool _entered = false;
  bool _preopenScheduled = false;
  bool _playWhenReady = false;
  Object? _exceedsKey;
  bool _exceedsCached = false;
  PlaybackHandle? _watched;

  /// 打开播放的同步闸：开播 await 期间连点不能压两个播放页/
  /// 开两个会话。_watching 只在压页后才置位，挡不住 await 窗口。
  bool _opening = false;
  Listenable? _buildListenable;
  bool _orderSeen = EpisodeOrder.reversed.value;
  bool _pagerOrderSeen = EpisodeOrder.reversed.value;
  bool _followBusy = false;
  bool _hasReviews = false;
  List<Drama> _relatedItems = const [];
  String _probedDrama = '';
  Timer? _probeTimer;

  /// 预探结果按剧缓存（进程内有界）：切剧回来不重发请求，
  /// 也不与详情/起播抢同站串行队列。
  static final _probeCache = <String, (bool, List<Drama>)>{};

  /// VIP 小提示按剧记忆（进程内）：同剧只提示一次，不弹窗拦播放。
  static final _vipHinted = <String>{};
  // PC 全套照 TV：点卡进两栏详情，不走直达播放幕布；
  // 旧 PC（pcTvLayout=false）直达偏好不变。
  late final bool _direct =
      !AppScope.tvLayoutOf(context) &&
      widget.store.playbackPreferences.directPlay;
  late bool _autoplayPending = widget.autoplay || _direct;
  late bool _curtain = widget.autoplay || _direct;
  Timer? _curtainTimer;
  int _syncedFreshRevision = 0;

  /// 幕布超时：无缓存且详情 8 秒还没回来（或缓存 id
  /// 已失效刷新挂住）时落回详情页看加载/错误与重试，
  /// 不让用户对着幕布无限等；三形态同一口径。
  static const _curtainTimeout = Duration(seconds: 8);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _details ??= DramaDetails(
      AppScope.of(context).repository,
      widget.store,
      widget.drama,
    )..addListener(_detailsChanged);
    // 选集顺序切换也要重建详情（分组/分页/网格映射随之翻转）。
    _buildListenable ??= Listenable.merge([_details!, EpisodeOrder.reversed]);
    if (_curtain && _curtainTimer == null) {
      _curtainTimer = Timer(_curtainTimeout, () {
        if (!mounted || !_curtain || _watching) return;
        // 超时后不再自动跳播放页：详情回来由用户点播放/
        // 重试，避免读详情时被突然拽进播放器。
        _autoplayPending = false;
        setState(() => _curtain = false);
      });
    }
    _scheduleProbe();
  }

  @override
  void didUpdateWidget(DetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.drama.id != widget.drama.id) _scheduleProbe();
  }

  /// 切剧先清上一部剧的预探结果防串剧；命中缓存直接用，
  /// 未命中延迟预探让详情/起播先走，不抢同站串行队列。
  void _scheduleProbe() {
    if (_probedDrama == widget.drama.id) return;
    _probedDrama = widget.drama.id;
    _hasReviews = false;
    _relatedItems = const [];
    final cached = _probeCache[widget.drama.id];
    if (cached != null) {
      _hasReviews = cached.$1;
      _relatedItems = cached.$2;
      return;
    }
    final dramaId = widget.drama.id;
    _probeTimer?.cancel();
    _probeTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted && widget.drama.id == dramaId) {
        unawaited(_probeEntries());
      }
    });
  }

  /// 剧评/相关入口预探：有真实数据才显示入口，无数据隐藏，
  /// 不点进去看空白。剧评探首屏（模块侧有缓存），相关走
  /// 分类名匹配目录 + 推荐兜底（题材标签不是分类 id，
  /// 直接当 category 传会被校验拒绝导致相关永远为空）。
  Future<void> _probeEntries() async {
    final drama = widget.drama;
    final repository = AppScope.of(context).repository;
    var hasReviews = false;
    var related = const <Drama>[];
    if (dramaHasReviews(drama)) {
      try {
        final page = await repository.reviews(drama);
        hasReviews = page.items.isNotEmpty;
      } catch (_) {}
    }
    try {
      related = await _loadRelated(drama);
    } catch (_) {}
    // 异步回来核对剧 id：已切剧绝不把上一部结果贴到当前剧。
    if (_probeCache.length >= 30) _probeCache.remove(_probeCache.keys.first);
    _probeCache[drama.id] = (hasReviews, related);
    if (!mounted || widget.drama.id != drama.id) return;
    setState(() {
      _hasReviews = hasReviews;
      _relatedItems = related;
    });
  }

  Future<List<Drama>> _loadRelated(Drama drama) async {
    final repository = AppScope.of(context).repository;
    var items = const <Drama>[];
    try {
      final categories = await repository.categories(drama.source);
      for (final category in categories) {
        if (category.id.isNotEmpty && category.name == drama.category) {
          items = (await repository.catalog(
            drama.source,
            category: category.id,
          )).items;
          break;
        }
      }
    } catch (_) {}
    if (items.length < 2 && SourceSite.byId(drama.source).recommends) {
      try {
        items = (await repository.recommendations(
          drama.source,
          'find_drama',
        )).items;
      } catch (_) {}
    }
    if (items.length < 2) {
      try {
        items = (await repository.catalog(drama.source)).items;
      } catch (_) {}
    }
    final related = [
      for (final item in items)
        if (item.id != drama.id) item,
    ];
    related.sort((a, b) {
      final aSame = a.category == drama.category && drama.category.isNotEmpty;
      final bSame = b.category == drama.category && drama.category.isNotEmpty;
      return (bSame ? 1 : 0) - (aSame ? 1 : 0);
    });
    return related.take(12).toList();
  }

  @override
  void dispose() {
    _curtainTimer?.cancel();
    _probeTimer?.cancel();
    _handle?.dispose();
    _details?.dispose();
    _groupPager?.dispose();
    _groupScroll.dispose();
    super.dispose();
  }

  bool get _v3 => widget.store.v3Ui;

  bool get _canDownload =>
      AppScope.of(context).repository.supportsDownloads &&
      widget.store.canDownload;

  /// 有选集即可播：缓存命中秒开时后台 SWR 还在刷新
  /// （refreshing）也不挡起播。
  bool get _ready => _details!.episodes.isNotEmpty;

  Future<void> _refresh() async {
    final details = _details!;
    await details.load();
    if (!mounted || details.error == null || details.episodes.isEmpty) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(details.error!)));
  }

  double _startAt(int index, {required bool resume}) {
    final watch = _details!.watch;
    return resume &&
            watch?.episode == _details!.episodes[index].number &&
            !watch!.finished
        ? watch.position
        : 0.0;
  }

  DramaDetail get _detail {
    final details = _details!;
    return DramaDetail(
      details.drama,
      details.episodes,
      warning: details.warning,
      seasons: details.seasons,
      playLines: details.playLines,
      lineId: details.lineId,
    );
  }

  PlaybackHandle _open(
    int index, {
    required double position,
    bool autoplay = true,
  }) => PlaybackHandle(
    repository: AppScope.of(context).repository,
    store: widget.store,
    detail: _detail,
    index: index,
    position: position,
    autoplay: autoplay,
    preopen: widget.store.playbackPreferences.preopens(
      television: AppScope.of(context).television,
    ),
    television: AppScope.of(context).television,
  );

  /// 取预开句柄前核对它绑的还是当前详情：下拉刷新后集数/
  /// 线路可能已变，旧句柄 start(index) 会按旧选集播错集
  /// （预开句柄过期检查）。
  PlaybackHandle? _takePreopen() {
    final handle = _handle;
    _handle = null;
    if (handle == null) return null;
    final details = _details!;
    final session = handle.session;
    if (session.detail.drama.id != details.drama.id ||
        session.detail.episodes.length != details.episodes.length ||
        session.detail.lineId != details.lineId ||
        // 集数相同但集号已变（刷新换了分集表）同样过期。
        session.detail.episodes.indexed.any(
          (entry) => entry.$2.number != details.episodes[entry.$1].number,
        )) {
      handle.dispose();
      return null;
    }
    return handle;
  }

  void _detailsChanged() {
    if (!mounted) return;
    final seasons = _details!.seasons;
    _handle?.session.syncSeasons(seasons);
    _watched?.session.syncSeasons(seasons);
    // SWR 新选集表无感同步进已起播/预开会话：后续集用
    // 新表，缓存 id 过期且正报错/解析中时会话自动重试。
    if (_details!.seededFromCache &&
        _details!.freshRevision != _syncedFreshRevision) {
      _syncedFreshRevision = _details!.freshRevision;
      _handle?.session.syncRefreshedDetail(_detail);
      _watched?.session.syncRefreshedDetail(_detail);
    }
    _preopen();
    if (_playWhenReady && _ready) {
      _playWhenReady = false;
      _autoplayPending = false;
      if (_details!.allowed) {
        unawaited(_play(_initialIndex, resume: widget.initialEpisode == null));
        return;
      }
    } else if (_playWhenReady && !_details!.loading && !_details!.refreshing) {
      // 加载失败/空选集：清待播标记落详情页看错误与重试。
      _playWhenReady = false;
    }
    unawaited(_autoplay());
  }

  int get _initialIndex {
    final target = widget.initialEpisode;
    if (target != null) {
      final index = _details!.episodes.indexWhere(
        (episode) => episode.number == target,
      );
      if (index >= 0) return index;
    }
    return _details!.resumeIndex;
  }

  Future<void> _autoplay() async {
    final details = _details!;
    if (!_autoplayPending || !mounted) return;
    if (!_ready) {
      // 还在首屏加载/后台刷新就等下一次通知；加载已
      // 结束仍无选集（失败/下架）落详情页看错误与重试，
      // 不挂幕布。缓存命中时 _ready 立即为真、秒起播。
      if (!details.loading && !details.refreshing && _curtain) {
        _autoplayPending = false;
        setState(() => _curtain = false);
      }
      return;
    }
    _autoplayPending = false;
    if (details.allowed) {
      if (_direct) await _awaitVideoSize();
      if (!mounted) return;
      // 入口统一：所有入口点播放都跳播放页（无悬浮窗）。
      final watched = await _play(
        _initialIndex,
        resume: widget.initialEpisode == null,
      );
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      if (_direct && watched) {
        Navigator.pop(context);
        return;
      }
    }
    if (_curtain) {
      setState(() => _curtain = false);
    } else if (AppScope.tvLayoutOf(context) && details.currentIndex == null) {
      _televisionDetail.currentState?.focusPlayIfIdle();
    }
  }

  Future<void> _awaitVideoSize() async {
    final session = _handle?.session;
    if (session == null) return;
    final known = Completer<void>();
    void check() {
      if ((session.aspectKnown || session.audio || session.error != null) &&
          !known.isCompleted) {
        known.complete();
      }
    }

    session.addListener(check);
    check();
    try {
      await known.future.timeout(const Duration(seconds: 3), onTimeout: () {});
    } finally {
      session.removeListener(check);
    }
  }

  void _liftCurtainAfter(Animation<double> entering) {
    void lift(AnimationStatus status) {
      if (status != AnimationStatus.completed) return;
      entering.removeStatusListener(lift);
      if (!mounted || !_curtain) return;
      _entered = true;
      setState(() => _curtain = false);
    }

    entering.addStatusListener(lift);
    lift(entering.status);
  }

  void _preopen() {
    final details = _details!;
    if (_handle != null ||
        _watching ||
        !mounted ||
        !_ready ||
        !details.allowed ||
        // 已有停靠会话在播时不再预开第二个会话：单会话原则，
        // 点播放时由 _play 决定取停靠还是停掉它。
        (AppScope.of(context).backgroundPlayback?.active ?? false)) {
      return;
    }
    final routeAnimation = ModalRoute.of(context)?.animation;
    if (!_autoplayPending &&
        routeAnimation != null &&
        !routeAnimation.isCompleted) {
      if (_preopenScheduled) return;
      _preopenScheduled = true;
      void onStatus(AnimationStatus status) {
        if (status != AnimationStatus.completed) return;
        routeAnimation.removeStatusListener(onStatus);
        _preopenScheduled = false;
        if (mounted) _preopen();
      }

      routeAnimation.addStatusListener(onStatus);
      return;
    }
    final index = _initialIndex;
    _handle = _open(
      index,
      position: _startAt(index, resume: widget.initialEpisode == null),
      autoplay: false,
    );
  }

  /// VIP 集直接播，不再弹窗确认：同剧首次播 VIP 集时给一条
  /// 小提示（可能只试看），之后不再打扰。返回 false 仅当集号
  /// 越界（与旧口径一致，调用方据此中止）。
  bool _hintVip(int index) {
    final details = _details!;
    if (index < 0 || index >= details.episodes.length) return false;
    final episode = details.episodes[index];
    if (!episode.vip || !SourceSite.byId(details.drama.source).vipPrompt) {
      return true;
    }
    if (_vipHinted.add(details.drama.id) && mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(tr('VIP 集：站源可能只提供试看或限制播放')),
            duration: const Duration(seconds: 3),
          ),
        );
    }
    return true;
  }

  Future<bool> _play(int index, {bool resume = false}) async {
    if (_watching || _opening) return false;
    _opening = true;
    try {
      return await _playGated(index, resume: resume);
    } finally {
      _opening = false;
    }
  }

  Future<bool> _playGated(int index, {bool resume = false}) async {
    final details = _details!;
    if (!_hintVip(index)) return false;
    if (!mounted ||
        _watching ||
        !details.allowed ||
        index < 0 ||
        index >= details.episodes.length) {
      return false;
    }
    final episode = details.episodes[index];
    final position = _startAt(index, resume: resume);
    final background = AppScope.of(context).backgroundPlayback;
    final docked = background?.takeMatching(
      details.drama.id,
      episodeCount: details.episodes.length,
      index: index,
      episodeNumber: episode.number,
    );
    final PlaybackHandle handle;
    if (docked != null) {
      _handle?.dispose();
      _handle = null;
      handle = docked;
      handle.session.syncSeasons(details.seasons);
      if (index != handle.session.index || !resume) {
        handle.session.start(index, position: position);
      } else if (handle.session.error != null) {
        unawaited(handle.session.retry());
      } else if (handle.session.paused) {
        handle.session.setPlaying(true);
      }
    } else {
      background?.stop();
      handle = _takePreopen() ?? _open(index, position: position);
      handle.session.syncSeasons(details.seasons);
      handle.session.start(index, position: position);
    }
    _watching = true;
    _watched = handle;
    final route = MaterialPageRoute<void>(
      builder: (_) => PlaybackPage(store: widget.store, handle: handle),
    );
    final closed = Navigator.of(context, rootNavigator: true).push(route);
    if (_curtain && !_direct) _liftCurtainAfter(route.animation!);
    await closed;
    _watching = false;
    _watched = null;
    if (!mounted || _curtain || ModalRoute.of(context)?.isCurrent != true) {
      return true;
    }
    await _syncDetailsToSession(handle);
    if (!mounted) return true;
    if (AppScope.tvLayoutOf(context)) _focusWatched(details);
    // 返回详情后重新预开下一集句柄，下一次点播放不用从零解析。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _preopen();
    });
    return true;
  }

  /// 播放页返回后详情跟随会话：季和线都同步（此前只同步季，
  /// 播放页换线后详情仍是旧线路，下次点集数判过期关窗重播）。
  Future<void> _syncDetailsToSession(PlaybackHandle handle) async {
    final details = _details!;
    final session = handle.session;
    if (session.detail.drama.id != details.drama.id) {
      final season = details.seasons
          .where((season) => season.drama.id == session.detail.drama.id)
          .firstOrNull;
      if (season != null) await details.selectSeason(season);
      if (!mounted) return;
    }
    if (session.detail.drama.id == details.drama.id &&
        session.detail.lineId.isNotEmpty &&
        session.detail.lineId != details.lineId &&
        details.playLines.any((line) => line.id == session.detail.lineId)) {
      details.selectLine(session.detail.lineId);
    }
  }

  void _focusWatched(DramaDetails details) {
    final index = details.currentIndex;
    if (index == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _televisionDetail.currentState?.focusEpisode(index);
    });
  }

  Future<T?> _coveredByPage<T>(Future<T?> Function() push) async {
    // 叠页前释放预开句柄，防多层详情多套播放器占内存带宽；
    // 返回后重新预开。正在观看的句柄不动。
    if (!_watching) {
      _handle?.dispose();
      _handle = null;
    }
    final result = await push();
    if (mounted && !_watching) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _preopen();
      });
    }
    return result;
  }

  void _download() => unawaited(_downloadPage());

  /// TV「更多功能→下载选集」要等选集页返回后还焦，故单独
  /// 暴露 Future；手机/PC 调用点仍走上面的 void 入口不变。
  Future<void> _downloadPage() => _coveredByPage(
    () => openPage<void>(context, (pageContext) {
      final page = DownloadPickerPage(store: widget.store, detail: _detail);
      // 下载选集页无 autofocus：TV 形态包一层初始落焦，
      // 六键进页即有可见焦点环；手机/PC 原样不包。
      return AppScope.tvLayoutOf(pageContext)
          ? _TvInitialFocus(child: page)
          : page;
    }),
  );

  /// 换源播放：其他站源聚搜同名剧，选中后同集自动续播；
  /// 新详情页压栈，返回可回原站源。
  Future<void> _switchSource(Drama drama) async {
    final details = _details;
    final episode =
        widget.store.watched(drama.id)?.episode ??
        (details != null && details.episodes.isNotEmpty
            ? details.episodes[details.resumeIndex].number
            : null);
    final picked = await showSourceSwitchSheet(
      context,
      store: widget.store,
      current: drama,
    );
    if (picked == null || !mounted) return;
    await _coveredByPage(
      () => openPage<void>(
        context,
        (_) => DetailPage(
          store: widget.store,
          drama: picked,
          autoplay: true,
          initialEpisode: episode,
        ),
      ),
    );
  }

  Future<void> _manageOtherFollows(Drama drama) => showDialog<void>(
    context: context,
    builder: (_) => _OtherFollowsDialog(store: widget.store, drama: drama),
  );

  void _locate(int index) {
    final group = index ~/ episodeGroupSize;
    _details!.selectGroup(group);
    final pager = _groupPager;
    if (pager != null && pager.hasClients) {
      _groupTarget = null;
      pager.jumpToPage(
        episodeGroupDisplayPosition(
          _details!.episodes.length,
          group,
          EpisodeOrder.reversed.value,
        ),
      );
    }
    _revealGroupChip(group);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _currentEpisode.currentContext;
      if (target == null || !target.mounted) return;
      final box = target.findRenderObject();
      final position = Scrollable.maybeOf(
        target,
        axis: Axis.vertical,
      )?.position;
      if (box == null || position == null) return;
      unawaited(
        position.ensureVisible(
          box,
          alignment: 0.3,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _buildListenable ?? _details!,
    builder: (context, _) {
      final details = _details!;
      if (_orderSeen != EpisodeOrder.reversed.value) {
        _orderSeen = EpisodeOrder.reversed.value;
        _revealedGroup = null;
        // 顺序翻转后分组胶囊位置变了，把当前组滚回可见区。
        _revealGroupChip(details.group);
      }
      _renewKeys(details.drama.id);
      if (!details.allowed) {
        return Scaffold(
          appBar: AppBar(),
          body: StatusView(
            title: tr('当前用户无权访问'),
            message: tr('请返回剧库后重新选择。'),
            icon: Icons.lock_outline_rounded,
          ),
        );
      }
      if (_curtain) return _transition(widget.drama);
      // 版式认 tvLayout：PC A 方案两栏详情+区间50，
      // 单击/hover/滚轮与方向键段表双模（TelevisionDetail）。
      final form = AppScope.tvLayoutOf(context)
          ? FormFactor.television
          : AppScope.formFactorOf(context);
      if (form == FormFactor.television) return _televisionPage(details);
      if (form == FormFactor.phone || !AppScope.roomyOf(context)) {
        return _phonePage(details);
      }
      return _widePage(details, desktop: form == FormFactor.window);
    },
  );

  PreferredSizeWidget _appBar(DramaDetails details, double height) {
    final theme = Theme.of(context);
    // 顶栏永不铺实心色：剧照从下面的渐变接上来，滚动态只叠一层很淡的深色薄雾，
    // 保证返回/刷新图标有对比度，又不出现「贴一张白纸」的硬边。
    return AppBar(
      toolbarHeight: height,
      leading: _v3
          ? Padding(
              padding: EdgeInsets.only(
                left: 12 + MediaQuery.viewPaddingOf(context).left,
              ),
              child: IconButton(
                tooltip: tr('返回'),
                onPressed: () => Navigator.maybePop(context),
                // 参考图左上是「‹」圆钮，不是箭头。
                icon: const Icon(
                  Icons.chevron_left_rounded,
                  color: Colors.white,
                  size: 26,
                ),
                style: IconButton.styleFrom(
                  backgroundColor: V3.circleButton,
                  shape: const CircleBorder(
                    side: BorderSide(color: V3.glassCardBorder),
                  ),
                  fixedSize: const Size.square(40),
                ),
              ),
            )
          : null,
      leadingWidth: _v3 ? 64 + MediaQuery.viewPaddingOf(context).left : null,
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      flexibleSpace: IgnorePointer(
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: const [0, 1],
              colors: [
                Colors.black.withValues(
                  alpha: theme.brightness == Brightness.dark ? 0.28 : 0.16,
                ),
                Colors.black.withValues(alpha: 0),
              ],
            ),
          ),
        ),
      ),
      actions: [
        if (_v3)
          // 参考图右上是「…」圆钮：更新剧集信息/为其他用户追剧收进菜单，
          // 入口行因此能保持追剧/评分/相关（查全季按季数出现）。
          PopupMenuButton<String>(
            tooltip: tr('更多'),
            color: V3.bgCard,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
            onSelected: (value) {
              if (value == 'refresh') unawaited(_refresh());
              if (value == 'other') _manageOtherFollows(details.drama);
              if (value == 'switch') unawaited(_switchSource(details.drama));
            },
            itemBuilder: (_) => [
              PopupMenuItem(
                value: 'refresh',
                enabled: !details.loading,
                child: Row(
                  spacing: 10,
                  children: [
                    const Icon(Icons.refresh_rounded, size: 19),
                    Text(tr('更新剧集信息')),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'switch',
                child: Row(
                  spacing: 10,
                  children: [
                    const Icon(Icons.swap_horiz_rounded, size: 19),
                    Text(tr('换源播放')),
                  ],
                ),
              ),
              // 下载选集只留播放行右侧圆钮，菜单里不再重复。
              if (widget.store.canManageOtherFollows)
                PopupMenuItem(
                  value: 'other',
                  child: Row(
                    spacing: 10,
                    children: [
                      const Icon(Icons.group_add_outlined, size: 19),
                      Text(tr('为其他用户追剧')),
                    ],
                  ),
                ),
            ],
            child: Container(
              width: 40,
              height: 40,
              decoration: const BoxDecoration(
                color: V3.circleButton,
                shape: BoxShape.circle,
                border: Border.fromBorderSide(
                  BorderSide(color: V3.glassCardBorder),
                ),
              ),
              child: const Icon(
                Icons.more_horiz_rounded,
                color: Colors.white,
                size: 22,
              ),
            ),
          )
        else ...[
          IconButton(
            tooltip: tr('换源播放'),
            onPressed: () => unawaited(_switchSource(details.drama)),
            icon: const Icon(Icons.swap_horiz_rounded),
          ),
          IconButton(
            tooltip: tr('更新剧集信息'),
            onPressed: details.loading ? null : _refresh,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
        SizedBox(
          width: (_v3 ? 12 : 4) + MediaQuery.viewPaddingOf(context).right,
        ),
      ],
    );
  }

  Widget _withBackdrop(Drama drama, double height, Widget child) {
    final theme = Theme.of(context);
    final surface = _v3 ? V3.bgPrimary : theme.colorScheme.surface;
    return Stack(
      children: [
        Positioned(
          left: 0,
          right: 0,
          top: 0,
          height: height,
          child: CoverBackdrop(
            drama: drama,
            // V3 深色柔美：剧照整幅清晰展示、渐隐到底色 #111318；
            // 经典模式保留弱化模糊背景。
            sigma: _v3 ? 0 : 36,
            opacity: _v3
                ? 1
                : theme.brightness == Brightness.dark
                ? 0.55
                : 0.45,
            decodeWidth: _v3
                ? (MediaQuery.sizeOf(context).width >= 840 ? 1440 : 900)
                : 96,
            alignment: const Alignment(0, -0.45),
            overlay: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: _v3 ? const [0, 0.38, 0.72, 1] : const [0, 0.92],
              colors: _v3
                  ? [
                      Colors.black.withValues(alpha: 0.3),
                      Colors.black.withValues(alpha: 0.3),
                      Colors.black.withValues(alpha: 0.72),
                      surface,
                    ]
                  : [surface.withValues(alpha: 0), surface],
            ),
          ),
        ),
        child,
      ],
    );
  }

  /// V3 详情信息层：直接压在剧照渐变/底色上，不再套玻璃面板，
  /// 少一层合成、转场更顺，信息层级靠字号与留白。
  Widget _glassWrap(Widget child) => child;

  Widget _enter(int index, Widget child) => EnterOnce(
    id: 'section-$index',
    played: _played,
    index: index,
    child: child,
  );

  Widget _phonePage(DramaDetails details) {
    const m = _phone;
    final padding = MediaQuery.paddingOf(context);
    final top = padding.top + kToolbarHeight;
    final left = padding.left;
    final right = padding.right;
    final drama = details.drama;
    return Scaffold(
      backgroundColor: _v3 ? V3.bgPrimary : null,
      extendBodyBehindAppBar: true,
      appBar: _appBar(details, kToolbarHeight),
      body: PullRefresh(
        edgeOffset: top,
        onRefresh: _refresh,
        child: CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            SliverToBoxAdapter(
              child: _withBackdrop(
                drama,
                top + (_v3 ? 510 : 250),
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    (_v3 ? 16 : 20) + left,
                    top + 4,
                    (_v3 ? 16 : 20) + right,
                    0,
                  ),
                  child: _glassWrap(
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (_v3) ...[
                          // 全幅封面压标题：留出剧照展示区，标题/元信息压在
                          // 底部渐变上（短剧之家详情页版式）。
                          SizedBox(
                            height: (MediaQuery.sizeOf(context).height * 0.16)
                                .clamp(72.0, 150.0),
                          ),
                          _enter(
                            0,
                            _headline(details, m, spacing: 7, titleSize: 29),
                          ),
                        ] else
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            spacing: 16,
                            children: [
                              _cover(drama, m),
                              Expanded(
                                child: Padding(
                                  padding: const EdgeInsets.only(top: 6),
                                  child: _enter(
                                    0,
                                    _followingHeadline(details, m, 6),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        // 参考图顺序：标题→元信息→简介两行→立即播放。
                        // 评分/标签在 V3 挪到简介之后，不打断这条主线。
                        if (_v3 && drama.description.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: _enter(3, _description(drama, m)),
                          ),
                        if (_stats(drama, m) case final stats?)
                          Padding(
                            padding: EdgeInsets.only(top: _v3 ? 12 : 14),
                            child: _enter(1, stats),
                          ),
                        if (_tags(drama, m) case final tags?)
                          Padding(
                            padding: const EdgeInsets.only(top: 10),
                            child: _enter(2, tags),
                          ),
                        if (!_v3 && drama.description.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: _enter(3, _description(drama, m)),
                          ),
                        if (details.warning.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: _warning(details.warning, m),
                          ),
                        if (_v3) ...[
                          Padding(
                            padding: const EdgeInsets.only(top: 14),
                            child: _playRow(details, m),
                          ),
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: _circleEntries(details),
                          ),
                          if (_nextSeasonCard(details) case final card?)
                            Padding(
                              padding: const EdgeInsets.only(top: 18),
                              child: card,
                            ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
            // V3 手机参考图没有「系列多季」条带：换季走查全季面板，
            // 下一季走上方预约玻璃卡。经典模式保留条带。
            if (!_v3 && details.seasons.isNotEmpty)
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(16 + left, 14, 16 + right, 4),
                  child: _seasonRow(details, m),
                ),
              ),
            if (details.episodes.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: _episodeStatus(details, autofocus: true),
              )
            else ...[
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    (_v3 ? 16 : 20) + left,
                    _v3 ? 20 : 8,
                    (_v3 ? 16 : 8) + right,
                    0,
                  ),
                  child: _episodeHeader(details, m),
                ),
              ),
              if (details.playLines.length > 1)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                      (_v3 ? 16 : 20) + left,
                      10,
                      (_v3 ? 16 : 20) + right,
                      0,
                    ),
                    child: _lineChips(details),
                  ),
                ),
              if (details.groupCount > 1)
                SliverToBoxAdapter(
                  child: _phoneGroupBar(details, m, left: left, right: right),
                ),
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                  left,
                  10,
                  right,
                  24 + padding.bottom,
                ),
                sliver: SliverToBoxAdapter(
                  child: _swipeGroups(details, m, gutter: _v3 ? 16 : 20),
                ),
              ),
            ],
          ],
        ),
      ),
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // V3 无底部播放栏，停靠条成最底一栏须自带系统安全区；
          // 经典模式下方播放栏已有 SafeArea，停靠条不重复垫。
          DockedPlaybackBar(store: widget.store, bottomInset: _v3),
          if (!_v3)
            Material(
              color: Theme.of(context).colorScheme.surfaceContainerLow,
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                  child: Row(
                    spacing: 12,
                    children: [
                      if (_canDownload)
                        Semantics(
                          button: true,
                          label: tr('下载选集'),
                          child: CircleAction(
                            icon: Icons.download_rounded,
                            onTap: _ready ? _download : null,
                          ),
                        ),
                      Expanded(child: _playButton(details, m)),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _widePage(DramaDetails details, {required bool desktop}) {
    final m = desktop ? _desktop : _pad;
    final padding = MediaQuery.paddingOf(context);
    final top = padding.top + 64;
    final left = padding.left;
    final right = padding.right;
    final bottom = padding.bottom;
    // 横屏矮屏（手机横放/模拟器）左栏收窄，给选集区让宽度。
    final short = MediaQuery.sizeOf(context).height < 540;
    // 超宽屏内容限宽约 1680 居中，信息栏与选集区不被拉散。
    final inset =
        (short
            ? 20.0
            : desktop
            ? 32.0
            : 24.0) +
        math.max(0.0, (MediaQuery.sizeOf(context).width - 1680) / 2);
    final gap = short
        ? 24.0
        : desktop
        ? 40.0
        : 32.0;
    final side = short
        ? 300.0
        : desktop
        ? 420.0
        : 380.0;
    final drama = details.drama;
    final info = _glassWrap(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: desktop ? 20 : 18,
            children: [
              _cover(drama, m),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: _enter(0, _followingHeadline(details, m, 4)),
                ),
              ),
            ],
          ),
          if (_stats(drama, m) case final stats?)
            Padding(
              padding: EdgeInsets.only(top: desktop ? 18 : 16),
              child: _enter(1, stats),
            ),
          if (_tags(drama, m) case final tags?)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: _enter(2, tags),
            ),
          Padding(
            padding: EdgeInsets.only(top: desktop ? 22 : 20),
            child: _v3
                ? _playRow(details, m)
                : Row(
                    spacing: 12,
                    children: [
                      Expanded(child: _playButton(details, m)),
                      if (_canDownload) _downloadButton(m),
                    ],
                  ),
          ),
          if (_v3) ...[
            Padding(
              padding: const EdgeInsets.only(top: 18),
              child: _circleEntries(details),
            ),
            if (_nextSeasonCard(details) case final card?)
              Padding(padding: const EdgeInsets.only(top: 14), child: card),
          ],
          if (drama.description.isNotEmpty)
            Padding(
              padding: EdgeInsets.only(top: desktop ? 22 : 20),
              child: _enter(3, _description(drama, m)),
            ),
          if (details.warning.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: _warning(details.warning, m),
            ),
        ],
      ),
    );
    final episodeList = details.episodes.isEmpty
        ? SizedBox(
            key: const ValueKey('status'),
            height: 320,
            child: _episodeStatus(details),
          )
        : Column(
            key: const ValueKey('episodes'),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                height: desktop ? 44 : 48,
                child: _episodeHeader(details, m),
              ),
              if (details.playLines.length > 1)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: _lineChips(details),
                ),
              if (details.groupCount > 1)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: _wideGroupBar(details, m),
                ),
              Padding(
                padding: const EdgeInsets.only(top: 14),
                child: desktop ? _grid(details, m) : _swipeGroups(details, m),
              ),
            ],
          );
    final episodes = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // V3 宽屏换季走信息栏「查全季」面板，不再同时摆系列多季条带
        // （与手机 V3 一致）；经典模式无四圆入口，保留条带。
        if (!_v3 && details.seasons.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: _seasonRow(details, m),
          ),
        FadeSwitcher(alignment: Alignment.topCenter, child: episodeList),
      ],
    );
    final body = Builder(
      builder: (context) {
        if (!_DetailSplitScope.of(context)) {
          return SingleChildScrollView(
            child: _withBackdrop(
              drama,
              top + (_v3 ? 440 : 336),
              Padding(
                padding: EdgeInsets.fromLTRB(
                  inset + left,
                  top + 4,
                  inset + right,
                  40 + bottom,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: gap,
                  children: [info, episodes],
                ),
              ),
            ),
          );
        }
        return _withBackdrop(
          drama,
          top + (_v3 ? 440 : 336),
          Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: side + inset + left,
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(
                    inset + left,
                    top + 4,
                    0,
                    40 + bottom,
                  ),
                  child: info,
                ),
              ),
              SizedBox(width: gap),
              Expanded(
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(
                    0,
                    top + 4,
                    inset + right,
                    40 + bottom,
                  ),
                  child: episodes,
                ),
              ),
            ],
          ),
        );
      },
    );
    return Scaffold(
      backgroundColor: _v3 ? V3.bgPrimary : null,
      extendBodyBehindAppBar: true,
      appBar: _appBar(details, 64),
      body: LayoutBuilder(
        builder: (context, constraints) => _DetailSplitScope(
          split:
              constraints.maxWidth - left - right - inset * 2 >=
              side + gap + 480,
          child: body,
        ),
      ),
    );
  }

  Widget _televisionPage(DramaDetails details) {
    if (_ready && !_entered) {
      _entered = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _televisionDetail.currentState?.focusPlayIfIdle();
      });
    }
    return Scaffold(
      body: TelevisionDetail(
        key: _televisionDetail,
        details: details,
        store: widget.store,
        // TV 主体无条件持焦，重试钮不 autofocus 抢焦（用户
        // 加载期已导航时更不能被失败态重置）；右键可达重试。
        status: _episodeStatus(details),
        onResume: _ready
            ? () => _play(details.resumeIndex, resume: true)
            : null,
        onEpisode: _play,
        onSeason: (season) => unawaited(_selectSeason(season)),
        onLine: _selectLine,
        onDescription: () => unawaited(
          showDialog<void>(
            context: context,
            builder: (_) => _DescriptionDialog(drama: details.drama),
          ).whenComplete(() => _televisionDetail.currentState?.refocus()),
        ),
        onReviews: dramaHasReviews(details.drama) && _hasReviews
            ? () => unawaited(
                _openReviewsSheet(
                  details,
                ).whenComplete(() => _televisionDetail.currentState?.refocus()),
              )
            : null,
        onOtherFollows: widget.store.canManageOtherFollows
            ? () => unawaited(
                _manageOtherFollows(
                  details.drama,
                ).whenComplete(() => _televisionDetail.currentState?.refocus()),
              )
            : null,
        // 「更多功能」三项复用手机/PC 同一逻辑；无能力/未就绪/
        // 无数据传 null 隐藏该项。关闭/返回后 whenComplete 还焦
        // 左栏触发钮（游标仍停在「更多功能」）。
        onDownload: _canDownload && _ready
            ? () => unawaited(
                _downloadPage().whenComplete(
                  () => _televisionDetail.currentState?.refocus(),
                ),
              )
            : null,
        onSwitchSource: () => unawaited(
          _switchSource(
            details.drama,
          ).whenComplete(() => _televisionDetail.currentState?.refocus()),
        ),
        onReserve: details.seasons.any((season) => season.upcoming)
            ? () {
                final next = details.seasons
                    .where((season) => season.upcoming)
                    .firstOrNull;
                if (next == null) return;
                unawaited(
                  _toggleReserve(
                    details.drama,
                    expectedDate: DateTime.tryParse(next.drama.onlineDate),
                  ).whenComplete(
                    () => _televisionDetail.currentState?.refocus(),
                  ),
                );
              }
            : null,
        reserveLabel: details.seasons.any((season) => season.upcoming)
            ? (_reservations.isReserved(details.drama.id)
                  ? tr('已预约下一季')
                  : tr('预约下一季'))
            : null,
        onRefresh: details.loading
            ? null
            : () => unawaited(
                _refresh().whenComplete(
                  () => _televisionDetail.currentState?.refocus(),
                ),
              ),
        onRelated: _relatedItems.isNotEmpty
            ? () => unawaited(
                _openRelatedDialog(
                  details,
                ).whenComplete(() => _televisionDetail.currentState?.refocus()),
              )
            : null,
      ),
    );
  }

  /// 播放准备幕布。
  ///
  /// 与播放页的 `PlaybackLoading` 使用同一套暗底与剧照，避免「灰幕 → 黑屏」
  /// 两次等待之间出现颜色闪现；幕布本身不再做全屏实时模糊，低端机省一次每帧重绘。
  Widget _transition(Drama drama) {
    const shade = Color(0xFF05070A);
    return Scaffold(
      backgroundColor: shade,
      extendBodyBehindAppBar: true,
      appBar: AppBar(backgroundColor: Colors.transparent),
      body: Stack(
        fit: StackFit.expand,
        children: [
          CoverBackdrop(
            drama: drama,
            sigma: 18,
            opacity: 0.9,
            overlay: const LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: [0, 0.55, 1],
              colors: [Color(0x8C05070A), Color(0xD905070A), Color(0xFF05070A)],
            ),
          ),
          Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _cover(drama, _phone),
                  const SizedBox(height: 20),
                  Text(
                    drama.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    tr('正在准备播放…'),
                    style: TextStyle(
                      fontSize: 12,
                      color: Colors.white.withValues(alpha: 0.55),
                    ),
                  ),
                  const SizedBox(height: 20),
                  const SizedBox.square(
                    dimension: 24,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.5,
                      color: Colors.white,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _cover(Drama drama, _Metrics m) => DecoratedBox(
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(
        _v3 ? V3.radiusPoster : m.coverRadius,
      ),
      boxShadow: const [
        BoxShadow(
          color: Color(0x4D000000),
          blurRadius: 26,
          offset: Offset(0, 10),
        ),
      ],
    ),
    child: SizedBox.fromSize(
      size: m.cover,
      child: DramaCover(
        drama: drama,
        radius: _v3 ? V3.radiusPoster : m.coverRadius,
      ),
    ),
  );

  Widget _headline(
    DramaDetails details,
    _Metrics m, {
    double spacing = 8,
    double? titleSize,
    List<Widget> trailing = const [],
  }) {
    final drama = details.drama;
    TextStyle sub(double size) => TextStyle(
      fontSize: size,
      height: 1.5,
      color: _v3
          ? V3.textSecondary
          : Theme.of(context).colorScheme.onSurfaceVariant,
    );
    final count = details.episodes.isNotEmpty
        ? details.episodes.length
        : drama.displayEpisodes;
    final meta = _v3
        ? [
            if (drama.category.isNotEmpty) drama.category,
            if (count > 0)
              episodeCountLabel(
                count,
                ongoing: drama.releaseStatus == 'ongoing',
              ),
            if (drama.releaseStatus.isNotEmpty &&
                drama.releaseStatus != 'unknown')
              drama.releaseLabel,
            SourceSite.byId(drama.source).name,
          ]
        : [
            SourceSite.byId(drama.source).name,
            if (drama.episodeLabel.isNotEmpty) drama.episodeLabel,
            if (drama.releaseStatus.isNotEmpty &&
                drama.releaseStatus != 'unknown')
              drama.releaseLabel,
          ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: spacing,
      children: [
        Text(
          drama.title,
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: titleSize ?? m.title,
            fontWeight: _v3 ? FontWeight.w800 : FontWeight.w700,
            letterSpacing: -0.4,
            height: _v3 ? 1.22 : 1.26,
            color: _v3 ? V3.textPrimary : null,
            shadows: _v3
                ? const [Shadow(color: Color(0x66000000), blurRadius: 12)]
                : null,
          ),
        ),
        TranslatedText(drama.title, maxLines: 3, style: sub(m.meta)),
        Text(
          meta.join(' · '),
          // 参考图元信息是近白半粗小字（题材·全N集·已完结·红果）。
          style: _v3
              ? sub(m.meta).copyWith(
                  fontWeight: FontWeight.w600,
                  color: Colors.white.withValues(alpha: .92),
                )
              : sub(m.meta),
        ),
        if (!_v3 && drama.score.isNotEmpty)
          Text(tr('评分 {0}', [drama.score]), style: sub(m.meta)),
        if (!_v3 && drama.category.isNotEmpty)
          Text(drama.category, style: sub(m.meta)),
        if (drama.source == 'huangdou')
          Text(
            drama.vipStatus == null
                ? tr('VIP 状态待补齐')
                : drama.vip
                ? tr('VIP 内容')
                : tr('免费内容'),
            style: sub(m.tag),
          ),
        if (_updateChip(details) case final chip?)
          Align(alignment: Alignment.centerLeft, child: chip),
        ...trailing,
      ],
    );
  }

  /// 有更新未读才露出「更新·标为已读」chip，无更新不占位、不造假入口。
  Widget? _updateChip(DramaDetails details) {
    final info = updateReadInfo(
      widget.store,
      dramaId: details.drama.id,
      seasonIds: [for (final season in details.seasons) season.drama.id],
    );
    if (!info.hasUpdates) return null;
    return UpdateReadChip(
      store: widget.store,
      dramaId: details.drama.id,
      seasonIds: [for (final season in details.seasons) season.drama.id],
      dark: _v3,
    );
  }

  Widget _followingHeadline(DramaDetails details, _Metrics m, double top) => _v3
      ? _headline(details, m)
      : ConstrainedBox(
          constraints: BoxConstraints(minHeight: m.cover.height - top),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              _headline(details, m),
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Wrap(
                  spacing: 9,
                  runSpacing: 9,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FollowPill(
                      store: widget.store,
                      drama: details.drama,
                      height: m.follow,
                    ),
                    if (widget.store.canManageOtherFollows)
                      FocusRing(
                        radius: m.follow / 2,
                        child: IconButton.filledTonal(
                          tooltip: tr('为其他用户追剧'),
                          onPressed: () => _manageOtherFollows(details.drama),
                          style: IconButton.styleFrom(
                            minimumSize: Size.square(m.follow),
                            fixedSize: Size.square(m.follow),
                          ),
                          icon: Icon(
                            Icons.group_add_outlined,
                            size: m.follow * 0.48,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        );

  /// 播放量格式化：12345678 → 1234.6万，1.2亿同理；非数字原样。
  String _formatViews(String raw) {
    final value = int.tryParse(raw.replaceAll(',', ''));
    if (value == null) return raw;
    String trim(double v) =>
        v.toStringAsFixed(1).replaceFirst(RegExp(r'\.0$'), '');
    if (value >= 100000000) return '${trim(value / 100000000)}亿';
    if (value >= 10000) return '${trim(value / 10000)}万';
    return '$value';
  }

  Widget? _stats(Drama drama, _Metrics m) {
    if (_v3 && drama.score.isNotEmpty) {
      final rest = [
        if (drama.onlineDate.isNotEmpty) tr('{0} 上线', [drama.onlineDate]),
        if (drama.views.isNotEmpty && drama.views != '0')
          tr('播放 {0}', [_formatViews(drama.views)]),
      ].join(' · ');
      return Row(
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              color: V3.glassCard,
              border: Border.all(color: V3.glassCardBorder),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.star_rounded, size: 14, color: V3.rating),
                  const SizedBox(width: 4),
                  Text(
                    drama.score,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (rest.isNotEmpty) ...[
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                rest,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: m.note,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ],
      );
    }
    final stats = [
      if (drama.onlineDate.isNotEmpty) tr('{0} 上线', [drama.onlineDate]),
      if (drama.views.isNotEmpty && drama.views != '0')
        tr('播放 {0}', [_formatViews(drama.views)]),
    ];
    if (stats.isEmpty) return null;
    return Text(
      stats.join(' · '),
      style: TextStyle(
        fontSize: m.note,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    );
  }

  Widget? _tags(Drama drama, _Metrics m) {
    // 题材已在标题元信息里，标签行不再重复同一词。
    final tags = [
      for (final tag in drama.displayTags)
        if (tag != drama.category) tag,
    ];
    if (tags.isEmpty) return null;
    // 标签限一行横滑（最多 8 个），不再多行撑高把四圆入口挤出首屏。
    return SizedBox(
      height: 30,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: tags.take(8).length,
        separatorBuilder: (_, _) => const SizedBox(width: 6),
        itemBuilder: (context, i) {
          final tag = tags[i];
          return DecoratedBox(
            decoration: BoxDecoration(
              color: _v3 ? V3.glassCard : appSkinOf(context).chipFill,
              border: _v3 ? Border.all(color: V3.glassCardBorder) : null,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 5, 12, 6),
              child: TranslatedText(
                tag,
                builder: (translation) => Text(
                  '$tag · $translation',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: m.tag),
                ),
                placeholder: Text(
                  tag,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: m.tag),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _description(Drama drama, _Metrics m) {
    final colors = Theme.of(context).colorScheme;
    final style = TextStyle(
      // 参考图简介约 13.5sp/1.5 行高、两行省略。
      fontSize: _v3 ? 13.5 : m.body,
      height: _v3 ? 1.5 : m.bodyHeight,
      color: _v3 ? V3.textSecondary : colors.onSurfaceVariant,
    );
    final collapsedLines = _v3 ? 2 : 3;
    final translationStyle = style.copyWith(fontStyle: FontStyle.italic);
    return LayoutBuilder(
      builder: (context, constraints) {
        Widget build(String? translation) {
          final overflows =
              _exceeds(
                drama.description,
                style,
                collapsedLines,
                constraints.maxWidth,
              ) ||
              (translation != null &&
                  _exceeds(
                    translation,
                    translationStyle,
                    collapsedLines,
                    constraints.maxWidth,
                  ));
          final label = Text(_expanded ? tr('收起简介') : tr('展开简介'));
          void toggle() => setState(() => _expanded = !_expanded);
          final body = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              AnimatedSize(
                duration: Motion.of(context, Motion.long),
                curve: Motion.standard,
                alignment: Alignment.topCenter,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      drama.description,
                      maxLines: _expanded ? null : collapsedLines,
                      overflow: _expanded ? null : TextOverflow.ellipsis,
                      style: style,
                    ),
                    if (translation != null)
                      Text(
                        translation,
                        maxLines: _expanded ? null : collapsedLines,
                        overflow: _expanded ? null : TextOverflow.ellipsis,
                        style: translationStyle,
                      ),
                  ],
                ),
              ),
              // V3 参考图只有两行省略号、没有「展开简介」按钮：点按简介展开。
              if (overflows && !_v3)
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: toggle,
                    child: FadeSwitcher(
                      duration: Motion.short,
                      child: KeyedSubtree(
                        key: ValueKey(_expanded),
                        child: label,
                      ),
                    ),
                  ),
                ),
            ],
          );
          if (!_v3 || !overflows) return body;
          return Semantics(
            button: true,
            label: _expanded ? tr('收起简介') : tr('展开简介'),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: toggle,
              child: body,
            ),
          );
        }

        return TranslatedText(
          drama.description,
          builder: build,
          placeholder: build(null),
        );
      },
    );
  }

  bool _exceeds(String text, TextStyle style, int maxLines, double width) {
    final scaler = MediaQuery.textScalerOf(context);
    final key = (text, style, maxLines, width, scaler);
    if (key == _exceedsKey) return _exceedsCached;
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: maxLines,
      textDirection: Directionality.of(context),
      textScaler: scaler,
    )..layout(maxWidth: width);
    final exceeds = painter.didExceedMaxLines;
    painter.dispose();
    _exceedsKey = key;
    return _exceedsCached = exceeds;
  }

  Widget _warning(String text, _Metrics m) {
    final color = Theme.of(context).colorScheme.error;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 6,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Icon(
            Icons.error_outline_rounded,
            size: m.note + 3,
            color: color,
          ),
        ),
        Expanded(
          child: Text(
            text,
            style: TextStyle(fontSize: m.note, height: 1.5, color: color),
          ),
        ),
      ],
    );
  }

  Widget _playButton(DramaDetails details, _Metrics m) {
    final loading = details.loading && details.episodes.isEmpty;
    final label = loading
        ? tr('加载剧集…')
        : details.watch != null && details.episodes.isNotEmpty
        ? tr('继续播放 · 第 {0} 集', [details.episodes[details.resumeIndex].number])
        : tr('立即播放');
    void onPlay() => unawaited(_play(details.resumeIndex, resume: true));

    if (_v3) {
      return FocusRing(
        radius: V3.radiusButton,
        child: Semantics(
          button: true,
          label: label,
          child: DecoratedBox(
            decoration: const ShapeDecoration(
              // 主按钮：白色大胶囊黑字（短剧之家标志件）。
              color: V3.pillWhite,
              shape: SquircleBorder(radius: V3.radiusButton),
              shadows: [
                BoxShadow(
                  color: Color(0x40000000),
                  blurRadius: 20,
                  offset: Offset(0, 8),
                ),
              ],
            ),
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                key: const ValueKey('detail-play'),
                // TV/平板/PC 进详情焦点先落立即播放，OK 播哪一目了然；
                // 手机触摸不抢焦点。
                autofocus: AppScope.formFactorOf(context) != FormFactor.phone,
                customBorder: const SquircleBorder(radius: V3.radiusButton),
                // 加载中点击不丢意图：记下来，剧集就绪自动开播。
                onTap: _ready
                    ? onPlay
                    : loading
                    ? () => setState(() => _playWhenReady = true)
                    : null,
                child: SizedBox(
                  height: 46,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (loading)
                        const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.2,
                            color: V3.onPillWhite,
                          ),
                        )
                      else
                        const Icon(
                          Icons.play_arrow_rounded,
                          size: 21,
                          color: V3.onPillWhite,
                        ),
                      const SizedBox(width: 6),
                      Text(
                        label,
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: V3.onPillWhite,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }
    return FocusRing(
      radius: 999,
      child: PillButton(
        key: const ValueKey('detail-play'),
        autofocus: AppScope.formFactorOf(context) != FormFactor.phone,
        label: label,
        icon: Icons.play_arrow_rounded,
        expand: true,
        onPressed: _ready
            ? onPlay
            : loading
            ? () => setState(() => _playWhenReady = true)
            : null,
      ),
    );
  }

  Widget _downloadButton(_Metrics m) => FocusRing(
    radius: 999,
    child: PillButton(
      label: tr('下载选集'),
      icon: Icons.download_rounded,
      style: PillStyle.secondary,
      onPressed: _ready ? _download : null,
    ),
  );

  /// 白色「立即播放」大胶囊 + 闪电（下一集预加载开关）+ 下载圆钮。
  /// 参考图：胶囊高约 46、下载圆钮同高、中间一枚小闪电。
  Widget _playRow(DramaDetails details, _Metrics m) => Row(
    spacing: 10,
    children: [
      Expanded(
        child: Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: SizedBox(
              width: double.infinity,
              child: _playButton(details, m),
            ),
          ),
        ),
      ),
      ListenableBuilder(
        listenable: widget.store,
        builder: (context, _) {
          final preload = widget.store.playbackPreferences.preload;
          final preloadLabel = '${tr('下一集预加载')} ${preload ? tr('开') : tr('关')}';
          return Semantics(
            button: true,
            label: preloadLabel,
            child: Tooltip(
              message: preloadLabel,
              child: InkWell(
                customBorder: const CircleBorder(),
                onTap: () => unawaited(
                  widget.store.updatePlaybackPreferences(
                    (p) => p.copyWith(preload: !p.preload),
                  ),
                ),
                child: SizedBox.square(
                  dimension: V3.headerCircleSize,
                  child: Icon(
                    Icons.bolt_rounded,
                    size: 18,
                    color: preload
                        ? V3.rating
                        : Colors.white.withValues(alpha: .45),
                  ),
                ),
              ),
            ),
          );
        },
      ),
      if (_canDownload)
        Semantics(
          button: true,
          label: tr('下载选集'),
          child: Material(
            color: V3.circleButton,
            shape: const CircleBorder(
              side: BorderSide(color: V3.glassCardBorder),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: _ready ? _download : null,
              child: SizedBox.square(
                dimension: 40,
                child: Icon(
                  Icons.download_rounded,
                  size: 19,
                  color: _ready
                      ? Colors.white
                      : Colors.white.withValues(alpha: .4),
                ),
              ),
            ),
          ),
        ),
    ],
  );

  ReservationBook get _reservations => ReservationBook(
    widget.store.preferences,
    profileId: widget.store.profile.id,
  );

  /// 预约下一季：写本机预约账本 + 加入追剧，更新检查发现新季后本地通知。
  /// 已预约再点则取消预约（追剧保留）。
  Future<void> _toggleReserve(Drama drama, {DateTime? expectedDate}) async {
    final book = _reservations;
    if (book.isReserved(drama.id)) {
      await book.cancel(drama.id);
      await FollowNotifier.syncReservations(widget.store);
      if (!mounted) return;
      setState(() {});
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('已取消预约（追剧保留）'))));
      return;
    }
    // 无痕站源不落预约账本（剧名会进预约页与系统通知），
    // 与不新增收藏一致；取消已有预约上面已放行。
    if (widget.store.isIncognito(drama.source)) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('无痕模式下不保存预约，关闭无痕后再预约'))));
      return;
    }
    // 带上待上线季的预计上线日期，到日系统定时提醒才排得上。
    await book.reserve(drama, note: tr('等下一季'), expectedDate: expectedDate);
    await FollowNotifier.syncReservations(
      widget.store,
      requestPermission: true,
    );
    if (!widget.store.isFavorite(drama.id)) {
      await widget.store.toggleFavorite(drama).catchError((Object _) {});
    }
    if (!mounted) return;
    setState(() {});
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(tr('已预约「{0}」，更新后会提醒你', [drama.title]))),
    );
  }

  /// 下一季预约玻璃卡：仅当季数据里真有待上线季时出现，不凭空造季。
  Widget? _nextSeasonCard(DramaDetails details) {
    final next = details.seasons.where((season) => season.upcoming).firstOrNull;
    if (next == null) return null;
    final reserved = _reservations.isReserved(details.drama.id);
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
      decoration: BoxDecoration(
        color: V3.glassCard,
        border: Border.all(color: V3.glassCardBorder),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        spacing: 12,
        children: [
          const Icon(Icons.calendar_month_rounded, size: 22, color: V3.rating),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 3,
              children: [
                Text(
                  tr('第 {0} 季 · 待上线', [next.number]),
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: V3.textPrimary,
                  ),
                ),
                Text(
                  tr('上线后第一时间提醒你'),
                  style: const TextStyle(fontSize: 12, color: V3.textTertiary),
                ),
              ],
            ),
          ),
          Material(
            color: reserved ? V3.pillWhite : V3.glassCard,
            shape: StadiumBorder(
              side: BorderSide(
                color: reserved ? Colors.transparent : V3.glassCardBorder,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () => unawaited(
                _toggleReserve(
                  details.drama,
                  expectedDate: DateTime.tryParse(next.drama.onlineDate),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 18,
                  vertical: 9,
                ),
                child: Text(
                  reserved ? tr('已预约') : tr('预约'),
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: reserved ? V3.onPillWhite : V3.textPrimary,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 圆入口行：追剧 / 查全季 / 剧评（或评分）/ 相关，等分整行，
  /// 圆钮约 44、下标签 12sp。追剧一点切换，查全季仅多季或有
  /// 待上线季时出现（单季无待上线季时点开只有自己一季，属无效
  /// 入口，故隐藏，其余三圆仍等分整行）。有真实评论数据的站源
  /// （红果）入口为剧评，面板内合并评分/热度/播放；无评论能力
  /// 的站源隐藏剧评、保留评分入口，不挂空白评论页。相关拉同站
  /// 同题材真实目录。
  Widget _circleEntries(DramaDetails details) {
    final seasons = details.seasons;
    final showSeasons =
        seasons.length > 1 || seasons.any((season) => season.upcoming);
    return Row(
      children: [
        Expanded(
          child: ListenableBuilder(
            listenable: widget.store,
            builder: (context, _) {
              final followed = widget.store.isFavorite(details.drama.id);
              return _circleEntry(
                key: const ValueKey('follow-toggle'),
                icon: followed ? Icons.check_rounded : Icons.add_rounded,
                label: tr('追剧'),
                active: followed,
                onTap: () => unawaited(_toggleFollow(details)),
              );
            },
          ),
        ),
        if (showSeasons)
          Expanded(
            child: _circleEntry(
              key: const ValueKey('seasons-entry'),
              icon: Icons.layers_outlined,
              label: tr('查全季'),
              onTap: () => unawaited(_openSeasonsSheet(details)),
            ),
          ),
        Expanded(
          child: dramaHasReviews(details.drama) && _hasReviews
              ? _circleEntry(
                  key: const ValueKey('reviews-entry'),
                  icon: Icons.mode_comment_outlined,
                  label: tr('剧评'),
                  onTap: () => unawaited(_openReviewsSheet(details)),
                )
              : _circleEntry(
                  key: const ValueKey('rating-entry'),
                  icon: Icons.star_outline_rounded,
                  label: tr('评分'),
                  onTap: () => unawaited(_openRatingSheet(details)),
                ),
        ),
        if (_relatedItems.isNotEmpty)
          Expanded(
            child: _circleEntry(
              key: const ValueKey('related-entry'),
              icon: Icons.grid_view_rounded,
              label: tr('相关'),
              onTap: () => unawaited(_openRelatedSheet(details)),
            ),
          ),
      ],
    );
  }

  Widget _circleEntry({
    Key? key,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool active = false,
  }) => Semantics(
    key: key,
    button: true,
    label: label,
    child: InkWell(
      customBorder: const CircleBorder(),
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 7,
        children: [
          // 圆入口必须有白色焦点环：裸 InkWell 只有淡色
          // overlay，焦点落在查全季也看不清（2026-12-20 截图）。
          FocusRing(
            radius: 22,
            child: Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: active ? V3.pillWhite : V3.circleButton,
                shape: BoxShape.circle,
                border: Border.all(color: V3.glassCardBorder),
              ),
              child: Icon(
                icon,
                size: 20,
                color: active ? V3.onPillWhite : Colors.white,
              ),
            ),
          ),
          Text(
            label,
            style: const TextStyle(fontSize: 12, color: V3.textSecondary),
          ),
        ],
      ),
    ),
  );

  /// 底部面板共用外壳：深色圆角 28 + 拖拽柄。非手机形态
  /// （平板/PC/模拟器键盘）面板必须有初始焦点：此前查全季
  /// 面板无 autofocus，焦点留在面板后面的详情/侧栏上，
  /// 方向键跑到首页、相关季选不了（Jordan 实测）。
  Future<T?> _sheet<T>(Widget Function(BuildContext) builder) {
    final keyboard = AppScope.formFactorOf(context) != FormFactor.phone;
    return _coveredByPage(
      () => showModalBottomSheet<T>(
        context: context,
        backgroundColor: V3.bgCard,
        showDragHandle: true,
        isScrollControlled: true,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
        ),
        builder: (sheetContext) => keyboard
            ? _TvInitialFocus(child: builder(sheetContext))
            : builder(sheetContext),
      ),
    );
  }

  /// 追剧一点切换：底层只有收藏与否（想看/在看/已看由观看历史
  /// 派生展示），不再弹三卡假选择；切换后用提示说明结果。
  Future<void> _toggleFollow(DramaDetails details) async {
    if (_followBusy) return;
    _followBusy = true;
    final drama = details.drama;
    final wasFollowed = widget.store.isFavorite(drama.id);
    final followState = widget.store.following(drama.id);
    try {
      await widget.store.toggleFavorite(drama);
    } catch (failure) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$failure')));
      }
      return;
    } finally {
      _followBusy = false;
    }
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          persist: false,
          content: Text(wasFollowed ? tr('已取消追剧') : tr('已加入追剧')),
          // 误点可撤销：取消追剧的把状态原样放回，刚加入的再
          // 切换一次取消，不弹确认。
          action: SnackBarAction(
            label: tr('撤销'),
            onPressed: () =>
                (wasFollowed
                        ? widget.store.restoreFavorites([
                            (drama: drama, state: followState),
                          ])
                        : widget.store.toggleFavorite(drama))
                    .catchError(
                      (Object failure) => messenger.showSnackBar(
                        SnackBar(content: Text('$failure')),
                      ),
                    ),
          ),
        ),
      );
  }

  /// 评分/热度/播放 pills（真实数据，无数据返回 null）：
  /// 评分面板与剧评面板共用，合并展示不重复控件。
  Widget? _ratingPills(Drama drama) {
    if (drama.score.isEmpty &&
        drama.heat.isEmpty &&
        (drama.views.isEmpty || drama.views == '0')) {
      return null;
    }
    return Wrap(
      spacing: 9,
      runSpacing: 9,
      children: [
        if (drama.score.isNotEmpty)
          _infoPill(Icons.star_rounded, tr('评分 {0}', [drama.score])),
        if (drama.heat.isNotEmpty)
          _infoPill(
            Icons.local_fire_department_rounded,
            tr('热度 {0}', [drama.heat]),
          ),
        if (drama.views.isNotEmpty && drama.views != '0')
          _infoPill(
            Icons.play_arrow_rounded,
            tr('播放 {0}', [_formatViews(drama.views)]),
          ),
      ],
    );
  }

  /// 剧评面板：真实评论列表（游标分页）+ 评分 pills 合并；
  /// 仅有评论能力的站源（红果）有入口，空态/失败如实展示。
  Future<void> _openReviewsSheet(DramaDetails details) async {
    final drama = details.drama;
    final repository = AppScope.of(context).repository;
    await _sheet<void>(
      (sheet) => ReviewsSheet(
        drama: drama,
        summary: _ratingPills(drama),
        load: (cursor) => repository.reviews(drama, cursor: cursor),
      ),
    );
  }

  /// 评分面板：无评论能力的站源只展示真实评分/热度/播放，
  /// 无数据时如实说明，不挂「剧评」空面板。
  Future<void> _openRatingSheet(DramaDetails details) async {
    final drama = details.drama;
    await _sheet<void>(
      (sheet) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 2, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 10,
            children: [
              Text(
                tr('评分'),
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                  color: V3.textPrimary,
                ),
              ),
              Text(
                drama.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 14, color: V3.textSecondary),
              ),
              ?_ratingPills(drama),
              if (drama.score.isEmpty &&
                  drama.heat.isEmpty &&
                  (drama.views.isEmpty || drama.views == '0')) ...[
                const SizedBox(height: 12),
                const Icon(
                  Icons.star_outline_rounded,
                  size: 36,
                  color: V3.textTertiary,
                ),
                Text(
                  tr('暂无评分数据'),
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: V3.textSecondary,
                  ),
                ),
                Text(
                  tr('当前片源没有提供评分数据'),
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 12, color: V3.textTertiary),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _infoPill(IconData icon, String label) => DecoratedBox(
    decoration: BoxDecoration(
      color: V3.glassCard,
      border: Border.all(color: V3.glassCardBorder),
      borderRadius: BorderRadius.circular(999),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 5,
        children: [
          Icon(icon, size: 15, color: V3.rating),
          Text(
            label,
            style: const TextStyle(fontSize: 13, color: V3.textPrimary),
          ),
        ],
      ),
    ),
  );

  /// 相关作品面板：同站同题材目录真实拉取，点选进详情。
  Future<void> _openRelatedSheet(DramaDetails details) async {
    final drama = details.drama;
    // 入口已预探有数据才显示，面板直接用预探结果不重复请求。
    final catalog = _relatedItems.isNotEmpty
        ? Future.value(CatalogPage(_relatedItems))
        : _loadRelated(drama).then((items) => CatalogPage(items));
    await _sheet<void>(
      (sheet) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 2, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6,
            children: [
              Text(
                tr('相关作品'),
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                  color: V3.textPrimary,
                ),
              ),
              FutureBuilder<CatalogPage>(
                future: catalog,
                builder: (context, snapshot) {
                  if (snapshot.connectionState != ConnectionState.done) {
                    return const Padding(
                      padding: EdgeInsets.symmetric(vertical: 36),
                      child: Center(
                        child: CircularProgressIndicator(strokeWidth: 2.4),
                      ),
                    );
                  }
                  final items = [
                    for (final item in snapshot.data?.items ?? const <Drama>[])
                      if (item.id != drama.id) item,
                  ].take(12).toList();
                  if (items.isEmpty) {
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 28),
                      child: Text(
                        tr('暂无相关作品'),
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 14,
                          color: V3.textTertiary,
                        ),
                      ),
                    );
                  }
                  return ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: MediaQuery.sizeOf(sheet).height * .55,
                    ),
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: items.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 4),
                      itemBuilder: (context, index) {
                        final item = items[index];
                        return Material(
                          color: Colors.transparent,
                          borderRadius: BorderRadius.circular(16),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            onTap: () {
                              Navigator.pop(sheet);
                              unawaited(
                                _coveredByPage(
                                  () => openPage<void>(
                                    this.context,
                                    (_) => DetailPage(
                                      store: widget.store,
                                      drama: item,
                                    ),
                                  ),
                                ),
                              );
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 7,
                              ),
                              child: Row(
                                spacing: 12,
                                children: [
                                  SizedBox(
                                    width: 42,
                                    height: 58,
                                    child: DramaCover(drama: item, radius: 8),
                                  ),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      spacing: 4,
                                      children: [
                                        Text(
                                          item.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 15,
                                            fontWeight: FontWeight.w600,
                                            color: V3.textPrimary,
                                          ),
                                        ),
                                        Text(
                                          [
                                            if (item.category.isNotEmpty)
                                              item.category,
                                            if (item.episodeLabel.isNotEmpty)
                                              item.episodeLabel,
                                            SourceSite.byId(item.source).name,
                                          ].join(' · '),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 12,
                                            color: V3.textTertiary,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const Icon(
                                    Icons.chevron_right_rounded,
                                    size: 20,
                                    color: V3.textTertiary,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// TV 相关作品弹窗：与手机面板同一预探数据（_relatedItems，
  /// 入口有数据才显示），形态对齐换源 TV 弹窗——首项 autofocus、
  /// TileFocus 白色细边、方向 + OK 可达、返回关闭。选中先关
  /// 弹窗再压新详情并等其返回，调用方 whenComplete 才能在
  /// 回到本详情时还焦触发钮（不提前抢焦）。
  Future<void> _openRelatedDialog(DramaDetails details) async {
    final drama = details.drama;
    final items = [
      for (final item in _relatedItems)
        if (item.id != drama.id) item,
    ].take(12).toList();
    if (items.isEmpty) return;
    final picked = await showDialog<Drama>(
      context: context,
      builder: (dialogContext) => Dialog(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640, maxHeight: 720),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 20, 24, 8),
                child: Text(
                  tr('相关作品'),
                  style: Theme.of(
                    dialogContext,
                  ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800),
                ),
              ),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: items.length,
                  itemBuilder: (context, index) {
                    final item = items[index];
                    return TileFocus(
                      builder: (focusNode) => ListTile(
                        focusNode: focusNode,
                        autofocus: index == 0,
                        leading: SizedBox(
                          width: 44,
                          height: 60,
                          child: DramaCover(
                            drama: item,
                            radius: 8,
                            details: false,
                          ),
                        ),
                        title: Text(
                          item.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          [
                            if (item.category.isNotEmpty) item.category,
                            if (item.episodeLabel.isNotEmpty) item.episodeLabel,
                            SourceSite.byId(item.source).name,
                          ].join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: const Icon(Icons.chevron_right_rounded),
                        onTap: () => Navigator.of(dialogContext).pop(item),
                      ),
                    );
                  },
                ),
              ),
              const SizedBox(height: 12),
            ],
          ),
        ),
      ),
    );
    if (picked == null || !mounted) return;
    await _coveredByPage(
      () => openPage<void>(
        context,
        (_) => DetailPage(store: widget.store, drama: picked),
      ),
    );
  }

  /// 查全季面板：系列头（图标+剧名+全N季）+ 季卡列表（封面/季标/状态/
  /// 当前勾选）+ 去搜索。预约只留页面上的待上线季卡，面板内不再重复。
  Future<void> _openSeasonsSheet(DramaDetails details) async {
    final seasons = details.seasons.isNotEmpty
        ? details.seasons
        : [DramaSeason(number: 1, drama: details.drama)];
    final currentSeason =
        seasons
            .where((season) => season.drama.id == details.drama.id)
            .firstOrNull ??
        seasons.first;
    final aired = seasons.where((season) => !season.upcoming).toList();
    final latest = aired.isEmpty
        ? currentSeason.number
        : aired.map((season) => season.number).reduce(math.max);
    final picked = await _sheet<DramaSeason>((sheet) {
      return SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 2, 20, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12,
            children: [
              Row(
                spacing: 12,
                children: [
                  Container(
                    width: 46,
                    height: 46,
                    decoration: BoxDecoration(
                      color: V3.glassCard,
                      border: Border.all(color: V3.glassCardBorder),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: const Icon(
                      Icons.layers_outlined,
                      size: 22,
                      color: V3.textPrimary,
                    ),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 4,
                      children: [
                        Row(
                          spacing: 8,
                          children: [
                            Flexible(
                              child: Text(
                                details.drama.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w700,
                                  color: V3.textPrimary,
                                ),
                              ),
                            ),
                            DecoratedBox(
                              decoration: BoxDecoration(
                                color: V3.glassCard,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 9,
                                  vertical: 3,
                                ),
                                child: Text(
                                  tr('全 {0} 季', [seasons.length]),
                                  style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: V3.textSecondary,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        Text(
                          currentSeason.number >= latest
                              ? tr('当前正在看第 {0} 季，已是最新一季', [
                                  currentSeason.number,
                                ])
                              : tr('当前正在看第 {0} 季', [currentSeason.number]),
                          style: const TextStyle(
                            fontSize: 12,
                            color: V3.textTertiary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const Divider(height: 1, color: V3.glassCardBorder),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(sheet).height * .42,
                ),
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: seasons.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 10),
                  itemBuilder: (context, index) {
                    final season = seasons[index];
                    final current = season.drama.id == details.drama.id;
                    final watched = widget.store.watched(season.drama.id);
                    final status = current
                        ? tr('正在查看')
                        : season.upcoming
                        ? tr('待上线')
                        : watched != null && !watched.finished
                        ? tr('看至第{0}集', [watched.episode])
                        : '';
                    return FocusRing(
                      radius: 16,
                      child: Material(
                        color: V3.glassCard,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                          side: const BorderSide(color: V3.glassCardBorder),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          onTap: current || season.upcoming
                              ? null
                              : () => Navigator.pop(sheet, season),
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(12, 12, 14, 12),
                            child: Row(
                              spacing: 12,
                              children: [
                                SizedBox(
                                  width: 42,
                                  height: 58,
                                  child: DramaCover(
                                    drama: season.drama,
                                    radius: 8,
                                  ),
                                ),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    spacing: 5,
                                    children: [
                                      Row(
                                        spacing: 8,
                                        children: [
                                          DecoratedBox(
                                            decoration: BoxDecoration(
                                              color: V3.pillWhite,
                                              borderRadius:
                                                  BorderRadius.circular(999),
                                            ),
                                            child: Padding(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 9,
                                                    vertical: 2,
                                                  ),
                                              child: Text(
                                                tr('第 {0} 季', [season.number]),
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                  fontWeight: FontWeight.w700,
                                                  color: V3.onPillWhite,
                                                ),
                                              ),
                                            ),
                                          ),
                                          if (status.isNotEmpty)
                                            Text(
                                              status,
                                              style: const TextStyle(
                                                fontSize: 13,
                                                fontWeight: FontWeight.w600,
                                                color: V3.textPrimary,
                                              ),
                                            ),
                                        ],
                                      ),
                                      Text(
                                        season.drama.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 15,
                                          fontWeight: FontWeight.w600,
                                          color: V3.textPrimary,
                                        ),
                                      ),
                                      Text(
                                        [
                                          SourceSite.byId(
                                            season.drama.source,
                                          ).name,
                                          if (season
                                              .drama
                                              .episodeLabel
                                              .isNotEmpty)
                                            season.drama.episodeLabel,
                                          if (season.onlineLabel
                                              case final label?)
                                            label,
                                        ].join(' · '),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 12,
                                          color: V3.textTertiary,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                if (current)
                                  const Icon(
                                    Icons.check_circle_rounded,
                                    size: 23,
                                    color: Colors.white,
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
              TextButton.icon(
                onPressed: () {
                  Navigator.pop(sheet);
                  unawaited(
                    _coveredByPage(
                      () => openPage<void>(
                        context,
                        (_) => SearchPage(
                          store: widget.store,
                          source: SourceSite.byId(details.drama.source),
                          query: details.drama.title,
                        ),
                      ),
                    ),
                  );
                },
                icon: const Icon(Icons.search_rounded, size: 17),
                label: Text(tr('没找到想看的季？去搜索')),
                style: TextButton.styleFrom(
                  foregroundColor: V3.textSecondary,
                  textStyle: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    });
    if (picked != null && mounted) await _selectSeason(picked);
  }

  /// 多线路 chips：选中白底黑字，未选玻璃胶囊；点选真实切换线路。
  Widget _lineChips(DramaDetails details) {
    if (!_v3) {
      return PlayLineChips(
        lines: details.playLines,
        currentId: details.lineId,
        onSelected: _selectLine,
      );
    }
    return Row(
      children: [
        Text(
          tr('线路'),
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: V3.textSecondary,
          ),
        ),
        const SizedBox(width: V3.chipGap),
        Expanded(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              spacing: V3.chipGap,
              children: [
                for (final line in details.playLines)
                  _whiteChip(
                    label: line.name,
                    selected: line.id == details.lineId,
                    onTap: () => _selectLine(line.id),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _whiteChip({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) => FocusRing(
    radius: V3.radiusChip,
    child: Material(
      color: selected ? V3.pillWhite : V3.glassCard,
      shape: StadiumBorder(
        side: BorderSide(
          color: selected ? Colors.transparent : V3.glassCardBorder,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          height: V3.chipHeight,
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: V3.chipPaddingH),
          child: Text(
            label,
            style: TextStyle(
              fontSize: V3.fontChip,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w600,
              color: selected
                  ? V3.onPillWhite
                  : Colors.white.withValues(alpha: .85),
            ),
          ),
        ),
      ),
    ),
  );

  Widget _episodeStatus(DramaDetails details, {bool autofocus = false}) =>
      FadeSwitcher(
        child: details.loading
            ? StatusView.loading(key: ValueKey('loading'))
            : _episodeError(details, autofocus),
      );

  Widget _episodeError(DramaDetails details, bool autofocus) {
    final unavailable = details.errorCode == 'source_unavailable';
    return StatusView(
      key: const ValueKey('error'),
      title: unavailable
          ? tr('剧集已下架或不存在')
          : details.error != null
          ? tr('剧集信息暂时不可用')
          : tr('暂时没有可播放的集数'),
      message: unavailable
          ? tr('该剧集可能已被下架或删除。')
          : details.error ?? tr('可以更新剧集信息后重试。'),
      icon: Icons.error_outline_rounded,
      action: unavailable ? null : tr('重试'),
      onAction: unavailable ? null : details.load,
      autofocus: autofocus,
    );
  }

  Widget _episodeTitle(DramaDetails details, _Metrics m) {
    final current = details.currentIndex;
    final summary = [
      episodeCountLabel(
        details.episodes.length,
        ongoing: details.drama.releaseStatus == 'ongoing',
      ),
      if (current != null) tr('当前第 {0} 集', [details.episodes[current].number]),
    ].join(' · ');
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          tr('选集'),
          style: TextStyle(
            fontSize: m.section,
            fontWeight: FontWeight.w700,
            color: _v3 ? V3.textPrimary : null,
          ),
        ),
        const SizedBox(width: 8),
        Text(
          summary,
          style: TextStyle(
            fontSize: m.summary,
            color: _v3
                ? V3.textTertiary
                : Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  Widget _episodeHeader(DramaDetails details, _Metrics m) {
    if (!_v3) {
      return Row(
        children: [
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: _episodeTitle(details, m),
            ),
          ),
          if (details.episodes.length > 1)
            const Padding(
              padding: EdgeInsets.only(right: 4),
              child: EpisodeOrderToggle(),
            ),
          if (details.currentIndex case final current?)
            TextButton(
              onPressed: () => _locate(current),
              child: Text(tr('定位当前')),
            ),
        ],
      );
    }
    // 参考图：左「选集」大粗体，右「共 N 集」灰小字。
    // 点右侧计数定位当前集，保留原定位能力。
    final current = details.currentIndex;
    return Row(
      children: [
        Text(
          tr('选集'),
          style: TextStyle(
            fontSize: m.section,
            fontWeight: FontWeight.w800,
            color: V3.textPrimary,
          ),
        ),
        const Spacer(),
        if (details.episodes.length > 1)
          const Padding(
            padding: EdgeInsets.only(right: 8),
            child: EpisodeOrderToggle(dark: true),
          ),
        // 分组只留下方横滑胶囊（与滑动分页同步、自动滚到当前段），
        // 不再另设「全部」选段面板与胶囊重复。
        Semantics(
          button: current != null,
          label: current != null ? tr('定位当前') : null,
          child: InkWell(
            borderRadius: BorderRadius.circular(999),
            onTap: current != null ? () => _locate(current) : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              child: Text(
                episodeCountLabel(
                  details.episodes.length,
                  ongoing: details.drama.releaseStatus == 'ongoing',
                ),
                style: TextStyle(fontSize: m.summary, color: V3.textTertiary),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _seasonRow(DramaDetails details, _Metrics m) => SeasonStrip(
    seasons: details.seasons,
    current: details.drama.id,
    store: widget.store,
    metaSize: m.meta,
    tagSize: m.tag,
    sectionSize: m.section,
    currentStatus: tr('正在浏览'),
    collapsed: AppScope.formFactorOf(context) == FormFactor.window,
    onSelected: (season) => unawaited(_selectSeason(season)),
  );

  void _selectLine(String lineId) {
    final details = _details!;
    if (lineId == details.lineId) return;
    // 预开的播放句柄绑的是旧线路选集，作废重开。
    _handle?.dispose();
    _handle = null;
    details.selectLine(lineId);
  }

  Future<void> _selectSeason(DramaSeason season) async {
    final details = _details!;
    if (season.drama.id == details.drama.id) return;
    _handle?.dispose();
    _handle = null;
    await details.selectSeason(season);
  }

  /// 手机分组胶囊行：与宽屏同口径全构建（懒加载时续播远组的
  /// 胶囊未构建、reveal 滚不回），当前组变化时最小滚动滚入可见，
  /// 已可见不居中、不跳动（含倒序翻转后）。
  Widget _phoneGroupBar(
    DramaDetails details,
    _Metrics m, {
    required double left,
    required double right,
  }) {
    if (_revealedGroup != details.group) {
      _revealedGroup = details.group;
      _revealGroupChip(details.group);
    }
    return SizedBox(
      height: m.chip + 12,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.fromLTRB(
          (_v3 ? 16 : 20) + left,
          10,
          (_v3 ? 16 : 20) + right,
          0,
        ),
        child: Row(
          spacing: 8,
          children: [
            for (var position = 0; position < details.groupCount; position++)
              _groupChip(
                details,
                m,
                episodeGroupAtDisplayPosition(
                  details.episodes.length,
                  position,
                  EpisodeOrder.reversed.value,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _wideGroupBar(DramaDetails details, _Metrics m) {
    // 快速选集恒为单行横排横滑（Jordan 定版），不再平铺换行占
    // 纵向空间；当前段由胶囊高亮标明并自动滚入可见区。
    // 全构建而非懒加载：段数通常不多，屏外胶囊也有 context，
    // _revealGroupChip 才能把当前段滚入可见区（续播到远段时）。
    if (_revealedGroup != details.group) {
      _revealedGroup = details.group;
      _revealGroupChip(details.group);
    }
    return SizedBox(
      height: m.chip + 6,
      child: SingleChildScrollView(
        controller: _groupScroll,
        scrollDirection: Axis.horizontal,
        child: Row(
          spacing: 8,
          children: [
            for (var position = 0; position < details.groupCount; position++)
              _groupChip(
                details,
                m,
                episodeGroupAtDisplayPosition(
                  details.episodes.length,
                  position,
                  EpisodeOrder.reversed.value,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _groupChip(DramaDetails details, _Metrics m, int group) => _GroupChip(
    key: _groupKey(group),
    label: episodeGroupLabelOrdered(
      details.episodes,
      group,
      EpisodeOrder.reversed.value,
    ),
    selected: group == details.group,
    metrics: m,
    v3: _v3,
    onPressed: () => details.selectGroup(group),
  );

  PageController _groupPagerFor(DramaDetails details) {
    final drama = details.drama.id;
    final pager = _groupPager;
    if (pager != null && drama == _groupPagerDrama) return pager;
    if (pager != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => pager.dispose());
    }
    _groupPagerDrama = drama;
    _groupTarget = null;
    _groupDragging = false;
    return _groupPager = PageController(
      initialPage: episodeGroupDisplayPosition(
        details.episodes.length,
        details.group,
        EpisodeOrder.reversed.value,
      ),
    );
  }

  Widget _swipeGroups(DramaDetails details, _Metrics m, {double gutter = 0}) {
    final pager = _groupPagerFor(details);
    final group = details.group;
    WidgetsBinding.instance.addPostFrameCallback((_) => _followGroup(group));
    if (_pagerOrderSeen != EpisodeOrder.reversed.value) {
      _pagerOrderSeen = EpisodeOrder.reversed.value;
      // 顺序翻转直接跳到当前组的新展示页，不演假滑动。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !pager.hasClients) return;
        _groupTarget = null;
        pager.jumpToPage(
          episodeGroupDisplayPosition(
            details.episodes.length,
            group,
            EpisodeOrder.reversed.value,
          ),
        );
      });
    }
    final extent = _cellExtent(details, m);
    final body = Builder(
      builder: (context) {
        final columns = _EpisodeColumnsScope.of(context);
        double heightOf(int position) {
          final group = episodeGroupAtDisplayPosition(
            details.episodes.length,
            position,
            EpisodeOrder.reversed.value,
          );
          final rows = (details.episodesIn(group).length / columns).ceil();
          return rows * extent + math.max(0, rows - 1) * m.cellGap;
        }

        return NotificationListener<ScrollNotification>(
          onNotification: (notification) =>
              _groupScrolled(notification, details),
          child: AnimatedBuilder(
            animation: pager,
            builder: (context, child) {
              final page =
                  pager.hasClients &&
                      pager.positions.length == 1 &&
                      pager.position.hasContentDimensions
                  ? pager.page ?? group.toDouble()
                  : group.toDouble();
              final last = details.groupCount - 1;
              final low = page.floor().clamp(0, last);
              final high = (low + 1).clamp(0, last);
              return SizedBox(
                height: lerpDouble(heightOf(low), heightOf(high), page - low),
                child: child,
              );
            },
            child: PageView.builder(
              key: ValueKey(details.drama.id),
              controller: pager,
              itemCount: details.groupCount,
              itemBuilder: (context, position) => OverflowBox(
                alignment: Alignment.topCenter,
                maxHeight: double.infinity,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: gutter),
                  child: _groupRows(
                    details,
                    m,
                    episodeGroupAtDisplayPosition(
                      details.episodes.length,
                      position,
                      EpisodeOrder.reversed.value,
                    ),
                    columns,
                    extent,
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
    return LayoutBuilder(
      builder: (context, constraints) => _EpisodeColumnsScope(
        columns: _columnsFor(details, m, constraints.maxWidth - gutter * 2),
        child: body,
      ),
    );
  }

  bool _groupScrolled(ScrollNotification notification, DramaDetails details) {
    if (notification.depth != 0 ||
        notification.metrics.axis != Axis.horizontal) {
      return false;
    }
    if (notification is ScrollStartNotification &&
        notification.dragDetails != null) {
      _groupDragging = true;
      _groupTarget = null;
    } else if (notification is ScrollEndNotification && _groupDragging) {
      _groupDragging = false;
      final page = _groupPager?.page?.round();
      if (page != null) {
        final group = episodeGroupAtDisplayPosition(
          details.episodes.length,
          page,
          EpisodeOrder.reversed.value,
        );
        if (group != details.group) _swipeTo(details, group);
      }
    }
    return false;
  }

  void _followGroup(int group) {
    final pager = _groupPager;
    if (!mounted || pager == null || !pager.hasClients || _groupDragging) {
      return;
    }
    // 分页下标是展示位置，group 是绝对组号，倒序时两者镜像。
    final target = episodeGroupDisplayPosition(
      _details!.episodes.length,
      group,
      EpisodeOrder.reversed.value,
    );
    final page = pager.page;
    if (page == null || _groupTarget == target) return;
    if ((page - target).abs() < .01) return;
    final from = page.round();
    if ((target - from).abs() > 1) {
      pager.jumpToPage(target > from ? target - 1 : target + 1);
    }
    _groupTarget = target;
    unawaited(
      pager
          .animateToPage(
            target,
            duration: Motion.of(context, Motion.long),
            curve: Motion.standard,
          )
          .whenComplete(() {
            if (_groupTarget == group) _groupTarget = null;
          }),
    );
  }

  void _renewKeys(String drama) {
    if (drama == _keyedDrama) return;
    _keyedDrama = drama;
    _currentEpisode = GlobalKey();
    _groupKeys.clear();
  }

  GlobalKey _groupKey(int group) {
    while (_groupKeys.length <= group) {
      _groupKeys.add(GlobalKey());
    }
    return _groupKeys[group];
  }

  void _swipeTo(DramaDetails details, int group) {
    details.selectGroup(group);
    _revealGroupChip(group);
  }

  void _revealGroupChip(int group) {
    // 最小滚动：已可见不动、首末钳制不居中，横滑切组/点按
    // 相邻胶囊时胶囊行不跳。首帧胶囊尚未构建，post-frame 再查。
    final duration = Motion.of(context, Motion.medium);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      revealChipMinimally(
        _groupKey(group).currentContext,
        duration: duration,
        curve: Motion.standard,
      );
    });
  }

  int _columnsFor(DramaDetails details, _Metrics m, double width) {
    if (!episodesNamed(details.episodes)) return m.columnsFor(width);
    return math.max(1, ((width + m.cellGap) / (280 + m.cellGap)).floor());
  }

  double _cellExtent(DramaDetails details, _Metrics m) {
    final named = episodesNamed(details.episodes);
    final base = named && m.columns == 0 ? 44.0 : m.cell;
    final text = named && m.columns == 0 ? 14.0 : m.cellText;
    return math.max(base, MediaQuery.textScalerOf(context).scale(text) + 24);
  }

  Widget _grid(DramaDetails details, _Metrics m) {
    final extent = _cellExtent(details, m);
    final body = Builder(
      builder: (context) {
        final fade = Motion.of(context, Motion.medium);
        return TweenAnimationBuilder<double>(
          tween: Tween(begin: fade == Duration.zero ? 1 : 0, end: 1),
          duration: fade,
          curve: Motion.standard,
          builder: (context, value, child) =>
              Opacity(opacity: value, child: child),
          child: _groupRows(
            details,
            m,
            details.group,
            _EpisodeColumnsScope.of(context),
            extent,
          ),
        );
      },
    );
    return LayoutBuilder(
      builder: (context, constraints) => _EpisodeColumnsScope(
        columns: _columnsFor(details, m, constraints.maxWidth),
        child: body,
      ),
    );
  }

  Widget _groupRows(
    DramaDetails details,
    _Metrics m,
    int group,
    int columns,
    double extent,
  ) {
    final current = details.currentIndex;
    final episodes = details.episodesIn(group);
    final named = episodesNamed(details.episodes);
    Widget cell(int offset) {
      final index = episodeIndexAtOffset(
        details.episodes.length,
        group,
        offset,
        EpisodeOrder.reversed.value,
      );
      final episode = details.episodes[index];
      return _EpisodeCell(
        key: index == current
            ? _currentEpisode
            : ValueKey('episode-${episode.number}'),
        episode: episode,
        named: named,
        metrics: m,
        current: index == current,
        watched: current != null && index < current,
        v3: _v3,
        onPressed: () => unawaited(_play(index)),
      );
    }

    return Column(
      spacing: m.cellGap,
      children: [
        for (var row = 0; row < episodes.length; row += columns)
          SizedBox(
            height: extent,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: m.cellGap,
              children: [
                for (var offset = row; offset < row + columns; offset++)
                  Expanded(
                    child: offset < episodes.length
                        ? cell(offset)
                        : const SizedBox.shrink(),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

class _GroupChip extends StatelessWidget {
  const _GroupChip({
    super.key,
    required this.label,
    required this.selected,
    required this.metrics,
    required this.onPressed,
    this.v3 = false,
  });
  final String label;
  final bool selected;
  final _Metrics metrics;
  final VoidCallback onPressed;
  final bool v3;

  @override
  Widget build(BuildContext context) {
    if (!v3) {
      return FocusRing(
        radius: metrics.chipRadius,
        child: PillButton(
          label: label,
          dense: true,
          style: selected ? PillStyle.primary : PillStyle.chip,
          onPressed: onPressed,
        ),
      );
    }
    // 选集分段胶囊（1-20/21-40…）：选中白底黑字，未选玻璃胶囊。
    return FocusRing(
      radius: V3.radiusChip,
      child: Material(
        color: selected ? V3.pillWhite : V3.glassCard,
        shape: StadiumBorder(
          side: BorderSide(
            color: selected ? Colors.transparent : V3.glassCardBorder,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed,
          child: Container(
            height: V3.chipHeight,
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: V3.chipPaddingH),
            child: Text(
              label,
              style: TextStyle(
                fontSize: V3.fontChip,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w600,
                color: selected
                    ? V3.onPillWhite
                    : Colors.white.withValues(alpha: .85),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _EpisodeCell extends StatelessWidget {
  const _EpisodeCell({
    super.key,
    required this.episode,
    required this.named,
    required this.metrics,
    required this.current,
    required this.watched,
    required this.onPressed,
    this.v3 = false,
  });
  final Episode episode;
  final bool named;
  final _Metrics metrics;
  final bool current;
  final bool watched;
  final bool v3;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final skin = appSkinOf(context);
    final dark = theme.brightness == Brightness.dark;
    final radius = BorderRadius.circular(metrics.cellRadius);
    // 当前集与主按钮同一套：强调色的容器档，深色浅色都自动配对，不再写死黑白。
    final inverseFill = theme.colorScheme.primaryContainer;
    final inverseText = theme.colorScheme.onPrimaryContainer;
    final style = TextStyle(
      fontSize: named && metrics.columns == 0 ? 14 : metrics.cellText,
      // 参考图集数格数字近白半粗；已看只轻微降灰，不消失。
      fontWeight: v3
          ? current
                ? FontWeight.w700
                : FontWeight.w600
          : current
          ? FontWeight.w700
          : watched
          ? FontWeight.w400
          : FontWeight.w500,
      color: v3
          ? current
                ? V3.onPillWhite
                : watched
                ? V3.textSecondary
                : V3.textPrimary
          : current
          ? inverseText
          : watched
          ? skin.tertiaryText
          : skin.primaryText,
    );
    return FocusRing(
      radius: metrics.cellRadius,
      child: Semantics(
        button: true,
        label: [
          named ? episode.label : tr('第 {0} 集', [episode.number]),
          if (episode.vip) 'VIP',
        ].join(tr('，')),
        excludeSemantics: true,
        child: Material(
          // V3 集数格：当前集白格黑字，其余玻璃格白字。
          color: v3
              ? current
                    ? V3.pillWhite
                    : V3.glassCard
              : current
              ? inverseFill
              : Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: radius,
            side: current
                ? BorderSide.none
                : BorderSide(color: v3 ? V3.glassCardBorder : skin.border),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onPressed,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (named)
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      14,
                      0,
                      episode.vip ? 36 : 14,
                      0,
                    ),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        episode.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: style,
                      ),
                    ),
                  )
                else
                  Center(child: Text('${episode.number}', style: style)),
                if (episode.vip)
                  Positioned(
                    right: 5,
                    top: 4,
                    child: Text(
                      'VIP',
                      style: TextStyle(
                        fontSize: metrics.cellText - 7,
                        fontWeight: FontWeight.w800,
                        color: dark ? vipGold : const Color(0xFFB08200),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// TV 初始落焦包装：目标页（下载选集）自身无 autofocus 时，
/// 首帧后把焦点落到页内顶栏最右的可聚焦控件（下载页即
/// 「加入下载」，集数已预选，OK 直接加入；其禁用时落 ⋮ 菜单），
/// 之后方向键走全局最近邻遍历、OK 激活、返回退出。页内已有
/// 焦点（用户已操作/页面自带 autofocus）时不抢。
class _TvInitialFocus extends StatefulWidget {
  const _TvInitialFocus({required this.child});
  final Widget child;

  @override
  State<_TvInitialFocus> createState() => _TvInitialFocusState();
}

class _TvInitialFocusState extends State<_TvInitialFocus> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _focusFirst());
  }

  bool _inside(BuildContext? nodeContext) {
    if (nodeContext == null) return false;
    var found = false;
    nodeContext.visitAncestorElements((element) {
      if (element == context) {
        found = true;
        return false;
      }
      return true;
    });
    return found;
  }

  void _focusFirst() {
    if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
    final primary = FocusManager.instance.primaryFocus;
    if (primary != null &&
        primary is! FocusScopeNode &&
        _inside(primary.context)) {
      return;
    }
    final candidates = <(FocusNode, Rect)>[];
    for (final node in FocusScope.of(context).descendants) {
      if (node is FocusScopeNode ||
          !node.canRequestFocus ||
          node.skipTraversal ||
          !_inside(node.context)) {
        continue;
      }
      final box = node.context!.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) continue;
      if (box.size.isEmpty) continue;
      candidates.add((node, box.localToGlobal(Offset.zero) & box.size));
    }
    if (candidates.isEmpty) return;
    // 顶栏带（页头行）内取最右；无顶栏候选时按阅读序首个。
    final header = candidates.where((c) => c.$2.top < 100).toList()
      ..sort((a, b) => b.$2.right.compareTo(a.$2.right));
    if (header.isNotEmpty) {
      focusSync(header.first.$1);
      return;
    }
    candidates.sort((a, b) {
      final byTop = a.$2.top.compareTo(b.$2.top);
      return byTop != 0 ? byTop : a.$2.left.compareTo(b.$2.left);
    });
    focusSync(candidates.first.$1);
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _DescriptionDialog extends StatefulWidget {
  const _DescriptionDialog({required this.drama});
  final Drama drama;

  @override
  State<_DescriptionDialog> createState() => _DescriptionDialogState();
}

class _DescriptionDialogState extends State<_DescriptionDialog> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(KeyEvent event) {
    final step = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => -120.0,
      LogicalKeyboardKey.arrowDown => 120.0,
      _ => null,
    };
    if (event is KeyUpEvent || step == null) return KeyEventResult.ignored;
    if (_scroll.hasClients) {
      final position = _scroll.position;
      _scroll.animateTo(
        (position.pixels + step).clamp(0, position.maxScrollExtent),
        duration: const Duration(milliseconds: 150),
        curve: Curves.easeOut,
      );
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onKeyEvent: (_, event) => _onKey(event),
    child: AlertDialog(
      title: Text(widget.drama.title),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          controller: _scroll,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 12,
            children: [
              Text(
                widget.drama.description,
                style: const TextStyle(fontSize: 16, height: 1.7),
              ),
              TranslatedText(
                widget.drama.description,
                style: const TextStyle(
                  fontSize: 16,
                  height: 1.7,
                  fontStyle: FontStyle.italic,
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            autofocus: true,
            onPressed: () => Navigator.of(context).pop(),
            child: Text(tr('关闭')),
          ),
        ),
      ],
    ),
  );
}

class _OtherFollowsDialog extends StatefulWidget {
  const _OtherFollowsDialog({required this.store, required this.drama});
  final LocalStore store;
  final Drama drama;

  @override
  State<_OtherFollowsDialog> createState() => _OtherFollowsDialogState();
}

class _OtherFollowsDialogState extends State<_OtherFollowsDialog> {
  Set<String>? _followed;
  final _busy = <String>{};
  String? _error;
  final _doneFocus = FocusNode(debugLabel: 'other-follows-done');
  final _firstRowFocus = FocusNode(debugLabel: 'other-follows-first');

  @override
  void dispose() {
    _doneFocus.dispose();
    _firstRowFocus.dispose();
    super.dispose();
  }

  List<LocalProfile> get _others => [
    for (final profile in widget.store.profiles)
      if (!profile.admin) profile,
  ];

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final followed = await widget.store.profilesFollowing(widget.drama.id);
      if (mounted) setState(() => _followed = followed);
    } catch (failure) {
      if (mounted) {
        setState(() {
          _followed = {};
          _error = failure is StateError ? failure.message : '$failure';
        });
      }
    }
    if (!mounted || _followed == null) return;
    // 加载完首焦落首个可选项行：焦点仍在完成钮（加载期
    // 落点）或悬空时才移，用户已移焦不抢；手机/PC 不动。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final form = AppScope.formFactorOf(context);
      if (!AppScope.tvLayoutOf(context) && form != FormFactor.pad) return;
      final primary = FocusManager.instance.primaryFocus;
      if (primary != null &&
          primary is! FocusScopeNode &&
          primary != _doneFocus) {
        return;
      }
      if (_firstRowFocus.canRequestFocus && _firstRowFocus.context != null) {
        _firstRowFocus.requestFocus();
      }
    });
  }

  Future<void> _toggle(LocalProfile profile, bool next) async {
    if (_busy.contains(profile.id)) return;
    setState(() {
      _busy.add(profile.id);
      _error = null;
      if (next) {
        _followed!.add(profile.id);
      } else {
        _followed!.remove(profile.id);
      }
    });
    try {
      await widget.store.setFavoriteForProfile(
        profile.id,
        widget.drama,
        following: next,
      );
    } catch (failure) {
      if (!mounted) return;
      setState(() {
        if (next) {
          _followed!.remove(profile.id);
        } else {
          _followed!.add(profile.id);
        }
        _error = failure is StateError ? failure.message : '$failure';
      });
    } finally {
      if (mounted) setState(() => _busy.remove(profile.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final followed = _followed;
    final others = _others;
    final firstEnabled = others.indexWhere(
      (profile) =>
          (followed?.contains(profile.id) ?? false) ||
          profile.allows(widget.drama.source),
    );
    return AlertDialog(
      title: Text(tr('为其他用户追剧')),
      content: SizedBox(
        width: 420,
        child: followed == null
            ? const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Center(
                  heightFactor: 1,
                  child: SizedBox.square(
                    dimension: 24,
                    child: CircularProgressIndicator(strokeWidth: 2.5),
                  ),
                ),
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 360),
                    child: ListView(
                      shrinkWrap: true,
                      children: [
                        for (final (index, profile) in others.indexed)
                          Builder(
                            builder: (context) {
                              final checked = followed.contains(profile.id);
                              final allowed = profile.allows(
                                widget.drama.source,
                              );
                              // busy 只拦动作不禁用：禁用会把正停
                              // 在该行的遥控焦点收走掉回 scope。
                              final enabled = checked || allowed;
                              final subtitle = !allowed
                                  ? tr('未开放此站源')
                                  : !profile.browse
                                  ? tr('仅看追剧')
                                  : null;
                              return TileFocus(
                                key: ValueKey(profile.id),
                                focusNode: index == firstEnabled
                                    ? _firstRowFocus
                                    : null,
                                builder: (focusNode) => ListTile(
                                  focusNode: focusNode,
                                  autofocus: index == firstEnabled,
                                  enabled: enabled,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  title: Text(
                                    profile.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: subtitle == null
                                      ? null
                                      : Text(subtitle),
                                  trailing: ExcludeFocus(
                                    child: Checkbox(
                                      value: checked,
                                      onChanged: enabled
                                          ? (value) =>
                                                _toggle(profile, value ?? false)
                                          : null,
                                    ),
                                  ),
                                  onTap: enabled
                                      ? () {
                                          if (!_busy.contains(profile.id)) {
                                            _toggle(profile, !checked);
                                          }
                                        }
                                      : null,
                                ),
                              );
                            },
                          ),
                      ],
                    ),
                  ),
                  if (_error case final error?)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(
                        error,
                        style: TextStyle(fontSize: 14, color: colors.error),
                      ),
                    ),
                ],
              ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: FilledButton(
            focusNode: _doneFocus,
            // 加载期/无可选项时完成钮是初始落点，不出现
            // 弹窗无焦点；加载完 _load 把首焦移首行（焦点
            // 仍在完成钮时），autofocus 不抢已移焦用户。
            autofocus: followed == null || firstEnabled < 0,
            onPressed: () => Navigator.of(context).pop(),
            child: Text(tr('完成')),
          ),
        ),
      ],
    );
  }
}

class _DetailSplitScope extends InheritedWidget {
  const _DetailSplitScope({required this.split, required super.child});
  final bool split;

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_DetailSplitScope>()!.split;

  @override
  bool updateShouldNotify(_DetailSplitScope oldWidget) =>
      split != oldWidget.split;
}

class _EpisodeColumnsScope extends InheritedWidget {
  const _EpisodeColumnsScope({required this.columns, required super.child});
  final int columns;

  static int of(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<_EpisodeColumnsScope>()!
      .columns;

  @override
  bool updateShouldNotify(_EpisodeColumnsScope oldWidget) =>
      columns != oldWidget.columns;
}
