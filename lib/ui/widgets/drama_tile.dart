import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../downloads/download_actions.dart';
import '../theme/motion.dart';
import 'cover_image.dart';
import '../v3/v3_tokens.dart';
import 'focus_ring.dart';
import 'follow_button.dart';
import 'group_card.dart';
import 'label_fit.dart';
import 'motion/motion_widgets.dart';
import 'translated_text.dart';

const _coverRadius = V3.radiusPoster;

/// PC 右键菜单一项（播放/详情/追剧/下载等）：调用方只传
/// 本页真实可达的动作，无能力（如无下载权限）就不传、
/// 不摆假入口。仅 pcTvLayout 右键弹出；旧 PC/手机/真 TV
/// 右键/长按仍走原 onMore 路径，零回归。
class DramaContextAction {
  const DramaContextAction(this.label, this.icon, this.onPressed);
  final String label;
  final IconData icon;
  final VoidCallback onPressed;
}

/// 在指针位置弹 PC 卡片右键菜单；选中执行对应真实动作，
/// 点外部/Esc 关闭不执行。菜单项可键盘上下+回车（showMenu）。
Future<void> showDramaContextMenu(
  BuildContext context,
  Offset position,
  List<DramaContextAction> actions,
) async {
  if (actions.isEmpty) return;
  final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
  final picked = await showMenu<int>(
    context: context,
    position: RelativeRect.fromRect(
      position & const Size(1, 1),
      Offset.zero & overlay.size,
    ),
    items: [
      for (var i = 0; i < actions.length; i++)
        PopupMenuItem<int>(
          value: i,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(actions[i].icon, size: 19),
              const SizedBox(width: 10),
              Text(actions[i].label),
            ],
          ),
        ),
    ],
  );
  if (picked != null && context.mounted) actions[picked].onPressed();
}

/// 组装 PC 卡片右键菜单动作：详情/播放由调用方传本页
/// 真实入口（null 不摆），追剧走 quickFollow 同一路径，
/// 下载仅 store.canDownload 且站源支持下载时摆
/// （下载全部剧集直建任务，同发现页卡片菜单口径）。
List<DramaContextAction> dramaContextActions(
  BuildContext context,
  LocalStore store,
  Drama drama, {
  VoidCallback? onDetail,
  VoidCallback? onPlay,
  bool follow = true,
}) {
  final followed = store.isFavorite(drama.id);
  final canDownload =
      store.canDownload && AppScope.of(context).repository.supportsDownloads;
  return [
    if (onPlay != null)
      DramaContextAction(tr('立即播放'), Icons.play_arrow_rounded, onPlay),
    if (onDetail != null)
      DramaContextAction(tr('查看详情'), Icons.info_outline_rounded, onDetail),
    if (follow)
      DramaContextAction(
        followed ? tr('取消追剧') : tr('加入追剧'),
        followed ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
        () => quickFollow(context, store, drama),
      ),
    if (canDownload)
      DramaContextAction(tr('下载全部剧集'), Icons.download_rounded, () async {
        final messenger = ScaffoldMessenger.of(context);
        messenger
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(content: Text(tr('正在加入下载《{0}》…', [drama.title]))),
          );
        final outcome = await downloadWholeDramas(
          AppScope.of(context).repository,
          store,
          [drama],
        );
        if (!context.mounted) return;
        messenger
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(content: Text(wholeDramaDownloadMessage(outcome))),
          );
      }),
  ];
}

class _PosterButton extends StatefulWidget {
  const _PosterButton({
    required this.cover,
    required this.caption,
    required this.label,
    required this.onTap,
    this.onMore,
    this.focusNode,
    this.autofocus = false,
    this.checked,
    this.followed,
    this.onFollow,
    this.contextActions = const [],
  });
  final Widget cover;
  final List<Widget> caption;
  final String label;
  final VoidCallback onTap;
  final VoidCallback? onMore;
  final FocusNode? focusNode;
  final bool autofocus;
  final bool? checked;

  /// 快速追剧 opt-in：null 不显示胶囊；非 null 且 [onFollow]
  /// 非空时仅 pad/television 渲染，手机/PC 不动。
  final bool? followed;
  final VoidCallback? onFollow;
  final List<DramaContextAction> contextActions;

  @override
  State<_PosterButton> createState() => _PosterButtonState();
}

class _PosterButtonState extends State<_PosterButton> {
  bool _focused = false;
  bool _followFocused = false;

  /// 卡焦点节点：外部传入（栅格）优先，否则自带——追剧钮
  /// 上/左回卡必须有确定落点，不能靠几何遍历猜。
  final _ownCardFocus = FocusNode(debugLabel: 'poster-card');

  /// 追剧钮节点常驻：胶囊只切透明度不卸载，切换追剧/重建
  /// 都不丢焦。skipTraversal 防几何遍历落到未显形的钮上，
  /// 六键路径靠卡下键显式落焦，不受影响。
  final _followFocus = FocusNode(
    debugLabel: 'poster-follow',
    skipTraversal: true,
  );

  FocusNode get _cardNode => widget.focusNode ?? _ownCardFocus;

  bool get _followEnabled => widget.followed != null && widget.onFollow != null;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_highlightChanged);
  }

  @override
  void didUpdateWidget(covariant _PosterButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    // opt-in 被撤掉（followed/onFollow 变空）时胶囊卸载：
    // 焦点正停在钮上就下一帧还回卡，不悬空到 scope。
    final wasEnabled = oldWidget.followed != null && oldWidget.onFollow != null;
    if (wasEnabled && !_followEnabled && _followFocus.hasFocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && focusNodeAttached(_cardNode)) {
          _cardNode.requestFocus();
        }
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    }
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_highlightChanged);
    _ownCardFocus.dispose();
    _followFocus.dispose();
    super.dispose();
  }

  /// 六键段表（仅 pad/television 且 opt-in 时生效）：
  /// 卡下键进追剧钮；钮上/左回卡；钮下/右不接、冒泡给
  /// 栅格显式链（同列下一行 / 下一格）或页面几何遍历。
  /// 卡 OK 进详情、长按/菜单键快速追剧的原路径不动。
  KeyEventResult _onKey(KeyEvent event, bool showFollow) {
    if (event is KeyUpEvent || !showFollow) return KeyEventResult.ignored;
    final key = event.logicalKey;
    // 连按时 primaryFocus 可能还没落稳，意图目标优先认
    // （同 focus_ring intendedFocusNode 口径）。
    final intended = intendedFocusNode();
    final followActive =
        _followFocus.hasPrimaryFocus || intended == _followFocus;
    if (followActive) {
      if (key == LogicalKeyboardKey.arrowUp ||
          key == LogicalKeyboardKey.arrowLeft) {
        focusSync(_cardNode);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    final cardActive =
        _cardNode.hasPrimaryFocus ||
        (intended == _cardNode && intended != _followFocus);
    if (cardActive && key == LogicalKeyboardKey.arrowDown) {
      focusSync(_followFocus);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  bool _syncScheduled = false;

  /// 上次画出的白边可见态（308 流畅度）：全局焦点广播
  /// 到每张已挂载海报卡，仍聚焦但可见态没变时整卡
  /// 重建产物不变，跳过；highlightMode 翻转让可见态
  /// 变了仍重建，白边显形不丢。
  bool _visibleShown = false;

  /// 自愈：子树重挂（入场动画撤包装等）后 _focused 归零但
  /// 焦点节点仍持焦，onFocusChange 不补发——按节点真实
  /// 焦点校正（同 FocusRing 口径），白边不丢。
  void _highlightChanged() {
    if (!mounted) return;
    final focused = _cardNode.hasFocus;
    if (focused != _focused ||
        focusVisible(focused || _followFocused) != _visibleShown) {
      setState(() => _focused = focused);
    }
  }

  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    // 版式认 tvLayout（PC A 方案同 TV 字号/渐变/胶囊）；
    // 输入双模：hover 提亮显胶囊不抢焦点，方向键段表照走。
    final television = AppScope.tvLayoutOf(context);
    final form = AppScope.formFactorOf(context);
    final pcTv = AppScope.pcTvLayoutOf(context);
    final remote =
        form == FormFactor.pad || form == FormFactor.television || pcTv;
    final showFollow = remote && _followEnabled;
    // 钮聚焦时卡高亮保持：InkWell 的 onFocusChange 认后代
    // 焦点（_focused 不掉），再并上钮自身状态双保险。
    if (_cardNode.hasFocus != _focused && !_syncScheduled) {
      _syncScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _syncScheduled = false;
        _highlightChanged();
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    }
    final visible = focusVisible(_focused || _followFocused);
    _visibleShown = visible;
    // 胶囊常驻挂载、只切透明度：卡/钮任一聚焦才显形，
    // 卸载重挂会销毁钮节点丢焦（同 FocusRing 常驻口径）。
    final capsuleVisible = showFollow && (visible || (pcTv && _hovered));
    final layer = _pressed ? 0.12 : (_hovered ? 0.08 : 0.0);
    // Stack 常驻：hover/pressed 条件插入会让封面换父重挂闪烁。
    Widget poster = Stack(
      fit: StackFit.expand,
      children: [
        widget.cover,
        IgnorePointer(
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(_coverRadius),
              color: Theme.of(
                context,
              ).colorScheme.onSurface.withValues(alpha: layer),
            ),
          ),
        ),
        if (showFollow)
          Positioned(
            left: 0,
            right: 0,
            bottom: 8,
            child: Center(
              child: AnimatedOpacity(
                opacity: capsuleVisible ? 1 : 0,
                duration: const Duration(milliseconds: 120),
                child: IgnorePointer(
                  ignoring: !capsuleVisible,
                  child: ExcludeSemantics(
                    excluding: !capsuleVisible,
                    child: Focus(
                      canRequestFocus: false,
                      skipTraversal: true,
                      onFocusChange: (focused) {
                        if (_followFocused != focused) {
                          setState(() => _followFocused = focused);
                        }
                      },
                      child: FollowCapsuleButton(
                        followed: widget.followed!,
                        onPressed: widget.onFollow!,
                        focusNode: _followFocus,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
    // 包装层常驻（同 FocusRing）：条件插入会让子树换父重挂，
    // pad/模拟器聚焦即销毁焦点节点、方向键卡死。
    poster = FocusOutline(
      visible: visible,
      radius: _coverRadius,
      child: poster,
    );
    final hasContextMenu = pcTv && widget.contextActions.isNotEmpty;
    Widget button = InkWell(
      focusNode: _cardNode,
      autofocus: widget.autofocus,
      onTap: widget.onTap,
      onLongPress: widget.onMore,
      onSecondaryTap: hasContextMenu ? null : widget.onMore,
      onFocusChange: (focused) {
        if (_focused != focused) setState(() => _focused = focused);
      },
      onHover: (hovered) {
        if (_hovered != hovered) setState(() => _hovered = hovered);
      },
      onHighlightChanged: (pressed) {
        if (_pressed != pressed) setState(() => _pressed = pressed);
      },
      overlayColor: const WidgetStatePropertyAll(Colors.transparent),
      splashFactory: NoSplash.splashFactory,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AspectRatio(aspectRatio: 2 / 3, child: poster),
          ...widget.caption,
        ],
      ),
    );
    if (hasContextMenu) {
      button = GestureDetector(
        behavior: HitTestBehavior.deferToChild,
        onSecondaryTapDown: (details) => showDramaContextMenu(
          context,
          details.globalPosition,
          widget.contextActions,
        ),
        child: button,
      );
    }
    // 六键拦截层常驻：条件插入包装层会让子树换父重挂丢焦；
    // 非遥控/opt-in 关闭时 handler 直接 ignored，行为不变。
    Widget content = Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => _onKey(event, showFollow),
      child: AnimatedScale(
        scale: visible ? 1.08 : 1,
        duration: const Duration(milliseconds: 120),
        child: button,
      ),
    );
    if (television || desktopPlatform || remote) {
      content = CallbackShortcuts(
        bindings: {
          if (widget.onMore != null)
            const SingleActivator(LogicalKeyboardKey.contextMenu):
                widget.onMore!,
        },
        child: content,
      );
    }
    return Semantics(
      label: widget.label,
      checked: widget.checked,
      child: content,
    );
  }
}

Widget _line(BuildContext context, String text, TextStyle style, int lines) =>
    Padding(
      padding: EdgeInsets.zero,
      child: SizedBox(
        height:
            MediaQuery.textScalerOf(context).scale(style.fontSize!) *
            style.height! *
            lines,
        child: Text(
          text,
          maxLines: lines,
          overflow: TextOverflow.ellipsis,
          style: style,
        ),
      ),
    );

class DramaTile extends StatelessWidget {
  const DramaTile({
    super.key,
    required this.drama,
    required this.onTap,
    this.subtitle,
    this.rank,
    this.onMore,
    this.focusNode,
    this.autofocus = false,
    this.showScore = false,
    this.exploreBlur = false,
    this.watched = false,
    this.followed,
    this.onFollow,
    this.contextActions = const [],
  });
  final Drama drama;
  final VoidCallback onTap;
  final bool showScore;
  final bool exploreBlur;
  final bool watched;
  final String? subtitle;
  final int? rank;
  final VoidCallback? onMore;
  final FocusNode? focusNode;
  final bool autofocus;

  /// 快速追剧 opt-in：null 不显示；非 null 且 [onFollow]
  /// 非空时 pad/television 卡下键进追剧胶囊，OK 切换。
  final bool? followed;
  final VoidCallback? onFollow;

  /// PC（pcTvLayout）右键菜单动作；空则右键走原 onMore。
  final List<DramaContextAction> contextActions;

  static TextStyle titleStyle(BuildContext context, {bool watched = false}) =>
      TextStyle(
        // 以首页海报卡为准：手机/PC 15，TV 网格保持 15（横版卡 18 不套网格）。
        fontSize: V3.fontCardTitle,
        fontWeight: watched ? FontWeight.w400 : FontWeight.w600,
        height: V3.cardTitleLineHeight,
        color: watched
            ? (glassDarkOf(context)
                  ? V3.textTertiary
                  : Theme.of(context).colorScheme.onSurfaceVariant)
            : (glassDarkOf(context) ? V3.textPrimary : null),
      );

  static TextStyle subtitleStyle(BuildContext context) => TextStyle(
    fontSize: AppScope.tvLayoutOf(context) ? V3.fontCardSubTv : V3.fontCardSub,
    height: V3.cardSubLineHeight,
    color: glassDarkOf(context)
        ? V3.textTertiary
        : Theme.of(context).colorScheme.onSurfaceVariant,
  );

  static double extentFor(BuildContext context, double width) =>
      extentForMetrics(
        width,
        textScaler: MediaQuery.textScalerOf(context),
        television: AppScope.tvLayoutOf(context),
      );

  static double extentForMetrics(
    double width, {
    required TextScaler textScaler,
    required bool television,
  }) {
    final title =
        textScaler.scale(V3.fontCardTitle) * V3.cardTitleLineHeight * 2;
    final subtitle =
        textScaler.scale(television ? V3.fontCardSubTv : V3.fontCardSub) *
        V3.cardSubLineHeight;
    return (width * 1.5 +
            V3.coverCaptionGap +
            title +
            V3.cardTitleSubGap +
            subtitle)
        .ceilToDouble();
  }

  @override
  Widget build(BuildContext context) => _PosterButton(
    cover: DramaCover(
      drama: drama,
      radius: _coverRadius,
      rank: rank,
      showScore: showScore,
      exploreBlur: exploreBlur,
    ),
    label: [
      if (rank != null) tr('第{0}名', [rank]),
      drama.title,
      if (watched) tr('已看过'),
      if (followed == true) tr('已追剧'),
      if (drama.episodeLabel.isNotEmpty) drama.episodeLabel,
      if (drama.vip) 'VIP',
      if (showScore && drama.score.isNotEmpty) tr('评分{0}', [drama.score]),
    ].join(tr('，')),
    onTap: onTap,
    onMore: onMore,
    focusNode: focusNode,
    autofocus: autofocus,
    followed: followed,
    onFollow: onFollow,
    contextActions: contextActions,
    caption: [
      const SizedBox(height: V3.coverCaptionGap),
      if (subtitle case final subtitle?) ...[
        _line(context, drama.title, titleStyle(context, watched: watched), 2),
        const SizedBox(height: V3.cardTitleSubGap),
        _line(context, subtitle, subtitleStyle(context), 1),
      ] else
        TranslatedText(
          drama.title,
          builder: (translation) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _line(
                context,
                drama.title,
                titleStyle(context, watched: watched),
                1,
              ),
              const SizedBox(height: V3.cardTitleSubGap),
              _line(context, translation, subtitleStyle(context), 2),
            ],
          ),
          placeholder: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _line(
                context,
                drama.title,
                titleStyle(context, watched: watched),
                2,
              ),
              const SizedBox(height: V3.cardTitleSubGap),
              _line(context, drama.category, subtitleStyle(context), 1),
            ],
          ),
        ),
    ],
  );
}

class ProgressPoster extends StatelessWidget {
  const ProgressPoster({
    super.key,
    required this.drama,
    required this.progress,
    required this.caption,
    this.longCaption,
    required this.onTap,
    this.tag,
    this.onMore,
    this.focusNode,
    this.width,
    this.selected,
    this.badge,
    this.cornerBadge,
    this.contextActions = const [],
  });
  final Drama drama;
  final double? progress;
  final String caption;
  final String? longCaption;
  final String? tag;
  final String? badge;
  final (String, String)? cornerBadge;
  final VoidCallback onTap;
  final VoidCallback? onMore;
  final FocusNode? focusNode;
  final double? width;
  final bool? selected;
  final List<DramaContextAction> contextActions;

  static double extentFor(BuildContext context, double width) =>
      extentForMetrics(
        width,
        textScaler: MediaQuery.textScalerOf(context),
        television: AppScope.tvLayoutOf(context),
      );

  static double extentForMetrics(
    double width, {
    required TextScaler textScaler,
    required bool television,
  }) {
    final title = textScaler.scale(V3.fontCardTitle) * V3.cardTitleLineHeight;
    final caption =
        textScaler.scale(television ? V3.fontCardSubTv : V3.fontCardSub) *
        V3.cardSubLineHeight;
    return (width * 1.5 +
            V3.coverCaptionGap +
            title +
            V3.cardTitleSubGap +
            caption)
        .ceilToDouble();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final television = AppScope.tvLayoutOf(context);
    final captionStyle = TextStyle(
      fontSize: television ? V3.fontCardSubTv : V3.fontCardSub,
      height: V3.cardSubLineHeight,
      color: colors.onSurfaceVariant,
    );
    final button = _PosterButton(
      cover: Stack(
        fit: StackFit.expand,
        children: [
          DramaCover(drama: drama, radius: _coverRadius, details: false),
          if (tag case final tag?)
            Positioned(
              left: 8,
              top: 8,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: V3.circleButton,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  tag,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    height: 1.3,
                  ),
                ),
              ),
            ),
          if (badge case final badge? when selected == null)
            Positioned(
              right: 8,
              top: 8,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: V3.pillWhite,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  badge,
                  style: TextStyle(
                    color: V3.onPillWhite,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    height: 1.3,
                  ),
                ),
              ),
            ),
          if (television)
            const IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.all(Radius.circular(_coverRadius)),
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    stops: [.55, 1],
                    colors: [Colors.transparent, Color(0xB3000000)],
                  ),
                ),
              ),
            ),
          // 角标左右锚定 + Align 靠右，不依赖外部传入宽度（上游 09683df
          // 把 width 改为可选后，旧的 ConstrainedBox(width-16) 不再成立）。
          if (cornerBadge case (final line1, final line2))
            Positioned(
              left: television ? 8 : 6,
              right: television ? 8 : 6,
              bottom: progress != null ? (television ? 16 : 8) : 6,
              child: Align(
                alignment: Alignment.bottomRight,
                child: IgnorePointer(
                  child: Container(
                    key: const ValueKey('poster-corner-badge'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: V3.circleButton,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          line1,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: television ? 11.5 : 10.5,
                            fontWeight: FontWeight.w600,
                            height: 1.25,
                          ),
                        ),
                        Text(
                          line2,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.85),
                            fontSize: television ? 10.5 : 9.5,
                            fontWeight: FontWeight.w500,
                            height: 1.25,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (progress case final progress?)
            Positioned(
              left: television ? 8 : _coverRadius,
              right: television ? 8 : _coverRadius,
              bottom: television ? 8 : 0,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(television ? 2 : 1.5),
                child: LinearProgressIndicator(
                  value: progress.clamp(0.0, 1.0),
                  minHeight: television ? 4 : 3,
                  color: V3.pillWhite,
                  backgroundColor: Colors.white.withValues(alpha: 0.3),
                  borderRadius: BorderRadius.zero,
                  stopIndicatorColor: Colors.transparent,
                ),
              ),
            ),
          if (selected case final selected?) ...[
            IgnorePointer(
              child: AnimatedOpacity(
                opacity: selected ? 1 : 0,
                duration: Motion.of(context, Motion.short),
                curve: Motion.standard,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(_coverRadius),
                    border: Border.all(color: Colors.white, width: 2),
                  ),
                ),
              ),
            ),
            Positioned(
              right: 8,
              top: 8,
              child: AnimatedContainer(
                duration: Motion.of(context, Motion.short),
                curve: Motion.standard,
                width: 26,
                height: 26,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: selected ? V3.pillWhite : V3.circleButton,
                  border: selected
                      ? null
                      : Border.all(color: Colors.white, width: 2),
                ),
                child: ToggleIconSwitcher(
                  child: selected
                      ? Icon(
                          Icons.check_rounded,
                          key: const ValueKey(true),
                          size: 18,
                          color: V3.onPillWhite,
                        )
                      : const SizedBox.shrink(key: ValueKey(false)),
                ),
              ),
            ),
          ],
        ],
      ),
      label: [
        drama.title,
        ?tag,
        ?badge,
        if (cornerBadge case (final line1, final line2)) ...[line1, line2],
        longCaption ?? caption,
      ].join(tr('，')),
      checked: selected,
      onTap: onTap,
      onMore: onMore,
      focusNode: focusNode,
      contextActions: contextActions,
      caption: [
        const SizedBox(height: V3.coverCaptionGap),
        _line(
          context,
          drama.title,
          TextStyle(
            fontSize: V3.fontCardTitle,
            fontWeight: FontWeight.w600,
            height: V3.cardTitleLineHeight,
          ),
          1,
        ),
        const SizedBox(height: V3.cardTitleSubGap),
        if (longCaption case final long?)
          _AdaptiveLine(short: caption, long: long, style: captionStyle)
        else
          _line(context, caption, captionStyle, 1),
      ],
    );
    return switch (width) {
      final width? => SizedBox(width: width, child: button),
      null => button,
    };
  }
}

class _AdaptiveLine extends StatelessWidget {
  const _AdaptiveLine({
    required this.short,
    required this.long,
    required this.style,
  });
  final String short;
  final String long;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final shortChild = _line(context, short, style, 1);
    final longChild = _line(context, long, style, 1);
    return LayoutBuilder(
      builder: (context, constraints) =>
          labelFits(context, long, constraints.maxWidth)
          ? longChild
          : shortChild,
    );
  }
}
