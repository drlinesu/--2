import "dart:math" as math;

import "package:flutter/material.dart";
import "package:flutter/services.dart";

/// 取动画区间 [a,b] 内的局部进度 (单位毫秒)
double _seg(double ms, double a, double b) =>
    ((ms - a) / (b - a)).clamp(0.0, 1.0);

/// 启动加载页 · 与 PC 端 index.html 的 boot-splash 完全一致
///
/// PC 版的时间轴 (毫秒):
///   0     图标弹出 boot-pop  0.72s (spring, 缩放 .4→1.08→1, 旋转 -10°→0)
///   100   标题上浮 boot-rise 0.6s
///   120   进度条填充 boot-fill 1.05s
///   180   副标上浮 0.6s
///   250   提示语上浮 0.6s
///   1180  退场 boot-out 0.6s (淡出 + 放大 1.08)
/// 背景: 米色 #F4F2EE + 5px 网点 + 8 条竖向速度线 (2.6s 循环)
class SplashOverlay extends StatefulWidget {
  const SplashOverlay({super.key, required this.child});

  final Widget child;

  @override
  State<SplashOverlay> createState() => _SplashOverlayState();
}

class _SplashOverlayState extends State<SplashOverlay>
    with SingleTickerProviderStateMixin {
  /// 总时长 = 退场结束 1780ms (与 PC 的 1.18s + 0.6s 对齐)
  static const _total = 1780.0;
  static const _paper = Color(0xFFF4F2EE);
  static const _ink = Color(0xFF1A1A1A);
  static const _red = Color(0xFFE60012);

  late final AnimationController _c;
  bool _done = false;

  @override
  void initState() {
    super.initState();
    _setSystemIcons(Brightness.dark);
    _c = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1780),
    )
      ..addStatusListener((s) {
        if (s == AnimationStatus.completed && mounted) {
          setState(() => _done = true);
        }
      })
      ..forward();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  static void _setSystemIcons(Brightness b) {
    SystemChrome.setSystemUIOverlayStyle(SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: b,
      systemNavigationBarColor: _paper,
      systemNavigationBarIconBrightness: b,
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        widget.child,
        if (!_done)
          Positioned.fill(
            child: AnimatedBuilder(
              animation: _c,
              builder: (_, __) {
                final ms = _c.value * _total;

                // 图标: spring 弹出 (boot-pop .72s)
                final qPop = _seg(ms, 0, 720);
                final pop = Curves.easeOutBack.transform(qPop);
                // 标题 / 副标 / 提示: 上浮 (boot-rise)
                final qTitle = _seg(ms, 100, 700);
                final qJp = _seg(ms, 180, 780);
                final qTip = _seg(ms, 250, 850);
                // 进度条: boot-fill 1.05s
                final qFill = Curves.easeOutCubic.transform(_seg(ms, 120, 1170));
                // 退场: boot-out .6s
                final qOut = _seg(ms, 1180, _total);

                return Opacity(
                  opacity: 1 - qOut,
                  child: Transform.scale(
                    scale: 1 + 0.08 * qOut,
                    child: Container(
                      color: _paper,
                      child: Stack(
                        children: [
                          // 静态网点: 5px 网格, 只画一次由 RepaintBoundary 复用
                          const Positioned.fill(
                            child: RepaintBoundary(
                              child: CustomPaint(painter: _DotsPainter()),
                            ),
                          ),
                          // 竖向速度线: 只有这一层每帧重绘
                          Positioned.fill(
                            child: IgnorePointer(
                              child: CustomPaint(
                                painter: _SpeedLinePainter(ms),
                              ),
                            ),
                          ),
                          Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                // boot-logo: 62px 红底白字方块 + 标题
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Opacity(
                                      opacity: (qPop * 3).clamp(0.0, 1.0),
                                      child: Transform.rotate(
                                        angle: -10 * math.pi / 180 * (1 - qPop),
                                        child: Transform.scale(
                                          scale: 0.4 + 0.6 * pop,
                                          child: Container(
                                            width: 62,
                                            height: 62,
                                            alignment: Alignment.center,
                                            decoration: BoxDecoration(
                                              color: _red,
                                              border: Border.all(
                                                  color: _ink, width: 2),
                                              boxShadow: const [
                                                BoxShadow(
                                                    offset: Offset(5, 5),
                                                    color: _ink),
                                              ],
                                            ),
                                            child: const Text(
                                              "超",
                                              style: TextStyle(
                                                fontSize: 30,
                                                fontWeight: FontWeight.w900,
                                                color: Colors.white,
                                                height: 1,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 14),
                                    Opacity(
                                      opacity: qTitle,
                                      child: Transform.translate(
                                        offset: Offset(0, 14 * (1 - qTitle)),
                                        child: RichText(
                                          text: const TextSpan(
                                            style: TextStyle(
                                              fontSize: 34,
                                              letterSpacing: 4,
                                              fontWeight: FontWeight.w900,
                                              color: _ink,
                                            ),
                                            children: [
                                              TextSpan(text: "超越"),
                                              // PC 版「次元」是红字 + 3px 红色下边框
                                              TextSpan(
                                                text: "次元",
                                                style: TextStyle(color: _red),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 10),
                                Opacity(
                                  opacity: qJp,
                                  child: Transform.translate(
                                    offset: Offset(0, 14 * (1 - qJp)),
                                    child: const Text(
                                      "DIMENSION ANIME",
                                      style: TextStyle(
                                        fontSize: 11,
                                        letterSpacing: 5,
                                        color: Color(0xFF777777),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 24),
                                // boot-bar: 220×6, 黑边 2px, 白底红条
                                Container(
                                  width: 220,
                                  height: 6,
                                  decoration: BoxDecoration(
                                    color: Colors.white,
                                    border: Border.all(color: _ink, width: 2),
                                  ),
                                  alignment: Alignment.centerLeft,
                                  child: FractionallySizedBox(
                                    widthFactor: qFill,
                                    child: Container(color: _red),
                                  ),
                                ),
                                const SizedBox(height: 12),
                                Opacity(
                                  opacity: qTip,
                                  child: Transform.translate(
                                    offset: Offset(0, 14 * (1 - qTip)),
                                    child: const Text(
                                      "正在穿越次元之壁…",
                                      style: TextStyle(
                                        fontSize: 12,
                                        letterSpacing: 2,
                                        color: Color(0xFF555555),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }
}

/// 网点层: 5px 间距 (对应 PC 的 background-size: 5px 5px)
class _DotsPainter extends CustomPainter {
  const _DotsPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()..color = const Color(0x12000000);
    for (double y = 2; y < size.height; y += 5) {
      for (double x = 2; x < size.width; x += 5) {
        canvas.drawCircle(Offset(x, y), 1, p);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DotsPainter old) => false;
}

/// 速度线层: 8 条竖向渐变线, 2.6s 线性循环 (与 PC boot-line 一致)
class _SpeedLinePainter extends CustomPainter {
  _SpeedLinePainter(this.ms);

  final double ms;

  /// PC 里的 left: 8% 19% 31% 42% 55% 68% 79% 90%
  static const _lefts = [0.08, 0.19, 0.31, 0.42, 0.55, 0.68, 0.79, 0.90];

  @override
  void paint(Canvas canvas, Size size) {
    final ph = (ms % 2600) / 2600; // 0..1
    // translateY(-8%) → 8%, 末端再右移 3px; 透明度 .15 → .5 → .15
    final dy = (-0.08 + 0.16 * ph) * size.height;
    final dx = 3 * ph;
    final alpha = (0.15 + 0.35 * math.sin(math.pi * ph)).clamp(0.0, 1.0);

    final paint = Paint()
      ..strokeWidth = 2
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          const Color(0x00000000),
          Color.fromRGBO(0, 0, 0, alpha * 0.15 / 0.5),
          Color.fromRGBO(0, 0, 0, alpha * 0.15 / 0.5),
          const Color(0x00000000),
        ],
        stops: const [0.0, 0.35, 0.65, 1.0],
      ).createShader(Rect.fromLTWH(0, 0, size.width, size.height));

    final top = -0.30 * size.height + dy;
    final len = 1.60 * size.height;
    for (final l in _lefts) {
      final x = l * size.width + dx;
      canvas.drawLine(Offset(x, top), Offset(x, top + len), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _SpeedLinePainter old) => old.ms != ms;
}