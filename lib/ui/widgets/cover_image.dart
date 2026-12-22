import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../cover_loader.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../cover_blur.dart';
import '../theme/motion.dart';
import '../v3/squircle.dart';
import '../v3/v3_tokens.dart';
import 'group_card.dart';

/// 封面解码宽分桶（308 流畅度）：未显式指定 decodeWidth
/// 时按实际显示宽×DPR 选不小于需求的最小桶，上限仍是
/// 历史默认 380 不放大。旧口径所有封面一律按 380 解码：
/// 42–54 宽的列表缩略图、84–96 宽的榜单/日历行、TV
/// 约 150 宽的栅格卡都在解 2.5–9 倍宽的图，解码耗时与
/// 解码缓存占用按像素面积放大（380² 对 128² 约 8.8 倍）。
/// 分桶而非精确宽：同尺寸卡共用同一缓存键，滚动回看
/// 仍同步命中；窗口微调不跨桶不重解码。
@visibleForTesting
int coverDecodeWidthFor(double displayWidth, double devicePixelRatio) {
  if (!displayWidth.isFinite || displayWidth <= 0) {
    return CoverImage.defaultDecodeWidth;
  }
  final need = (displayWidth * devicePixelRatio).ceil();
  for (final bucket in const [64, 96, 128, 160, 192, 256, 320]) {
    if (need <= bucket) return bucket;
  }
  return CoverImage.defaultDecodeWidth;
}

const vipGold = Color(0xFFF6C86B);
const onVipGold = Color(0xFF40300D);

class VipBadge extends StatelessWidget {
  const VipBadge({super.key});

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
    decoration: BoxDecoration(
      color: vipGold,
      borderRadius: BorderRadius.circular(V3.radiusBadge),
    ),
    child: const Text(
      'VIP',
      style: TextStyle(
        color: onVipGold,
        fontSize: 11,
        fontWeight: FontWeight.w800,
        height: 1.2,
      ),
    ),
  );
}

class DramaCover extends StatelessWidget {
  const DramaCover({
    super.key,
    required this.drama,
    this.radius = V3.radiusPoster,
    this.details = true,
    this.rank,
    this.showScore = false,
    this.exploreBlur = false,
    this.decodeWidth,
  });
  final Drama drama;
  final double radius;
  final bool details;
  final bool exploreBlur;
  final bool showScore;
  final int? rank;

  /// 显式解码宽（大海报/hero 用）；null 按显示宽分桶
  /// 自适应，见 [coverDecodeWidthFor]。
  final int? decodeWidth;
  static const imagesDisabled = bool.fromEnvironment('DISABLE_REMOTE_IMAGES');

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final placeholder = ColoredBox(
      color: glassDarkOf(context)
          ? V3.bgTertiary
          : colors.surfaceContainerHighest,
      child: Center(
        child: Icon(
          Icons.movie_creation_outlined,
          size: 36,
          color: glassDarkOf(context)
              ? V3.textTertiary
              : colors.onSurfaceVariant,
        ),
      ),
    );
    Widget image = !imagesDisabled && drama.id.isNotEmpty
        ? CoverImage(
            key: ValueKey('${drama.id}\u0000${drama.cover}'),
            drama: drama,
            repository: AppScope.of(context).repository,
            placeholder: placeholder,
            decodeWidth: decodeWidth,
            // 遥控形态（TV/pad）封面失败不摆重试钮：它会
            // 劫走栅格方向键逐格落点（卡→重试钮→下一卡），
            // 且遥控无点按重试路径；手机/PC 保留点按重试。
            retryable:
                AppScope.formFactorOf(context) != FormFactor.television &&
                AppScope.formFactorOf(context) != FormFactor.pad,
          )
        : placeholder;
    final blurred =
        CoverBlurScope.of(context)?.blurs(drama, explore: exploreBlur) ?? false;
    if (blurred) {
      image = FittedBox(
        fit: BoxFit.cover,
        child: SizedBox(
          width: 96,
          height: 144,
          child: RepaintBoundary(
            child: ImageFiltered(
              imageFilter: ImageFilter.blur(
                sigmaX: 8,
                sigmaY: 8,
                tileMode: TileMode.clamp,
              ),
              child: image,
            ),
          ),
        ),
      );
    }
    // 海报统一 Squircle 超椭圆圆角（ArcaneTV 形状语言借鉴）。
    return SquircleClip(
      radius: radius,
      child: Stack(
        fit: StackFit.expand,
        children: [
          image,
          if (details)
            const IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.center,
                    end: Alignment.bottomCenter,
                    colors: [Colors.transparent, Color(0xC7000000)],
                  ),
                ),
              ),
            ),
          if (details &&
              (drama.episodeLabel.isNotEmpty || drama.badge.isNotEmpty))
            Positioned(
              left: 9,
              bottom: 9,
              child: Text(
                drama.episodeLabel.isNotEmpty
                    ? drama.episodeLabel
                    : drama.badge,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: V3.fontCardSub,
                  height: V3.cardSubLineHeight,
                ),
              ),
            ),
          if (details && showScore && drama.score.isNotEmpty)
            Positioned(
              right: 9,
              bottom: 9,
              child: Text(
                drama.score,
                style: const TextStyle(
                  color: V3.rating,
                  fontSize: V3.fontCardSub,
                  fontWeight: FontWeight.w700,
                  height: V3.cardSubLineHeight,
                ),
              ),
            ),
          if (details && drama.vip)
            Positioned(
              left: rank == null ? 8 : null,
              right: rank == null ? null : 8,
              top: 8,
              child: const VipBadge(),
            ),
          if (rank case final rank?)
            Positioned(left: 0, top: 0, child: RankBadge(rank: rank)),
        ],
      ),
    );
  }
}

class RankBadge extends StatelessWidget {
  const RankBadge({super.key, required this.rank});
  final int rank;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final top = rank <= 3;
    return Container(
      constraints: const BoxConstraints(minWidth: 28),
      height: 26,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: !top
            ? V3.circleButton
            : theme.brightness == Brightness.dark
            ? V3.pillWhite
            : theme.colorScheme.primary,
        borderRadius: const BorderRadius.only(bottomRight: Radius.circular(10)),
      ),
      child: Text(
        '$rank',
        style: TextStyle(
          color: top && theme.brightness == Brightness.dark
              ? V3.onPillWhite
              : Colors.white,
          fontSize: top ? 15 : 13,
          fontWeight: FontWeight.w800,
          height: 1,
        ),
      ),
    );
  }
}

class CoverImage extends StatefulWidget {
  const CoverImage({
    super.key,
    required this.drama,
    required this.repository,
    required this.placeholder,
    this.retryable = true,
    this.decodeWidth,
    this.alignment = Alignment.center,
  });
  static const defaultDecodeWidth = 380;
  final Drama drama;
  final AppRepository repository;
  final Widget placeholder;
  final bool retryable;

  /// 显式解码宽；null 按显示宽分桶自适应（上限
  /// [defaultDecodeWidth]），见 [coverDecodeWidthFor]。
  final int? decodeWidth;

  /// 裁切焦点；竖版封面放进横版卡时上移，避免切掉人脸。
  final Alignment alignment;

  @override
  State<CoverImage> createState() => _CoverImageState();
}

class _CoverImageState extends State<CoverImage>
    with SingleTickerProviderStateMixin {
  CoverRequest? _request;
  Future<CoverAsset>? _asset;
  CoverAsset? _direct;
  AnimationController? _fadeController;
  CurvedAnimation? _fadeOpacity;
  final _opacityProxy = ProxyAnimation(kAlwaysCompleteAnimation);
  Duration _fadeDuration = Motion.medium;
  bool _asyncDecoding = false;
  bool _fadeComplete = false;
  int _revision = 0;
  bool _failed = false;
  bool _retryOnFailure = false;
  bool _retryQueued = false;
  bool _retrying = false;
  bool _cacheRecovered = false;
  CoverAsset? _failedAsset;

  /// 自适应解码桶（显式 decodeWidth 时不用）：只升不降，
  /// 窗口缩小时不换缓存键重解码闪占位；换剧时清零重选。
  int? _decodeBucket;

  int get _effectiveDecodeWidth =>
      widget.decodeWidth ?? _decodeBucket ?? CoverImage.defaultDecodeWidth;

  @override
  void initState() {
    super.initState();
    _revision = widget.repository.catalogUpdates.coverRevision(widget.drama.id);
    widget.repository.catalogUpdates.addDramaListener(
      widget.drama.id,
      _metadataChanged,
    );
    _load();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _fadeDuration = Motion.of(context, Motion.medium);
  }

  @override
  void didUpdateWidget(covariant CoverImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.repository != widget.repository ||
        oldWidget.drama.id != widget.drama.id) {
      oldWidget.repository.catalogUpdates.removeDramaListener(
        oldWidget.drama.id,
        _metadataChanged,
      );
      widget.repository.catalogUpdates.addDramaListener(
        widget.drama.id,
        _metadataChanged,
      );
    }
    if (oldWidget.repository != widget.repository ||
        oldWidget.drama.source != widget.drama.source ||
        oldWidget.drama.id != widget.drama.id ||
        oldWidget.drama.cover != widget.drama.cover) {
      _failed = _retryOnFailure = _cacheRecovered = false;
      _failedAsset = null;
      _decodeBucket = null;
      _revision = widget.repository.catalogUpdates.coverRevision(
        widget.drama.id,
      );
      _load();
    }
  }

  void _resetFade() {
    _opacityProxy.parent = kAlwaysCompleteAnimation;
    _fadeOpacity?.dispose();
    _fadeOpacity = null;
    _fadeController?.dispose();
    _fadeController = null;
    _asyncDecoding = false;
    _fadeComplete = false;
  }

  void _startFade() {
    if (_fadeComplete || _fadeController != null) return;
    if (_fadeDuration == Duration.zero) {
      _fadeComplete = true;
      return;
    }
    final controller = _fadeController = AnimationController(
      vsync: this,
      duration: _fadeDuration,
    );
    final opacity = _fadeOpacity = CurvedAnimation(
      parent: controller,
      curve: Motion.standard,
    );
    _opacityProxy.parent = opacity;
    controller.addStatusListener((status) {
      if (status != AnimationStatus.completed) return;
      _opacityProxy.parent = kAlwaysCompleteAnimation;
      _fadeOpacity?.dispose();
      _fadeOpacity = null;
      _fadeController?.dispose();
      _fadeController = null;
      if (mounted) setState(() => _fadeComplete = true);
    });
    controller.forward();
  }

  @override
  void dispose() {
    _request?.cancel();
    _resetFade();
    widget.repository.catalogUpdates.removeDramaListener(
      widget.drama.id,
      _metadataChanged,
    );
    super.dispose();
  }

  void _load({bool allowCached = true, bool force = false}) {
    _request?.cancel();
    _request = null;
    _resetFade();
    if (allowCached) {
      final cached = widget.repository.cachedCover(widget.drama);
      if (cached != null) {
        _direct = cached;
        _asset = null;
        return;
      }
      _direct = null;
      _asset = CoverLoader.cached(widget.repository, widget.drama);
      if (_asset != null) return;
    } else {
      _direct = null;
    }
    final request = _request = CoverLoader.request(
      widget.repository,
      widget.drama,
      force: force,
    );
    _asset = request.asset;
  }

  void _metadataChanged() {
    final revision = widget.repository.catalogUpdates.coverRevision(
      widget.drama.id,
    );
    if (revision == _revision) return;
    _revision = revision;
    _retryOnFailure = true;
    if (_failed) _queueRetry();
  }

  void _queueRetry() {
    if (_retryQueued || !_retryOnFailure) return;
    _retryQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _retryQueued = false;
      if (!mounted || !_retryOnFailure) return;
      _retryOnFailure = false;
      _retry(_failedAsset);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _retry(CoverAsset? asset) async {
    // 重入守卫：evict await 期间连点/元数据重试排队撞车，
    // 只发一轮；守卫在新请求发出后释放，失败后可再点。
    if (_retrying) return;
    _retrying = true;
    try {
      if (asset?.path case final filePath?) {
        await ResizeImage.resizeIfNeeded(
          _effectiveDecodeWidth,
          null,
          FileImage(File(filePath)),
        ).evict();
      } else if (asset?.bytes case final bytes?) {
        await ResizeImage.resizeIfNeeded(
          _effectiveDecodeWidth,
          null,
          MemoryImage(bytes),
        ).evict();
      }
    } catch (_) {
      // evict 失败（缓存已清/解码器异常）不挡重试：
      // 旧图大不了继续占缓存，新请求照常发。
    }
    if (!mounted) {
      _retrying = false;
      return;
    }
    _request?.cancel();
    // 重试走 CoverLoader 限流 + force 透传，不再直连仓储
    // 绕开并发上限；请求句柄存回 _request，dispose 可取消。
    final request = CoverLoader.request(
      widget.repository,
      widget.repository.catalogUpdates.current(widget.drama),
      force: true,
    );
    setState(() {
      _request = request;
      _direct = null;
      _resetFade();
      _failed = _retryOnFailure = false;
      _failedAsset = null;
      _asset = request.asset;
    });
    _retrying = false;
  }

  Widget _failure(CoverAsset? asset) {
    if (_direct != null && !_cacheRecovered) {
      _cacheRecovered = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        widget.repository.forgetCover(widget.drama);
        setState(() => _load(allowCached: false, force: true));
      });
      return widget.placeholder;
    }
    _failed = true;
    _failedAsset = asset;
    if (_retryOnFailure) _queueRetry();
    if (!widget.retryable) return widget.placeholder;
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.placeholder,
        Center(
          child: IconButton(
            tooltip: tr('重试海报'),
            onPressed: () => _retry(asset),
            icon: Icon(
              Icons.refresh_rounded,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }

  Widget _frameBuilder(
    BuildContext context,
    Widget child,
    int? frame,
    bool wasSynchronouslyLoaded,
  ) {
    if (wasSynchronouslyLoaded || _fadeComplete) return child;
    if (frame == null) {
      _asyncDecoding = true;
      return widget.placeholder;
    }
    if (!_asyncDecoding) return child;
    if (_fadeController == null) {
      _startFade();
      if (_fadeComplete) return child;
    }
    return Stack(fit: StackFit.expand, children: [widget.placeholder, child]);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.decodeWidth != null) return _content();
    // 自适应分桶要知道实际显示宽：LayoutBuilder 拿到
    // 约束后选桶（只升不降，见 _decodeBucket）。无界宽
    // （极少数内在尺寸场景）保持历史默认 380 不猜。
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        if (width.isFinite && width > 0) {
          final bucket = coverDecodeWidthFor(width, dpr);
          if (_decodeBucket == null || bucket > _decodeBucket!) {
            _decodeBucket = bucket;
          }
        }
        return _content();
      },
    );
  }

  Widget _content() {
    if (_direct case final direct?) return _image(direct);
    return FutureBuilder<CoverAsset>(
      future: _asset,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return widget.placeholder;
        }
        if (snapshot.hasError || !snapshot.hasData) return _failure(null);
        return _image(snapshot.data!);
      },
    );
  }

  Widget _image(CoverAsset asset) {
    final opacity = _fadeComplete ? null : _opacityProxy;
    if (asset.bytes case final bytes?) {
      return Image.memory(
        bytes,
        fit: BoxFit.cover,
        alignment: widget.alignment,
        cacheWidth: _effectiveDecodeWidth,
        opacity: opacity,
        excludeFromSemantics: true,
        frameBuilder: _frameBuilder,
        errorBuilder: (_, _, _) => _failure(asset),
      );
    }
    return Image.file(
      File(asset.path!),
      fit: BoxFit.cover,
      alignment: widget.alignment,
      cacheWidth: _effectiveDecodeWidth,
      opacity: opacity,
      excludeFromSemantics: true,
      frameBuilder: _frameBuilder,
      errorBuilder: (_, _, _) => _failure(asset),
    );
  }
}
