import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../app_build.dart';
import 'v3_tokens.dart';

/// V3 启动页：深色底 + 微弱紫光，居中字标与 slogan，底部渐变细加载条。
/// 加载条 = 底层慢爬升的填充（到 85% 停住，不假装走满）+ 一条循环扫动的光带。
class V3Splash extends StatefulWidget {
  const V3Splash({super.key, this.error, this.onRetry});
  final String? error;
  final VoidCallback? onRetry;

  @override
  State<V3Splash> createState() => _V3SplashState();
}

class _V3SplashState extends State<V3Splash>
    with TickerProviderStateMixin {
  late final _fill = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  )..forward();
  late final _band = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1900),
  )..repeat();

  late final _fillCurve = CurvedAnimation(
    parent: _fill,
    curve: Curves.easeOutCubic,
  );

  @override
  void dispose() {
    _fill.dispose();
    _band.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final error = widget.error;
    final loading = error == null;
    return DecoratedBox(
      decoration: const BoxDecoration(
        color: V3.bgPrimary,
        gradient: RadialGradient(
          center: Alignment(0, -0.25),
          radius: 1.1,
          colors: [Color(0x332E1060), V3.bgPrimary],
        ),
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ShaderMask(
                  shaderCallback: (rect) => V3.accentGradient.createShader(rect),
                  child: Text(
                    tr(appName),
                    style: const TextStyle(
                      fontSize: 52,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 6,
                      height: 1.1,
                      color: Colors.white,
                      fontFamilyFallback: ['Noto Serif SC'],
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                const Text(
                  'CANDY SHORT',
                  style: TextStyle(
                    fontSize: 11,
                    letterSpacing: 6,
                    fontWeight: FontWeight.w500,
                    color: V3.textTertiary,
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  tr('好故事，更甜蜜'),
                  style: TextStyle(
                    fontSize: 13,
                    letterSpacing: 1,
                    color: V3.textSecondary.withValues(alpha: 0.75),
                  ),
                ),
                if (!loading) ...[
                  const SizedBox(height: 20),
                  Text(
                    error,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 13,
                      height: 1.5,
                      color: V3.textSecondary,
                    ),
                  ),
                  if (widget.onRetry != null) ...[
                    const SizedBox(height: 16),
                    TextButton(
                      onPressed: widget.onRetry,
                      child: Text(tr('重新打开')),
                    ),
                  ],
                ],
              ],
            ),
          ),
          if (loading)
            Positioned(
              left: 0,
              right: 0,
              bottom: 72,
              child: Center(
                child: SizedBox(
                  width: 176,
                  child: LayoutBuilder(
                    builder: (context, constraints) => _LoadBar(
                      width: constraints.maxWidth,
                      fill: _fillCurve,
                      band: _band,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _LoadBar extends StatelessWidget {
  const _LoadBar({
    required this.width,
    required this.fill,
    required this.band,
  });
  final double width;
  final Animation<double> fill;
  final Animation<double> band;

  static const _height = 4.0;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: _height,
    child: AnimatedBuilder(
      animation: Listenable.merge([fill, band]),
      builder: (context, _) {
        final filled = width * 0.85 * fill.value;
        // 光带头部在轨道外起跑、尾部离开轨道后循环，靠两端留白来做淡出。
        final bandWidth = width * 0.36;
        final left = -bandWidth + (width + bandWidth) * band.value;
        return Stack(
          clipBehavior: Clip.none,
          children: [
            // 轨道
            Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(_height),
                ),
              ),
            ),
            // 慢爬升填充：到 85% 停住，真实就绪前不冲线。
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              width: filled,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: V3.accentGradient,
                  borderRadius: BorderRadius.circular(_height),
                ),
              ),
            ),
            // 循环光带：一段更亮的渐变来回扫过。
            Positioned(
              left: left,
              top: 0,
              bottom: 0,
              width: bandWidth,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(_height),
                child: const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [
                        Color(0x008B5CF6),
                        Color(0xCC8B5CF6),
                        Color(0xDD3B82F6),
                        Color(0x008B5CF6),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    ),
  );
}
