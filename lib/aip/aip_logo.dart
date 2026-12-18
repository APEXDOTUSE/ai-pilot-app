// AI Pilot 的标志（矢量，自绘）：一条橙 → 紫 → 绿的无限环，左边星形，右边的结。
// 数据在 aip_logo_data.dart（由 tool/aip/logo/make_logo.py 生成）。
//
// - [AipLogo]：静态图，任意大小都清晰。
// - [AipLogoLoader]：等待时用——一道高光沿着环循环流动；等待结束把它从界面上拿掉即可，
//   不需要、也不要为了“把动画放完”而多等。系统打开“减少动态效果 / 移除动画”时不动。
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'aip_logo_data.dart';

const double _logoW = kAipLogoRight - kAipLogoLeft;
const double _logoH = kAipLogoBottom - kAipLogoTop;

/// 标志的宽高比（宽 / 高）。
const double kAipLogoAspect = _logoW / _logoH;

class _LogoGeometry {
  _LogoGeometry._() {
    for (var n = 0; n < kAipRingPolys.length; n++) {
      final path = _polygon(kAipRingPolys[n]);
      ringPaths.add(path);
      ringClip.addPath(path, Offset.zero);
      final g = kAipRingGradLines[n];
      ringPaints.add(
        Paint()
          ..isAntiAlias = true
          ..shader = ui.Gradient.linear(
            Offset(g[0], g[1]),
            Offset(g[2], g[3]),
            [for (final c in kAipRingGradColors[n]) Color(c)],
            kAipRingGradStops[n],
          ),
      );
    }
    spark = _polygon(kAipSparkPoly);
    knot = Path()..fillType = PathFillType.evenOdd;
    for (final poly in kAipKnotPolys) {
      knot.addPath(_polygon(poly), Offset.zero);
    }
  }

  static final _LogoGeometry instance = _LogoGeometry._();

  final List<Path> ringPaths = [];
  final List<Paint> ringPaints = [];
  final Path ringClip = Path();
  late final Path spark;
  late final Path knot;

  static Path _polygon(List<double> xy) {
    final path = Path()..moveTo(xy[0], xy[1]);
    for (var i = 2; i < xy.length; i += 2) {
      path.lineTo(xy[i], xy[i + 1]);
    }
    return path..close();
  }

  /// 环上弧长比例 [t]（0..1）处的中线点。
  Offset spineAt(double t) {
    final s = (t % 1.0) * kAipRingLength;
    const d = kAipRingSpine;
    for (var i = 3; i < d.length; i += 3) {
      if (d[i + 2] >= s) {
        final s0 = d[i - 1], s1 = d[i + 2];
        final f = s1 > s0 ? (s - s0) / (s1 - s0) : 0.0;
        return Offset(
          d[i - 3] + (d[i] - d[i - 3]) * f,
          d[i - 2] + (d[i + 1] - d[i - 2]) * f,
        );
      }
    }
    return Offset(d[d.length - 3], d[d.length - 2]);
  }
}

class AipLogoPainter extends CustomPainter {
  const AipLogoPainter({required this.knotColor, this.highlight});

  /// 右边那个结的颜色：浅色背景用深色，深色背景用浅色。
  final Color knotColor;

  /// 高光在环上的位置（0..1）；null = 不画高光。
  final double? highlight;

  @override
  void paint(Canvas canvas, Size size) {
    final g = _LogoGeometry.instance;
    final k = size.width / _logoW;
    canvas.save();
    canvas.translate(0, (size.height - _logoH * k) / 2);
    canvas.scale(k);
    canvas.translate(-kAipLogoLeft, -kAipLogoTop);
    for (var n = 0; n < g.ringPaths.length; n++) {
      canvas.drawPath(g.ringPaths[n], g.ringPaints[n]);
    }
    final t = highlight;
    if (t != null) {
      // 一团柔和的白光，只落在环上
      const radius = 150.0;
      final c = g.spineAt(t);
      canvas.save();
      canvas.clipPath(g.ringClip);
      canvas.drawCircle(
        c,
        radius,
        Paint()
          ..shader = ui.Gradient.radial(c, radius, const [
            Color(0xA6FFFFFF),
            Color(0x00FFFFFF),
          ]),
      );
      canvas.restore();
    }
    canvas.drawPath(
      g.spark,
      Paint()
        ..isAntiAlias = true
        ..color = const Color(kAipSparkColor),
    );
    canvas.drawPath(
      g.knot,
      Paint()
        ..isAntiAlias = true
        ..color = knotColor,
    );
    canvas.drawPath(
      g.knot,
      Paint()
        ..isAntiAlias = true
        ..style = PaintingStyle.stroke
        ..strokeWidth = kAipKnotStroke
        ..strokeJoin = StrokeJoin.round
        ..color = knotColor,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(AipLogoPainter old) =>
      old.highlight != highlight || old.knotColor != knotColor;
}

Color _knotColorFor(BuildContext context) =>
    Theme.of(context).brightness == Brightness.dark
    ? const Color(0xFFF2F2F2)
    : const Color(0xFF141414);

/// 静态标志。[width] 是标志本身的宽度（不含留白）。
class AipLogo extends StatelessWidget {
  const AipLogo({super.key, this.width = 160});

  final double width;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size(width, width / kAipLogoAspect),
      painter: AipLogoPainter(knotColor: _knotColorFor(context)),
    );
  }
}

/// 等待时用的标志：高光沿环循环流动。
class AipLogoLoader extends StatefulWidget {
  const AipLogoLoader({super.key, this.width = 160});

  final double width;

  /// 高光走完一圈的时间。匀速——持续的运动不该有加减速。
  static const Duration lap = Duration(milliseconds: 1600);

  @override
  State<AipLogoLoader> createState() => _AipLogoLoaderState();
}

class _AipLogoLoaderState extends State<AipLogoLoader>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: AipLogoLoader.lap,
  );
  bool _reduceMotion = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (_reduceMotion) {
      _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = Size(widget.width, widget.width / kAipLogoAspect);
    final knot = _knotColorFor(context);
    if (_reduceMotion) {
      return CustomPaint(
        size: size,
        painter: AipLogoPainter(knotColor: knot),
      );
    }
    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, _) => CustomPaint(
          size: size,
          painter: AipLogoPainter(
            knotColor: knot,
            highlight: _controller.value,
          ),
        ),
      ),
    );
  }
}
