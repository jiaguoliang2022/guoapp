import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../shell/app_shell.dart';
import '../widgets/cover_backdrop.dart';
import '../widgets/cover_image.dart';
import '../theme/motion.dart';
import '../widgets/drama_grid.dart';
import '../widgets/focus_ring.dart';
import '../widgets/pill_button.dart';
import '../widgets/translated_text.dart';

const _shade = Color(0xFF161214);

typedef _HeroMetrics = ({
  double design,
  double height,
  double radius,
  EdgeInsets padding,
  Size cover,
  double coverRadius,
  double gap,
  double? width,
  double title,
  double meta,
  double button,
  bool detail,
});

_HeroMetrics _scale(_HeroMetrics base, double k) => (
  design: base.design,
  height: base.height * k,
  radius: base.radius * k,
  padding: base.padding * k,
  cover: base.cover * k,
  coverRadius: base.coverRadius * k,
  gap: base.gap * k,
  width: switch (base.width) {
    final width? => width * k,
    null => null,
  },
  title: base.title * k,
  meta: base.meta * k,
  button: base.button * k,
  detail: base.detail,
);

class ExploreHero extends StatelessWidget {
  const ExploreHero({
    super.key,
    required this.drama,
    required this.kicker,
    required this.meta,
    required this.action,
    required this.onPlay,
    required this.onDetail,
    this.progress,
  });
  final Drama drama;
  final String kicker;
  final String meta;
  final String action;
  final VoidCallback onPlay;
  final VoidCallback onDetail;
  final double? progress;

  _HeroMetrics _metrics(BuildContext context) =>
      switch (AppScope.formFactorOf(context)) {
        FormFactor.phone => (
          design: 358,
          height: 196,
          radius: 20,
          padding: const EdgeInsets.all(16),
          cover: const Size(109, 164),
          coverRadius: 12,
          gap: 16,
          width: null,
          title: 20,
          meta: 13,
          button: 40,
          detail: false,
        ),
        FormFactor.window => (
          design: 1312,
          height: 232,
          radius: 24,
          padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 20),
          cover: const Size(128, 192),
          coverRadius: 14,
          gap: 24,
          width: 520,
          title: 28,
          meta: 14,
          button: 40,
          detail: true,
        ),
        FormFactor.pad => (
          design: 914,
          height: 224,
          radius: 24,
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
          cover: const Size(123, 184),
          coverRadius: 14,
          gap: 24,
          width: 440,
          title: 26,
          meta: 14,
          button: 44,
          detail: true,
        ),
        FormFactor.television => (
          design: 844,
          height: 196,
          radius: 20,
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
          cover: const Size(107, 160),
          coverRadius: 12,
          gap: 22,
          width: 420,
          title: 26,
          meta: 14,
          button: 40,
          detail: true,
        ),
      };

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final base = _metrics(context);
      final k = math.max(
        1.0,
        dramaTileWidth(context, constraints.maxWidth) /
            dramaTileWidth(context, base.design),
      );
      return _hero(context, _scale(base, k), k);
    },
  );

  Widget _title(
    String title,
    _HeroMetrics metrics,
    int lines, {
    double? size,
  }) => Text(
    title,
    maxLines: lines,
    overflow: TextOverflow.ellipsis,
    style: TextStyle(
      fontSize: size ?? metrics.title,
      fontWeight: FontWeight.w800,
      height: 1.3,
      color: Colors.white,
    ),
  );

  /// 手机端全幅影像页：剧照铺满，标题压在图片下方三分之一，页脚渐隐到页面底色。
  /// 背景与文案各自淡入淡出，底部按钮固定，轮播换图时不跟着闪。
  Widget _phoneHero(BuildContext context, double k) {
    final surface = Theme.of(context).colorScheme.surface;
    final muted = Colors.white.withValues(alpha: 0.62);
    final mq = MediaQuery.of(context);
    // 高度收敛到屏高约 55%（封顶 480），不再占满第一屏；
    // 解码宽度按物理屏宽走高清，零模糊全幅展示不能用背景的 96px 低清图。
    final height = (mq.size.height * 0.55).clamp(340.0, 480.0);
    final decodeWidth = (mq.size.width * mq.devicePixelRatio).round().clamp(
      720,
      1440,
    );
    final fade = Motion.of(context, Duration(milliseconds: 700));
    return Semantics(
      container: true,
      label: kicker,
      child: SizedBox(
        height: height,
        child: Stack(
          fit: StackFit.expand,
          children: [
            AnimatedSwitcher(
              duration: fade,
              switchInCurve: Curves.easeOut,
              switchOutCurve: Curves.easeIn,
              layoutBuilder: (current, previous) => Stack(
                fit: StackFit.expand,
                children: [...previous, ?current],
              ),
              child: KeyedSubtree(
                key: ValueKey(('hero-bg', drama.id)),
                child: CoverBackdrop(
                  drama: drama,
                  sigma: 0,
                  opacity: 1,
                  decodeWidth: decodeWidth,
                  // 竖版封面裁进横幅时焦点上移，保住人脸。
                  alignment: const Alignment(0, -0.45),
                  overlay: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    stops: const [0, 0.32, 0.58, 0.84, 1],
                    colors: [
                      Colors.black.withValues(alpha: 0.08),
                      Colors.black.withValues(alpha: 0.14),
                      Colors.black.withValues(alpha: 0.42),
                      Colors.black.withValues(alpha: 0.70),
                      surface,
                    ],
                  ),
                ),
              ),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(20 * k, 0, 20 * k, 24 * k),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.end,
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 9 * k,
                children: [
                  AnimatedSwitcher(
                    duration: Motion.of(context, Motion.medium),
                    switchInCurve: Motion.enter,
                    switchOutCurve: Curves.easeIn,
                    layoutBuilder: (current, previous) => Stack(
                      alignment: Alignment.bottomLeft,
                      children: [...previous, ?current],
                    ),
                    child: KeyedSubtree(
                      key: ValueKey(('hero-info', drama.id)),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 4 * k,
                        children: [
                          Text(
                            kicker,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13 * k,
                              fontWeight: FontWeight.w500,
                              letterSpacing: 0.8,
                              height: 1.2,
                              color: muted,
                            ),
                          ),
                          TranslatedText(
                            drama.title,
                            builder: (translation) => Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              spacing: 4 * k,
                              children: [
                                Text(
                                  drama.title,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 27 * k,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: -0.6,
                                    height: 1.16,
                                    color: Colors.white,
                                  ),
                                ),
                                Text(
                                  translation,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13 * k,
                                    fontWeight: FontWeight.w500,
                                    height: 1.3,
                                    color: muted,
                                  ),
                                ),
                              ],
                            ),
                            placeholder: Text(
                              drama.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 27 * k,
                                fontWeight: FontWeight.w700,
                                letterSpacing: -0.6,
                                height: 1.16,
                                color: Colors.white,
                              ),
                            ),
                          ),
                          Text(
                            meta,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14 * k,
                              fontWeight: FontWeight.w500,
                              height: 1.3,
                              color: muted,
                            ),
                          ),
                          if (progress case final progress?)
                            Padding(
                              padding: EdgeInsets.only(top: 2 * k),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(2),
                                child: LinearProgressIndicator(
                                  value: progress.clamp(0.0, 1.0),
                                  minHeight: 3,
                                  color: Colors.white,
                                  backgroundColor: Colors.white.withValues(
                                    alpha: 0.22,
                                  ),
                                  stopIndicatorColor: Colors.transparent,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  SizedBox(height: 6 * k),
                  Row(
                    spacing: 10 * k,
                    children: [
                      PillButton(
                        label: action,
                        icon: Icons.play_arrow_rounded,
                        onPressed: onPlay,
                      ),
                      PillButton(
                        label: tr('详情'),
                        style: PillStyle.secondary,
                        onPressed: onDetail,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _hero(BuildContext context, _HeroMetrics metrics, double k) {
    if (AppScope.formFactorOf(context) == FormFactor.phone) {
      return _phoneHero(context, k);
    }
    final colors = Theme.of(context).colorScheme;
    final television = AppScope.of(context).television;
    final muted = Colors.white.withValues(alpha: 0.78);
    final buttonSize = Size(0, metrics.button);
    final info = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 6 * k,
      children: [
        Text(
          kicker,
          style: TextStyle(
            fontSize: metrics.meta - 1,
            fontWeight: FontWeight.w500,
            height: 1.3,
            color: muted,
          ),
        ),
        TranslatedText(
          drama.title,
          builder: (translation) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: (television ? 1 : 2) * k,
            children: [
              _title(drama.title, metrics, 1, size: television ? 22 * k : null),
              Text(
                translation,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: metrics.meta,
                  fontWeight: FontWeight.w600,
                  height: television ? 1.2 : 1.3,
                  color: muted,
                ),
              ),
            ],
          ),
          placeholder: _title(drama.title, metrics, metrics.detail ? 1 : 2),
        ),
        Text(
          meta,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: metrics.meta, height: 1.3, color: muted),
        ),
        if (progress case final progress?)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: LinearProgressIndicator(
              value: progress.clamp(0.0, 1.0),
              minHeight: 4,
              color: colors.primaryFixedDim,
              backgroundColor: Colors.white.withValues(alpha: 0.25),
              borderRadius: BorderRadius.circular(2),
              stopIndicatorColor: Colors.transparent,
            ),
          ),
        Expanded(
          child: Align(
            alignment: Alignment.bottomLeft,
            child: Row(
              spacing: 12 * k,
              children: [
                FocusRing(
                  radius: 999,
                  child: FilledButton.icon(
                    autofocus: television && ShellForeground.of(context),
                    onPressed: onPlay,
                    style: FilledButton.styleFrom(
                      backgroundColor: colors.primaryFixedDim,
                      foregroundColor: colors.onPrimaryFixed,
                      minimumSize: buttonSize,
                      padding: EdgeInsets.fromLTRB(14 * k, 0, 20 * k, 0),
                      iconSize: 18 * k,
                      textStyle: TextStyle(
                        fontSize: metrics.meta,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    icon: const Icon(Icons.play_arrow_rounded),
                    label: Text(action),
                  ),
                ),
                if (metrics.detail)
                  FocusRing(
                    radius: 999,
                    child: FilledButton(
                      onPressed: onDetail,
                      style: FilledButton.styleFrom(
                        backgroundColor: Colors.white.withValues(alpha: 0.16),
                        foregroundColor: Colors.white,
                        minimumSize: buttonSize,
                        padding: EdgeInsets.symmetric(horizontal: 20 * k),
                        textStyle: TextStyle(fontSize: metrics.meta),
                      ),
                      child: Text(tr('详情')),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
    return Semantics(
      container: true,
      label: kicker,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(metrics.radius),
        child: SizedBox(
          height: metrics.height,
          child: Stack(
            fit: StackFit.expand,
            children: [
              ColoredBox(color: _shade.withValues(alpha: 0.9)),
              CoverBackdrop(
                drama: drama,
                sigma: 40,
                overlay: LinearGradient(
                  stops: metrics.detail ? const [0, 0.55, 1] : const [0, 1],
                  colors: metrics.detail
                      ? [
                          _shade.withValues(alpha: 0.9),
                          _shade.withValues(alpha: 0.7),
                          _shade.withValues(alpha: 0.2),
                        ]
                      : [
                          _shade.withValues(alpha: 0.88),
                          _shade.withValues(alpha: 0.55),
                        ],
                ),
              ),
              Padding(
                padding: metrics.padding,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: metrics.gap,
                  children: [
                    DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(
                          metrics.coverRadius,
                        ),
                        boxShadow: const [
                          BoxShadow(
                            color: Color(0x59000000),
                            blurRadius: 20,
                            offset: Offset(0, 8),
                          ),
                        ],
                      ),
                      child: SizedBox.fromSize(
                        size: metrics.cover,
                        child: DramaCover(
                          drama: drama,
                          radius: metrics.coverRadius,
                          details: false,
                          exploreBlur: true,
                        ),
                      ),
                    ),
                    if (metrics.width case final width?)
                      Flexible(
                        child: ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: width),
                          child: info,
                        ),
                      )
                    else
                      Expanded(child: info),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
