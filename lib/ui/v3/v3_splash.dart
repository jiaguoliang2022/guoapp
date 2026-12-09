import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import 'v3_tokens.dart';

/// V3 启动页（糖果球方向）：深色底 + 微弱紫光，居中糖果球与字标，
/// 底部渐变细加载条跟真实加载走：填充慢爬升 + 光带循环 + 头部发光圆点。
/// 参考稿里的蝴蝶、花瓣只作气质参考，这里不做满屏装饰。
class V3Splash extends StatefulWidget {
  const V3Splash({super.key, this.error, this.onRetry});
  final String? error;
  final VoidCallback? onRetry;

  @override
  State<V3Splash> createState() => _V3SplashState();
}

class _V3SplashState extends State<V3Splash> with TickerProviderStateMixin {
  late final _fill = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  )..forward();

  /// 光带扫动。
  late final _band = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1900),
  )..repeat();

  /// 糖果球的呼吸感，很轻，只为了不让人觉得是张静态图。
  late final _breathe = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 3600),
  )..repeat(reverse: true);

  late final _fillCurve = CurvedAnimation(
    parent: _fill,
    curve: Curves.easeOutCubic,
  );

  late final _breatheCurve = CurvedAnimation(
    parent: _breathe,
    curve: Curves.easeInOut,
  );

  @override
  void dispose() {
    _fill.dispose();
    _band.dispose();
    _breathe.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final error = widget.error;
    final loading = error == null;
    final wide = MediaQuery.sizeOf(context).shortestSide >= 600;
    final orb = wide ? 212.0 : 168.0;
    return DecoratedBox(
      decoration: const BoxDecoration(
        color: V3.bgPrimary,
        gradient: RadialGradient(
          center: Alignment(0, -0.3),
          radius: 1.15,
          colors: [Color(0x402E1060), Color(0x140B0A18), V3.bgPrimary],
          stops: [0, 0.55, 1],
        ),
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _BreathingOrb(size: orb, t: _breatheCurve),
                const SizedBox(height: 26),
                ShaderMask(
                  shaderCallback: (rect) =>
                      V3.accentGradient.createShader(rect),
                  child: Text(
                    tr('糖果'),
                    style: const TextStyle(
                      fontSize: 40,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 8,
                      height: 1.15,
                      color: Colors.white,
                      fontFamilyFallback: ['Noto Serif SC'],
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  tr('看你想看的剧'),
                  style: TextStyle(
                    fontSize: 13,
                    letterSpacing: 5,
                    fontWeight: FontWeight.w400,
                    color: V3.textSecondary.withValues(alpha: 0.72),
                  ),
                ),
                if (!loading) ...[
                  const SizedBox(height: 24),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 48),
                    child: Text(
                      error,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 13,
                        height: 1.5,
                        color: V3.textSecondary,
                      ),
                    ),
                  ),
                  if (widget.onRetry != null)
                    TextButton(
                      onPressed: widget.onRetry,
                      child: Text(tr('重新打开')),
                    ),
                ],
              ],
            ),
          ),
          if (loading)
            Positioned(
              left: 0,
              right: 0,
              bottom: 76,
              child: Center(
                child: SizedBox(
                  width: 176,
                  child: _LoadBar(fill: _fillCurve, band: _band),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 球体本身带一圈暗底，直接贴上去会在紫光底上留下一块暗斑，
/// 所以用 screen 叠加绘制：暗处几乎不参与，只留下球与丝带的光。
class _BreathingOrb extends StatefulWidget {
  const _BreathingOrb({required this.size, required this.t});
  final double size;
  final Animation<double> t;

  @override
  State<_BreathingOrb> createState() => _BreathingOrbState();
}

class _BreathingOrbState extends State<_BreathingOrb> {
  ui.Image? _img;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final data = await rootBundle.load('assets/splash/candy_orb.png');
    final image = await decodeImageFromList(data.buffer.asUint8List());
    if (!mounted) return;
    setState(() => _img = image);
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: widget.t,
    builder: (context, _) {
      final scale = 0.985 + 0.03 * widget.t.value;
      final dy = -3 + 6 * widget.t.value;
      return Transform.translate(
        offset: Offset(0, dy),
        child: Transform.scale(
          scale: scale,
          child: SizedBox(
            width: widget.size,
            height: widget.size,
            child: _img == null
                ? const SizedBox.shrink()
                : CustomPaint(painter: _OrbPainter(_img!)),
          ),
        ),
      );
    },
  );
}

class _OrbPainter extends CustomPainter {
  _OrbPainter(this.image);
  final ui.Image image;

  @override
  void paint(Canvas canvas, Size size) {
    final src = Rect.fromLTWH(
      0,
      0,
      image.width.toDouble(),
      image.height.toDouble(),
    );
    canvas.drawImageRect(
      image,
      src,
      Offset.zero & size,
      Paint()
        ..blendMode = BlendMode.screen
        ..filterQuality = FilterQuality.high,
    );
  }

  @override
  bool shouldRepaint(_OrbPainter old) => old.image != image;
}

class _LoadBar extends StatelessWidget {
  const _LoadBar({required this.fill, required this.band});
  final Animation<double> fill;
  final Animation<double> band;

  static const _height = 4.0;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: _height,
    child: LayoutBuilder(
      builder: (context, constraints) => AnimatedBuilder(
        animation: Listenable.merge([fill, band]),
        builder: (context, _) {
          final width = constraints.maxWidth;
          final filled = width * 0.85 * fill.value;
          final bandWidth = width * 0.34;
          final left = -bandWidth + (width + bandWidth) * band.value;
          final head = (filled - 5).clamp(0.0, width - 2);
          return Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(_height),
                  ),
                ),
              ),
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
              // 头部发光圆点：跟填充一起前进，不做假进度。
              Positioned(
                left: head,
                top: -2,
                child: Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: Colors.white,
                    boxShadow: [
                      BoxShadow(
                        color: V3.accentStart.withValues(alpha: 0.85),
                        blurRadius: 10,
                        spreadRadius: 2,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    ),
  );
}
