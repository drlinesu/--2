import "dart:async";
import "dart:convert";
import "dart:io";
import "dart:math" as math;

import "package:flutter/foundation.dart";

/// m3u8 贴片广告剔除 (对齐电脑端 cyjs/proxy.py)
///
/// 资源站的 m3u8 常被插入 15~30 秒的广告块, 特征是:
/// · 被 `#EXT-X-DISCONTINUITY` 单独包成一块, 时长远短于正片块
/// · 分片托管在另一个域名 / 另一个目录 (`/ad/`、`adjump` 之类)
/// · 源站还会留下 `# ppvod-ad-injected v1` 这类注释直接点名
/// 还有一部分广告用 SCTE-35 的 `#EXT-X-CUE-OUT` / `#EXT-X-CUE-IN` 标出。
///
/// 手机上没法像电脑端那样整条链路走自建代理, 这里起一个只服务的回环 HTTP 服务:
/// 播放器拿 `127.0.0.1:port/hls?u=...` 当播放地址, 服务端去源站取清单、
/// 剔除广告块、把分片/密钥 URI 全部绝对化后返回; 分片本身仍由播放器直连源站,
/// 不额外占带宽也不拖慢起播。取不到清单时 302 回源, 保证"最差也能播"。
class HlsAdFilter {
  HlsAdFilter._();

  static final HlsAdFilter I = HlsAdFilter._();

  static const _ua =
      "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36";

  HttpServer? _server;
  Future<void>? _init;
  int _port = 0;

  /// 清单文本短缓存: 播放器会反复请求同一份清单做探测
  /// (时间, 文本, 本次剔除块数, 本次剔除秒数)
  final Map<String, (DateTime, String, int, double)> _cache = {};

  /// 最近一次媒体清单剔除结果 (播放页用来提示"已跳过 xx 秒广告")
  int _rmBlocks = 0;
  double _rmSecs = 0;
  static int get lastRemovedBlocks => I._rmBlocks;
  static double get lastRemovedSeconds => I._rmSecs;

  /// 是否看起来是 HLS 清单地址
  static bool looksLikeHls(String url) =>
      url.toLowerCase().contains("m3u8");

  /// 把播放地址换成回环代理地址; 非 HLS 或服务起不来时原样返回
  Future<String> wrap(String url) async {
    if (!looksLikeHls(url)) return url;
    _rmBlocks = 0;
    _rmSecs = 0;
    await _ensure();
    if (_port == 0) return url;
    return "http://127.0.0.1:$_port/hls?u=${Uri.encodeComponent(url)}";
  }

  Future<void> _ensure() {
    if (_server != null) return Future.value();
    return _init ??= _start();
  }

  Future<void> _start() async {
    try {
      final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _server = s;
      _port = s.port;
      s.listen(_handle, onError: (Object _) {});
    } catch (e) {
      debugPrint("[ad-skip] 本地代理启动失败: $e");
      _server = null;
      _init = null;
    }
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    final target = req.uri.queryParameters["u"] ?? "";
    if (target.isEmpty) {
      res.statusCode = HttpStatus.badRequest;
      await res.close();
      return;
    }
    String? body;
    try {
      body = await _playlist(target);
    } catch (_) {
      body = null;
    }
    if (body == null) {
      // 取不到/不是清单: 让播放器直接回源, 宁可留着广告也别播不出来
      res.statusCode = HttpStatus.found;
      res.headers.set(HttpHeaders.locationHeader, target);
      await res.close();
      return;
    }
    res.headers.contentType =
        ContentType("application", "vnd.apple.mpegurl", charset: "utf-8");
    res.write(body);
    await res.close();
  }

  Future<String?> _playlist(String url) async {
    final hit = _cache[url];
    if (hit != null &&
        DateTime.now().difference(hit.$1) < const Duration(seconds: 60)) {
      _rmBlocks = hit.$3;
      _rmSecs = hit.$4;
      return hit.$2;
    }
    final raw = await _get(url);
    if (raw == null) return null;
    final text = raw.trimLeft();
    if (!text.startsWith("#EXTM3U")) return null;
    final out = text.contains("#EXT-X-STREAM-INF")
        ? _rewriteMaster(text, url) // 多码率主清单: 只把子清单也接回代理
        : _rewriteMedia(text, url); // 媒体清单: 剔除广告块 + URI 绝对化
    if (_cache.length > 40) _cache.remove(_cache.keys.first);
    _cache[url] = (DateTime.now(), out, _rmBlocks, _rmSecs);
    return out;
  }

  Future<String?> _get(String url) async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final r = await c.getUrl(Uri.parse(url));
      r.headers.set(HttpHeaders.userAgentHeader, _ua);
      r.headers.set(HttpHeaders.acceptHeader, "*/*");
      // 不少片源 CDN 会校验同源 Referer, 缺了直接 403/空清单
      final o = Uri.tryParse(url);
      if (o != null && o.host.isNotEmpty) {
        r.headers.set(HttpHeaders.refererHeader, "${o.scheme}://${o.host}/");
      }
      final resp = await r.close().timeout(const Duration(seconds: 10));
      if (resp.statusCode >= 400) return null;
      final bytes = await resp.fold<List<int>>(<int>[], (a, d) => a..addAll(d));
      return utf8.decode(bytes, allowMalformed: true);
    } catch (_) {
      return null;
    } finally {
      c.close(force: true);
    }
  }

  /// 主清单: 每个子清单地址换成代理地址, 子清单里的广告才能一并剔掉
  String _rewriteMaster(String text, String base) {
    final out = <String>[];
    for (final raw in text.split(RegExp(r"\r?\n"))) {
      final ln = raw.trim();
      if (ln.isEmpty) continue;
      if (ln.startsWith("#")) {
        out.add(ln.replaceAllMapped(RegExp(r'(URI=")([^"]+)"'), (m) {
          final u = _abs(m.group(2)!, base);
          return '${m.group(1)}${_local(u)}"';
        }));
        continue;
      }
      out.add(_local(_abs(ln, base)));
    }
    return "${out.join("\n")}\n";
  }

  String _local(String abs) {
    if (_port == 0 || !looksLikeHls(abs)) return abs;
    return "http://127.0.0.1:$_port/hls?u=${Uri.encodeComponent(abs)}";
  }

  // —— 以下为 cyjs/proxy.py 同名逻辑的 Dart 版 ——

  static const _adBlockMax = 120.0; // 广告块时长上限
  static const _adBlockShort = 60.0; // 同路径短块: 需两侧都是长块才判广告
  static const _adMarkers = [
    "adjump", "/ad/", "/ads/", "/adv/", "advert", "guanggao", "adplay"
  ];
  static const _adCommentMarkers = [
    "ad-injected", "ad_injected", "ext-x-ad", "ad-insert", "advert", "ppvod-ad"
  ];

  static String _dirOf(String u) {
    try {
      final p = Uri.parse(u).path;
      final i = p.lastIndexOf("/");
      return i <= 0 ? "" : p.substring(0, i);
    } catch (_) {
      return "";
    }
  }

  /// 相对地址绝对化 (播放器读的是本地清单, 相对地址会解析到 127.0.0.1)
  static String _abs(String u, String base) {
    if (u.startsWith("http")) return u;
    if (u.startsWith("//")) {
      final s = Uri.tryParse(base)?.scheme ?? "https";
      return "$s:$u";
    }
    final b = Uri.tryParse(base);
    if (b == null || b.host.isEmpty) return u;
    final origin = "${b.scheme}://${b.authority}";
    if (u.startsWith("/")) return "$origin$u";
    final path = b.path;
    final i = path.lastIndexOf("/");
    return "$origin${i <= 0 ? "/" : path.substring(0, i + 1)}$u";
  }

  static String _dropAdComments(String text) {
    final out = <String>[];
    for (final raw in text.split(RegExp(r"\r?\n"))) {
      final s = raw.trim();
      if (s.startsWith("#") &&
          !s.startsWith("#EXT") &&
          _adCommentMarkers.any((m) => s.toLowerCase().contains(m))) {
        continue;
      }
      out.add(raw);
    }
    return "${out.join("\n")}\n";
  }

  /// 整块剔除贴片广告, 返回过滤后的清单文本 (无法判定时只清注释)
  static String _stripAdBlocks(String text, String base, [AdSkipStats? stats]) {
    final cleaned = _dropAdComments(text);
    final lines = text
        .split(RegExp(r"\r?\n"))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (lines.isEmpty) return cleaned;

    final preamble = <String>[];
    final blocks = <_Block>[];
    var cur = _Block();
    var started = false;
    var pendingAd = false;

    for (final ln in lines) {
      if (ln.startsWith("#") && !ln.startsWith("#EXT")) {
        if (_adCommentMarkers.any((m) => ln.toLowerCase().contains(m))) {
          pendingAd = true;
          continue;
        }
      }
      if (ln.startsWith("#EXT-X-DISCONTINUITY")) {
        if (started && cur.lines.isNotEmpty) {
          blocks.add(cur);
          cur = _Block(disc: true, ad: pendingAd);
          pendingAd = false;
        } else {
          cur.disc = true;
        }
        continue;
      }
      // SCTE-35 广告信号: 比时长/路径启发式更可靠
      if (ln.startsWith("#EXT-X-CUE-IN")) {
        if (started && cur.lines.isNotEmpty) {
          cur.ad = true;
          blocks.add(cur);
        }
        cur = _Block(disc: true);
        pendingAd = false;
        continue;
      }
      if (ln.startsWith("#EXT-X-CUE-OUT") &&
          !ln.startsWith("#EXT-X-CUE-OUT-CONT")) {
        if (started && cur.lines.isNotEmpty) blocks.add(cur);
        cur = _Block(disc: true, ad: true)..lines.add(ln);
        pendingAd = false;
        continue;
      }
      // 首个 #EXTINF 也算分块起点, 否则首块时长会算成 0 (影响短块判定)
      if (!started && (!ln.startsWith("#") || ln.startsWith("#EXTINF"))) {
        started = true;
      }
      if (!started) {
        preamble.add(ln);
        continue;
      }
      cur.lines.add(ln);
      if (ln.startsWith("#EXTINF:")) {
        final v = ln.substring(ln.indexOf(":") + 1).split(",").first;
        cur.dur += double.tryParse(v.trim()) ?? 0;
      } else if (!ln.startsWith("#")) {
        cur.segs.add(_abs(ln, base));
      }
    }
    if (started && cur.lines.isNotEmpty) blocks.add(cur);
    if (blocks.length < 2) return cleaned;

    final durs = blocks.map((b) => b.dur).toList();
    if (durs.reduce(math.max) < 120) return cleaned; // 整条都很短, 不做判定

    final counter = <String, int>{};
    for (final b in blocks) {
      for (final u in b.segs) {
        final d = _dirOf(u);
        counter[d] = (counter[d] ?? 0) + 1;
      }
    }
    if (counter.isEmpty) return cleaned;
    final dom = counter.entries.reduce((a, b) => b.value > a.value ? b : a).key;

    final ad = List<bool>.filled(blocks.length, false);
    for (var i = 0; i < blocks.length; i++) {
      final b = blocks[i];
      if (b.ad) ad[i] = true;
      final d = b.dur;
      if (d <= 0 || b.segs.isEmpty || d > _adBlockMax) continue;
      final path = _dirOf(b.segs.first).toLowerCase();
      final marked = _adMarkers.any(path.contains);
      final diff = path != dom;
      final prevD = i > 0 ? durs[i - 1] : 0.0;
      final nextD = i + 1 < durs.length ? durs[i + 1] : 0.0;
      final surrounded = d <= _adBlockShort && prevD >= d * 3 && nextD >= d * 3;
      if (marked || diff || surrounded) ad[i] = true;
    }
    if (!ad.any((e) => e) || ad.every((e) => e)) return cleaned;

    final out = <String>[...preamble];
    var removed = 0;
    var removedDur = 0.0;
    var prevKept = false, prevAd = false;
    for (var i = 0; i < blocks.length; i++) {
      if (ad[i]) {
        removed++;
        removedDur += blocks[i].dur;
        prevAd = true;
        continue;
      }
      if (prevKept && blocks[i].disc && !prevAd) out.add("#EXT-X-DISCONTINUITY");
      out.addAll(blocks[i].lines);
      prevKept = true;
      prevAd = false;
    }
    if (removed > 0) {
      debugPrint("[ad-skip] 剔除广告块 $removed 个, 约 ${removedDur.toStringAsFixed(1)} 秒");
      stats?.blocks = removed;
      stats?.secs = removedDur;
    }
    return "${out.join("\n")}\n";
  }

  /// 广告分片: 正片集中在主域名, 广告分片托管在独立域名
  ///
  /// 仅在样本 >= 6 且主域名占比 >= 60% 时启用, 不误伤单域名或均衡 CDN 的流。
  static Set<String> _adDropUrls(String text, String base) {
    final segs = <String>[];
    for (final raw in text.split(RegExp(r"\r?\n"))) {
      final ln = raw.trim();
      if (ln.isEmpty || ln.startsWith("#") || looksLikeHls(ln)) continue;
      segs.add(_abs(ln, base));
    }
    if (segs.length < 6) return const {};
    final hosts = <String, int>{};
    for (final s in segs) {
      final h = (Uri.tryParse(s)?.host ?? "").toLowerCase();
      if (h.isEmpty) continue;
      hosts[h] = (hosts[h] ?? 0) + 1;
    }
    if (hosts.length < 2) return const {};
    final top = hosts.entries.reduce((a, b) => b.value > a.value ? b : a);
    if (top.value < segs.length * 0.6) return const {};
    final drop = <String>{
      for (final s in segs)
        if ((Uri.tryParse(s)?.host ?? "").toLowerCase() != top.key) s
    };
    if (drop.isNotEmpty) {
      debugPrint("[ad-skip] 跳过广告分片 ${drop.length}/${segs.length} 段");
    }
    return drop;
  }

  /// 对外: 媒体清单剔除广告 + 全部 URI 绝对化
  static String rewriteM3u8(String text, String base, [AdSkipStats? stats]) {
    final stripped = _stripAdBlocks(text, base, stats);
    final drops = _adDropUrls(stripped, base);
    final out = <String>[];
    for (final raw in stripped.split(RegExp(r"\r?\n"))) {
      final ln = raw.trim();
      if (ln.isEmpty) continue;
      if (ln.startsWith("#")) {
        out.add(ln.replaceAllMapped(RegExp(r'(URI=")([^"]+)"'), (m) {
          return '${m.group(1)}${_abs(m.group(2)!, base)}"';
        }));
        continue;
      }
      final abs = _abs(ln, base);
      if (drops.contains(abs)) {
        // 连同对应时长标签一起剔除
        if (out.isNotEmpty && out.last.startsWith("#EXTINF")) out.removeLast();
        continue;
      }
      out.add(abs);
    }
    return "${out.join("\n")}\n";
  }

  /// 媒体清单走这里, 顺带记下本次剔除量, 供播放页提示
  String _rewriteMedia(String text, String base) {
    final st = AdSkipStats();
    final out = rewriteM3u8(text, base, st);
    _rmBlocks = st.blocks;
    _rmSecs = st.secs;
    return out;
  }
}

/// 一次清单改写的剔除统计 (块数 / 秒数)
class AdSkipStats {
  int blocks = 0;
  double secs = 0;
}

class _Block {
  _Block({this.disc = false, this.ad = false});

  final List<String> lines = [];
  final List<String> segs = [];
  double dur = 0;
  bool disc;
  bool ad;
}