import "dart:math" as math;

import "package:flutter/material.dart";

import "manga_ui.dart";

/// 一枚小流星 (红尾 + 白核), 用作吐槽/提示的行首图标
///
/// 和启动页、桌面图标是同一套视觉: 斜向的红色渐隐尾迹 + 黑描边 + 白色头部,
/// 尺寸很小时也保持可辨识, 所以直接画而不是用位图。
class MeteorMark extends StatelessWidget {
  const MeteorMark({super.key, this.size = 15});

  final double size;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: _MeteorPainter()),
    );
  }
}

class _MeteorPainter extends CustomPainter {
  static const _ink = Color(0xFF1A1A1A);
  static const _red = Color(0xFFE60012);

  @override
  void paint(Canvas canvas, Size size) {
    final s = math.min(size.width, size.height);
    // 尾迹: 从右上到左下的对角线, 越往上越透明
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

    // 头部: 白核 + 黑圈, 和图标里的流星一致
    final head = Offset(s * 0.34, s * 0.66);
    canvas.drawCircle(head, s * 0.17, Paint()..color = _ink);
    canvas.drawCircle(head, s * 0.12, Paint()..color = Colors.white);
    canvas.drawCircle(
        head, s * 0.12, Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = s * 0.05
          ..color = _red);
  }

  @override
  bool shouldRepaint(covariant _MeteorPainter old) => false;
}

/// 带流星图标的吐槽行
///
/// 用于加载提示、分区副标题、番剧详情的一句话吐槽: 图标 + 小字, 单行省略,
/// 不抢内容本身的注意力。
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