import "dart:math" as math;

import "package:flutter/foundation.dart";
import "package:flutter/material.dart";
import "package:flutter/scheduler.dart";

import "../core/danmaku.dart";

/// 弹幕层 · 自绘滚动
///
/// 不额外引第三方库: 用 Ticker 驱动, 自己算每条弹幕的横向位置;
/// 文本宽度只量一次 (TextPainter 缓存), 每帧只做绘制, 低端机也能跑。
///
/// • 跟随播放进度出现: [position] 是播放页的进度 ValueNotifier
/// • 拖动进度条 / 切集 (进度跳变) 时自动清屏并重新对齐
/// • 暂停时 [active] = false, 弹幕跟着静止 (与 B 站一致)
class DanmakuLayer extends StatefulWidget {
  const DanmakuLayer({
    super.key,
    required this.items,
    required this.position,
    this.enabled = true,
    this.active = true,
    this.opacity = 1,
    this.heightFactor = 0.62,
    this.fontScale = 1,
  });

  final List<DanmakuItem> items;
  final ValueListenable<Duration> position;
  final bool enabled;
  final bool active;
  final double opacity;

  /// 弹幕只占画面上方这一比例, 避免糊住字幕
  final double heightFactor;
  final double fontScale;

  @override
  State<DanmakuLayer> createState() => _DanmakuLayerState();
}

class _Bullet {
  _Bullet({
    required this.painter,
    required this.width,
    required this.lane,
    required this.born,
    required this.speed,
  });

  final TextPainter painter;
  final double width;
  final int lane;
  final double born; // 起播时的内部时钟 (毫秒)
  final double speed; // 像素 / 秒
}

class _DanmakuLayerState extends State<DanmakuLayer>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  final List<_Bullet> _live = [];
  final Map<String, TextPainter> _cache = {};

  double _clockMs = 0;
  Duration _lastTick = Duration.zero;
  double _lastPos = -1;
  int _idx = 0;
  Size _size = Size.zero;
  int _lanes = 1;
  double _laneH = 25;
  int _lastPaintMs = 0;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant DanmakuLayer old) {
    super.didUpdateWidget(old);
    if (!identical(old.items, widget.items)) {
      _live.clear();
      _cache.clear();
      _idx = _lowerBound(widget.position.value.inMilliseconds / 1000.0);
      _lastPos = -1;
    }
    if (old.fontScale != widget.fontScale) _cache.clear();
    _syncTicker();
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  void _syncTicker() {
    final run = widget.enabled && widget.active && widget.items.isNotEmpty;
    if (run && !_ticker.isActive) {
      _lastTick = Duration.zero;
      _lastPaintMs = 0;
      _ticker.start();
    } else if (!run && _ticker.isActive) {
      _ticker.stop();
    }
  }

  int _lowerBound(double t) {
    var lo = 0;
    var hi = widget.items.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (widget.items[mid].t < t) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  double _x(_Bullet b) =>
      _size.width - (_clockMs - b.born) / 1000.0 * b.speed;

  void _onTick(Duration elapsed) {
    final dt = (elapsed - _lastTick).inMicroseconds / 1000.0;
    _lastTick = elapsed;
    // 切后台回来会有一大段空档, 截断到 120ms 防止弹幕"瞬移"
    _clockMs += dt.isFinite && dt > 0 ? math.min(dt, 120.0) : 0;
    if (!mounted) return;

    final pos = widget.position.value.inMilliseconds / 1000.0;
    if (_lastPos < 0) _lastPos = pos;
    if ((pos - _lastPos).abs() > 1.0) {
      // 拖动进度条 / 切集: 清屏并从新位置继续
      _live.clear();
      _idx = _lowerBound(pos);
    }
    _lastPos = pos;

    if (_size.width > 0 && _size.height > 0) {
      while (_idx < widget.items.length &&
          widget.items[_idx].t <= pos + 0.03) {
        final it = widget.items[_idx++];
        if (it.t < pos - 1.0) continue; // 跳转后错过的旧弹幕不补发
        _spawn(it);
      }
      _live.removeWhere((b) => _x(b) + b.width < -16);
      if (_live.length > 90) _live.removeRange(0, _live.length - 90);
    }
    // 约 30fps 就够顺: 少一半重绘, 给视频解码/渲染让出 GPU 与主线程
    final ms = elapsed.inMilliseconds;
    if (ms - _lastPaintMs < 32) return;
    _lastPaintMs = ms;
    setState(() {});
  }

  void _spawn(DanmakuItem it) {
    final lane = _freeLane();
    if (lane < 0) return; // 没有空轨道就丢弃, 和 B 站一样
    final painter = _painterFor(it);
    final w = painter.width;
    final travel = _size.width + w;
    _live.add(_Bullet(
      painter: painter,
      width: w,
      lane: lane,
      born: _clockMs,
      speed: math.max(72.0, travel / 9.0),
    ));
  }

  int _freeLane() {
    final edge = _size.width - 18;
    for (var lane = 0; lane < _lanes; lane++) {
      _Bullet? last;
      for (final b in _live) {
        if (b.lane == lane) last = b;
      }
      if (last == null) return lane;
      if (_x(last) + last.width < edge) return lane;
    }
    return -1;
  }

  TextPainter _painterFor(DanmakuItem it) {
    final key = "${it.text}|${it.size}|${it.color}";
    final hit = _cache[key];
    if (hit != null) return hit;
    final fs =
        (15.0 * it.size / 25).clamp(11.0, 20.0) * widget.fontScale;
    final tp = TextPainter(
      text: TextSpan(
        text: it.text,
        style: TextStyle(
          fontSize: fs,
          fontWeight: FontWeight.w600,
          color: Color(0xFF000000 | (it.color & 0xFFFFFF)),
          shadows: const [
            Shadow(
                blurRadius: 2.5,
                color: Color(0xCC000000),
                offset: Offset(0.6, 0.6)),
          ],
        ),
      ),
      maxLines: 1,
      textDirection: TextDirection.ltr,
    )..layout();
    _cache[key] = tp;
    if (_cache.length > 320) _cache.clear();
    return tp;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (_, c) {
        _size = Size(c.maxWidth, c.maxHeight);
        _laneH = 22.0 * widget.fontScale;
        _lanes = math.max(
            1, ((c.maxHeight * widget.heightFactor - 8) / _laneH).floor());
        if (!widget.enabled) return const SizedBox.expand();
        return IgnorePointer(
          child: RepaintBoundary(
            child: Opacity(
              opacity: widget.opacity.clamp(0.0, 1.0),
              child: SizedBox.expand(
                child: CustomPaint(
                  painter: _DanmakuPainter(
                    bullets: List<_Bullet>.of(_live),
                    clockMs: _clockMs,
                    laneH: _laneH,
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _DanmakuPainter extends CustomPainter {
  _DanmakuPainter({
    required this.bullets,
    required this.clockMs,
    required this.laneH,
  });

  final List<_Bullet> bullets;
  final double clockMs;
  final double laneH;

  @override
  void paint(Canvas canvas, Size size) {
    for (final b in bullets) {
      final x = size.width - (clockMs - b.born) / 1000.0 * b.speed;
      if (x > size.width + b.width || x + b.width < 0) continue;
      b.painter.paint(canvas, Offset(x, 8 + b.lane * laneH));
    }
  }

  @override
  bool shouldRepaint(_DanmakuPainter old) => true;
}