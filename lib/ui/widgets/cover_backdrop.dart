import 'dart:ui';

import 'package:flutter/material.dart';

import '../../models.dart';
import '../app_scope.dart';
import 'cover_image.dart';
import 'motion/motion_widgets.dart';

class CoverBackdrop extends StatelessWidget {
  const CoverBackdrop({
    super.key,
    required this.drama,
    required this.overlay,
    this.sigma = 32,
    this.opacity = 0.85,
    this.decodeWidth = 96,
    this.alignment = Alignment.center,
  });
  final Drama drama;
  final Gradient overlay;
  final double sigma;
  final double opacity;

  /// 解码宽度。默认 96 只够模糊背景用；零/弱模糊全幅展示时必须按屏宽传高清值，
  /// 否则 96px 拉满一屏会糊成一团。
  final int decodeWidth;
  final Alignment alignment;

  @override
  Widget build(BuildContext context) {
    final fallback = ColoredBox(
      color: Theme.of(context).colorScheme.primaryContainer,
    );
    return RepaintBoundary(
      child: Stack(
        fit: StackFit.expand,
        children: [
          ClipRect(
            child: Opacity(
              opacity: opacity,
              child: _maybeBlurred(
                FadeSwitcher(
                  child: SizedBox.expand(
                    key: ValueKey(drama.id),
                    child: DramaCover.imagesDisabled || drama.id.isEmpty
                        ? fallback
                        : CoverImage(
                            key: ValueKey('${drama.id}\u0000${drama.cover}'),
                            drama: drama,
                            repository: AppScope.of(context).repository,
                            placeholder: fallback,
                            retryable: false,
                            decodeWidth: decodeWidth,
                            alignment: alignment,
                          ),
                  ),
                ),
              ),
            ),
          ),
          IgnorePointer(
            child: DecoratedBox(decoration: BoxDecoration(gradient: overlay)),
          ),
        ],
      ),
    );
  }

  /// sigma 为 0 时不挂模糊滤镜层，避免无谓的离屏渲染。
  Widget _maybeBlurred(Widget child) => sigma <= 0
      ? child
      : ImageFiltered(
          imageFilter: ImageFilter.blur(
            sigmaX: sigma,
            sigmaY: sigma,
            tileMode: TileMode.clamp,
          ),
          child: child,
        );
}
