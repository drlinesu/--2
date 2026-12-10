import "dart:math" as math;

import "package:flutter/material.dart";

import "manga_ui.dart";

/// 站内加载态 (与电脑端 index.html 的 `#loading` 同一套形象)
///
/// 一台会左右摇的老电视: 两根天线来回摆、屏幕里三个红点依次闪、
/// 机身漫画硬阴影; 下方白底黑边气泡写「正在穿越次元...」。
/// 取代原来列表/详情首屏那个一直转的圆圈。
class AnimeLoading extends StatefulWidget {
  const AnimeLoading({super.key, this.text = "正在穿越次元...", this.compact = false});

  final String text;

  /// 紧凑版: 只有小电视, 不带气泡文字 (分区内加载用)
  final bool compact;

  @override
  State<AnimeLoading> createState() => _AnimeLoadingState();
}

class _AnimeLoadingState extends State<AnimeLoading>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1700),
  )..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tv = AnimatedBuilder(
      animation: _c,
      builder: (_, __) => CustomPaint(
        size: const Size(62, 56),
        painter: _TvPainter(_c.value),
      ),
    );
    if (widget.compact) {
      return Center(child: Transform.scale(scale: 0.72, child: tv));
    }
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          tv,
          const SizedBox(height: 16),
          AnimatedBuilder(
            animation: _c,
            builder: (_, __) => Container(
              padding: const EdgeInsets.fromLTRB(12, 8, 14, 8),
              decoration: BoxDecoration(
                color: Colors.white,
                border: Border.all(color: const Color(0xFF1A1A1A), width: 2),
                borderRadius: BorderRadius.circular(18),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _dot(0.0),
                  const SizedBox(width: 3),
                  _dot(0.15),
                  const SizedBox(width: 3),
                  _dot(0.3),
                  const SizedBox(width: 8),
                  Text(
                    widget.text,
                    style: const TextStyle(
                      fontSize: 12.5,
                      color: Color(0xFF1A1A1A),
                      fontWeight: FontWeight.w800,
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

  /// 三个跳动的红点 (与电视屏幕上的一闪一停错开相位)
  Widget _dot(double delay) {
    final t = (_c.value + delay) % 1.0;
    final up = math.sin(t * math.pi * 2) > 0.45;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 140),
      width: 6,
      height: 6,
      transform: Matrix4.translationValues(0, up ? -3 : 0, 0),
      decoration: const BoxDecoration(color: kJpRed, shape: BoxShape.circle),
    );
  }
}

class _TvPainter extends CustomPainter {
  _TvPainter(this.t);

  final double t;

  static const _ink = Color(0xFF1A1A1A);

  @override
  void paint(Canvas canvas, Size size) {
    final angle = math.sin(t * math.pi * 2) * 2.5 * math.pi / 180;
    canvas.save();
    canvas.translate(size.width / 2, size.height / 2);
    canvas.rotate(angle);
    canvas.translate(-size.width / 2, -size.height / 2);

    final stroke = Paint()
      ..color = _ink
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.round;
    final fill = Paint()..color = Colors.white;
    final inkFill = Paint()..color = _ink;

    // 天线: 以顶部中点为轴摆动 (-30° ↔ -44°)
    final ant = math.sin(t * math.pi * 2);
    _antenna(canvas, const Offset(22, 15), -0.52 - 0.25 * (ant * 0.5 + 0.5), stroke);
    _antenna(canvas, const Offset(40, 15), 0.52 + 0.25 * (ant * 0.5 + 0.5), stroke);

    // 机身: 先画错位硬阴影, 再白底黑边
    final body = RRect.fromRectAndRadius(
      const Rect.fromLTWH(3, 14, 59, 35),
      const Radius.circular(9),
    );
    canvas.drawRRect(body.shift(const Offset(3, 3)), inkFill);
    canvas.drawRRect(body, fill);
    canvas.drawRRect(body, stroke);

    // 屏幕 + 三个依次闪的红点
    final screen = RRect.fromRectAndRadius(
      const Rect.fromLTWH(9, 20, 33, 18),
      const Radius.circular(4),
    );
    canvas.drawRRect(screen, stroke);
    for (var i = 0; i < 3; i++) {
      final phase = (t - i * 0.09) % 1.0;
      final bright = math.sin(phase * math.pi * 2) * 0.5 + 0.5;
      canvas.drawRect(
        Rect.fromLTWH(16.0 + i * 9, 26, 6, 6),
        Paint()..color = kJpRed.withValues(alpha: 0.35 + 0.65 * bright),
      );
    }

    // 两个旋钮 + 两只脚
    canvas.drawCircle(const Offset(51, 25), 3.5, stroke);
    canvas.drawCircle(const Offset(51, 38), 3.5, stroke);
    canvas.drawRRect(
      RRect.fromRectAndRadius(const Rect.fromLTWH(11, 49, 10, 7),
          const Radius.circular(2)),
      inkFill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(const Rect.fromLTWH(41, 49, 10, 7),
          const Radius.circular(2)),
      inkFill,
    );

    canvas.restore();
  }

  void _antenna(Canvas c, Offset origin, double angle, Paint p) {
    c.save();
    c.translate(origin.dx, origin.dy);
    c.rotate(angle);
    c.drawLine(const Offset(0, 0), const Offset(0, -15), p);
    c.restore();
  }

  @override
  bool shouldRepaint(covariant _TvPainter old) => old.t != t;
}