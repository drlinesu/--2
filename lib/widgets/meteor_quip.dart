import "dart:math" as math;

import "package:flutter/material.dart";
import "package:flutter/services.dart";

import "manga_ui.dart";

/// 一枚小流星 (红尾 + 白核), 用作吐槽/提示的行首图标
///
/// 和启动页、桌面图标是同一套视觉: 斜向的红色渐隐尾迹 + 黑描边 + 白色头部,
/// 尺寸很小时也保持可辨识, 所以直接画而不是用位图。
///
/// 点一下这颗流星, 它会沿着对角线从图标里划过去, 同时给一下轻微触感。
class MeteorMark extends StatefulWidget {
  const MeteorMark({super.key, this.size = 15, this.onTap});

  final double size;

  /// 划过之后额外要做的事 (可选)
  final VoidCallback? onTap;

  @override
  State<MeteorMark> createState() => _MeteorMarkState();
}

class _MeteorMarkState extends State<MeteorMark>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 680),
    value: 1, // 1 = 静止状态, 0→1 是一次划过
  );

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  void _fire() {
    HapticFeedback.selectionClick();
    _c.forward(from: 0);
    widget.onTap?.call();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _fire,
      child: SizedBox(
        width: widget.size,
        height: widget.size,
        child: AnimatedBuilder(
          animation: _c,
          builder: (_, __) =>
              CustomPaint(painter: _MeteorPainter(progress: _c.value)),
        ),
      ),
    );
  }
}

class _MeteorPainter extends CustomPainter {
  _MeteorPainter({this.progress = 1});

  /// 1 = 静止图案; 0→1 为一次划过
  final double progress;

  static const _ink = Color(0xFF1A1A1A);
  static const _red = Color(0xFFE60012);

  @override
  void paint(Canvas canvas, Size size) {
    final s = math.min(size.width, size.height);
    if (progress >= 1) {
      _still(canvas, s);
      return;
    }

    // 划过: 头从右上角飞到左下角, 尾迹跟在后面, 整体在中段最亮
    final t = Curves.easeInOutCubic.transform(progress.clamp(0.0, 1.0));
    final head = Offset((1.08 - 1.0 * t) * s, (-0.08 + 1.0 * t) * s);
    final tail = Offset(head.dx + 0.62 * s, head.dy - 0.62 * s);
    final a = (math.sin(math.pi * progress)).clamp(0.0, 1.0);

    Color fade(Color c, double k) => c.withAlpha((255 * (a * k)).round());

    canvas.save();
    canvas.clipRect(Offset.zero & size);

    // 尾迹
    final tailPaint = Paint()
      ..strokeWidth = s * 0.16
      ..strokeCap = StrokeCap.round
      ..shader = LinearGradient(
        begin: Alignment.topRight,
        end: Alignment.bottomLeft,
        colors: [
          fade(_red, 0.0),
          fade(_red, 0.5),
          fade(_red, 1.0),
        ],
        stops: const [0.0, 0.5, 1.0],
      ).createShader(Rect.fromPoints(tail, head));
    canvas.drawLine(tail, head, tailPaint);

    // 头部: 白核 + 黑圈, 和静止时的流星一致
    canvas.drawCircle(head, s * 0.17, Paint()..color = fade(_ink, 1));
    canvas.drawCircle(head, s * 0.12, Paint()..color = fade(Colors.white, 1));
    canvas.drawCircle(
        head,
        s * 0.12,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = s * 0.05
          ..color = fade(_red, 1));

    // 划过时的一点拖影高光
    canvas.drawCircle(
        Offset(head.dx + 0.1 * s, head.dy - 0.1 * s),
        s * 0.05,
        Paint()..color = fade(Colors.white, 0.7));

    canvas.restore();
  }

  /// 静止图案 (原样式)
  void _still(Canvas canvas, double s) {
    final tail = Paint()
      ..strokeWidth = s * 0.16
      ..strokeCap = StrokeCap.round
      ..shader = const LinearGradient(
        begin: Alignment.topRight,
        end: Alignment.bottomLeft,
        colors: [Color(0x00E60012), Color(0x66E60012), Color(0xFFE60012)],
        stops: [0.0, 0.45, 1.0],
      ).createShader(Rect.fromLTWH(0, 0, s, s));
    canvas.drawLine(Offset(s * 0.92, s * 0.08), Offset(s * 0.42, s * 0.58), tail);

    final head = Offset(s * 0.34, s * 0.66);
    canvas.drawCircle(head, s * 0.17, Paint()..color = _ink);
    canvas.drawCircle(head, s * 0.12, Paint()..color = Colors.white);
    canvas.drawCircle(
        head,
        s * 0.12,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = s * 0.05
          ..color = _red);
  }

  @override
  bool shouldRepaint(covariant _MeteorPainter old) => old.progress != progress;
}

/// 带流星图标的吐槽行
///
/// 用于加载提示、分区副标题、番剧详情的一句话吐槽: 图标 + 小字, 单行省略,
/// 不抢内容本身的注意力。点图标会让流星划过一次。
class MeteorQuip extends StatelessWidget {
  const MeteorQuip(
    this.text, {
    super.key,
    this.fontSize = 11.5,
    this.color = kMuted,
    this.maxLines = 2,
    this.iconSize = 14,
  });

  final String text;
  final double fontSize;
  final Color color;
  final int maxLines;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    if (text.isEmpty) return const SizedBox.shrink();
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: MeteorMark(size: iconSize),
        ),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            text,
            maxLines: maxLines,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: fontSize, color: color, height: 1.55),
          ),
        ),
      ],
    );
  }
}