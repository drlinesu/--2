import "dart:convert";
import "dart:io";
import "dart:typed_data";

import "package:dio/dio.dart";

import "local_store.dart";

/// 一条弹幕
class DanmakuItem {
  const DanmakuItem({
    required this.t,
    required this.text,
    this.color = 0xFFFFFF,
    this.size = 25,
    this.mode = 1,
  });

  /// 出现时间 (秒)
  final double t;
  final String text;

  /// RGB 颜色 (0xRRGGBB)
  final int color;

  /// 字号 (B站原始 25 为基准)
  final int size;

  /// 1 滚动 / 4 底部 / 5 顶部
  final int mode;

  Map<String, dynamic> toJson() =>
      {"t": t, "x": text, "c": color, "s": size, "m": mode};

  factory DanmakuItem.fromJson(Map<String, dynamic> j) => DanmakuItem(
        t: (j["t"] as num?)?.toDouble() ?? 0,
        text: "${j["x"] ?? ""}",
        color: (j["c"] as num?)?.toInt() ?? 0xFFFFFF,
        size: (j["s"] as num?)?.toInt() ?? 25,
        mode: (j["m"] as num?)?.toInt() ?? 1,
      );
}

/// B站弹幕 · 移动端直连
///
/// 与电脑端同一套思路: 番剧名 -> 搜索 season_id -> 分集 cid -> 分片弹幕协议
/// (seg.so, protobuf) 全量拉取; 分片接口不通时退回旧版 XML。
/// 任一环节失败都只返回空列表, 不影响播放。
class Danmaku {
  Danmaku._();

  /// B站这些接口是 PC 端接口: 用桌面 UA 才不会被 302 到移动站/风控 412
  static const _ua =
      "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36";

  static final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 8),
    receiveTimeout: const Duration(seconds: 12),
    headers: {"User-Agent": _ua, "Referer": "https://www.bilibili.com"},
  ));

  /// 访客 Cookie (搜索接口没有 buvid 会被风控)
  static String _cookie = "";

  /// 本次会话内的结果缓存 (含空结果, 避免反复重试卡顿)
  static final Map<String, List<DanmakuItem>> _mem = {};

  static Map<String, String> get _headers =>
      {"Referer": "https://www.bilibili.com", if (_cookie.isNotEmpty) "Cookie": _cookie};

  /// 拉取某一集的弹幕 (按番剧名 + 集数)
  static Future<List<DanmakuItem>> load(String title, String ep) async {
    final t = _cleanTitle(title);
    final n = _epNumber(ep);
    if (t.isEmpty || n == null) return const [];
    final key = "$t|$n";
    final hit = _mem[key];
    if (hit != null) return hit;
    try {
      await _ensureCookie();
      final sid = await _searchSeason(t);
      if (sid == null) {
        _mem[key] = const [];
        return const [];
      }
      final cid = await _episodeCid(sid, n);
      if (cid == null) {
        _mem[key] = const [];
        return const [];
      }
      var list = await _segAll(cid);
      if (list.isEmpty) list = await _xmlAll(cid);
      list.sort((a, b) => a.t.compareTo(b.t));
      _mem[key] = list;
      return list;
    } catch (_) {
      // 网络抖动不写缓存, 下次进这一集还能重试
      return const [];
    }
  }

  // ---------------------------------------------------------------------------
  // 本机弹幕 (自己发的): 存在 dm_local, 下次进同一集还能看到
  // ---------------------------------------------------------------------------
  static const localKey = "dm_local";

  static Future<List<DanmakuItem>> localOf(String key) async {
    final rows = await LocalStore.readList(localKey);
    return [
      for (final r in rows)
        if ("${r["k"]}" == key) DanmakuItem.fromJson(r),
    ];
  }

  static Future<void> addLocal(String key, DanmakuItem item) async {
    final rows = await LocalStore.readList(localKey);
    await LocalStore.writeList(
      localKey,
      [
        {...item.toJson(), "k": key},
        ...rows,
      ].take(800).toList(),
    );
  }

  // ---------------------------------------------------------------------------
  // 内部实现
  // ---------------------------------------------------------------------------

  /// 拿访客 Cookie
  ///
  /// 搜索接口没有 buvid3 会直接返回 412 (之前的实现用手机 UA 抓首页,
  /// 会被 302 到移动站拿不到 Set-Cookie, 所以弹幕一直是空的)。
  /// 这里先用指纹接口直接要一对 buvid, 失败再退回抓首页。
  static Future<void> _ensureCookie() async {
    if (_cookie.isNotEmpty) return;
    try {
      final r = await _dio.get<String>(
        "https://api.bilibili.com/x/frontend/finger/spi",
        options: Options(responseType: ResponseType.plain),
      );
      final j = jsonDecode(r.data ?? "");
      final d = j is Map ? j["data"] : null;
      if (d is Map) {
        final b3 = "${d["b_3"] ?? ""}".trim();
        final b4 = "${d["b_4"] ?? ""}".trim();
        if (b3.isNotEmpty) {
          _cookie = b4.isEmpty ? "buvid3=$b3" : "buvid3=$b3; buvid4=$b4";
          return;
        }
      }
    } catch (_) {}
    try {
      final r = await _dio.get<String>(
        "https://www.bilibili.com/",
        options: Options(
          responseType: ResponseType.plain,
          headers: {"User-Agent": _ua, "Accept": "text/html"},
          followRedirects: true,
        ),
      );
      final raw = r.headers.map["set-cookie"] ?? const <String>[];
      final keep = <String>[];
      for (final c in raw) {
        final pair = c.split(";").first.trim();
        if (pair.startsWith("b_nut=") ||
            pair.startsWith("buvid3=") ||
            pair.startsWith("buvid4=")) {
          keep.add(pair);
        }
      }
      if (keep.isNotEmpty) _cookie = keep.join("; ");
    } catch (_) {
      // 拿不到 Cookie 也照常尝试, 部分网络环境不校验
    }
  }

  static String _cleanTitle(String s) {
    var t = s.replaceAll(RegExp(r"[\r\n\t]"), " ").trim();
    // 播放页标题形如 "番名 · 第1集", 只取番名部分
    if (t.contains("·")) t = t.split("·").first.trim();
    return t;
  }

  /// 集数: "1" / "第1集" / "01" 都归一成 1
  static int? _epNumber(String ep) {
    final m = RegExp(r"\d+(?:\.\d+)?").firstMatch(ep);
    if (m == null) return null;
    final v = double.tryParse(m.group(0)!);
    if (v == null || v <= 0) return null;
    return v.round();
  }

  static String _norm(String s) => s
      .toLowerCase()
      .replaceAll(RegExp(r"[^0-9a-z\u4e00-\u9fff]"), "");

  static String _stripTags(String s) =>
      s.replaceAll(RegExp(r"<[^>]+>"), "").replaceAll("&amp;", "&");

  /// 标题候选: 原名 / 去空格 / 去季数 / 去括号副标题 / 长标题核心词
  static List<String> _candidates(String title) {
    final out = <String>[];
    void add(String s) {
      final v = s.trim();
      if (v.isNotEmpty && !out.contains(v)) out.add(v);
    }

    add(title);
    add(title.replaceAll(RegExp(r"\s+"), ""));
    var t = title
        .replaceAll(RegExp(r"\s*第[一二三四五六七八九十0-9]+[季期部篇]\s*"), "")
        .replaceAll(RegExp(r"\s*[Ss]eason\s*\d+\s*"), "")
        .replaceAll(RegExp(r"[（(\[【][^）)\]】]*[）)\]】]"), "")
        .trim();
    add(t);
    add(t.replaceAll(RegExp(r"\s+"), ""));
    for (final seg in t.split(RegExp(r"[\s:：\-·~～/／|｜、，,。.！!？?]+"))) {
      if (seg.length >= 4) add(seg);
    }
    return out;
  }

  static Future<Map<String, dynamic>?> _getJson(String url,
      {String referer = "https://www.bilibili.com"}) async {
    try {
      final r = await _dio.get<String>(
        url,
        options: Options(
          responseType: ResponseType.plain,
          headers: {..._headers, "Referer": referer},
        ),
      );
      final j = jsonDecode(r.data ?? "");
      return j is Map ? Map<String, dynamic>.from(j) : null;
    } catch (_) {
      return null;
    }
  }

  static Future<String?> _searchSeason(String title) async {
    final target = _norm(title);
    if (target.isEmpty) return null;
    // 精确/包含命中优先; 都命不中时留一个"前四字相同"的兜底, 别整集没弹幕
    String? loose;
    var looseScore = 0;
    for (final kw in _candidates(title)) {
      final j = await _getJson(
        "https://api.bilibili.com/x/web-interface/search/type"
        "?search_type=media_bangumi&keyword=${Uri.encodeQueryComponent(kw)}",
        referer: "https://search.bilibili.com",
      );
      final data = j?["data"];
      final raw = data is Map ? data["result"] : null;
      if (raw is! List) continue;
      String? best;
      var bestScore = 0;
      for (final it in raw.whereType<Map>()) {
        final nt = _norm(_stripTags("${it["title"] ?? ""}"));
        if (nt.isEmpty) continue;
        var sc = 0;
        if (nt == target) {
          sc = 4;
        } else if (nt.contains(target) || target.contains(nt)) {
          sc = 3;
        } else if (target.length >= 4 &&
            nt.length >= 4 &&
            (nt.contains(target.substring(0, 4)) ||
                target.contains(nt.substring(0, 4)))) {
          sc = 1;
        }
        if (sc > bestScore) {
          bestScore = sc;
          best = "${it["season_id"] ?? ""}";
        }
      }
      if (best != null && best.isNotEmpty) {
        if (bestScore >= 2) return best;
        if (bestScore > looseScore) {
          looseScore = bestScore;
          loose = best;
        }
      }
    }
    return looseScore >= 1 ? loose : null;
  }

  static Future<String?> _episodeCid(String seasonId, int ep) async {
    final j = await _getJson(
        "https://api.bilibili.com/pgc/view/web/season?season_id=$seasonId");
    final result = j?["result"];
    final eps = result is Map ? result["episodes"] : null;
    if (eps is! List) return null;
    final cand = <Map>[];
    for (final e in eps.whereType<Map>()) {
      final badge = "${e["badge"] ?? ""}".toUpperCase();
      if (badge.contains("预告") || badge.contains("PV")) continue;
      if (e["cid"] == null) continue;
      cand.add(e);
    }
    if (cand.isEmpty) return null;
    for (final e in cand) {
      if (_epNumber("${e["title"] ?? ""}") == ep) return "${e["cid"]}";
    }
    if (ep >= 1 && ep <= cand.length) return "${cand[ep - 1]["cid"]}";
    return null;
  }

  static Future<List<DanmakuItem>> _segAll(String cid) async {
    final out = <DanmakuItem>[];
    for (var seg = 1; seg <= 24; seg++) {
      List<int> raw;
      try {
        final r = await _dio.get<List<int>>(
          "https://api.bilibili.com/x/v2/dm/web/seg.so"
          "?type=1&oid=$cid&segment_index=$seg",
          options: Options(
            responseType: ResponseType.bytes,
            headers: _headers,
            validateStatus: (_) => true,
          ),
        );
        raw = r.data ?? const [];
      } catch (_) {
        break;
      }
      if (raw.isEmpty) break;
      final batch = _parseSeg(Uint8List.fromList(raw));
      if (batch.isEmpty) break;
      out.addAll(batch);
      if (out.length > 8000) break;
    }
    return out;
  }

  static Future<List<DanmakuItem>> _xmlAll(String cid) async {
    try {
      final r = await _dio.get<List<int>>(
        "https://comment.bilibili.com/$cid.xml",
        options: Options(
          responseType: ResponseType.bytes,
          headers: _headers,
          validateStatus: (_) => true,
        ),
      );
      var raw = Uint8List.fromList(r.data ?? const []);
      if (raw.isEmpty) return const [];
      if (raw[0] != 0x3C) raw = _inflate(raw); // 不是 '<' 开头 -> 被 deflate 压过
      final xml = utf8.decode(raw, allowMalformed: true);
      final re = RegExp(r'<d p="([^"]+)"[^>]*>(.*?)</d>', dotAll: true);
      final out = <DanmakuItem>[];
      for (final m in re.allMatches(xml)) {
        final p = m.group(1)!.split(",");
        if (p.length < 4) continue;
        final t = double.tryParse(p[0]);
        if (t == null) continue;
        final text = _unescape(m.group(2) ?? "").trim();
        if (text.isEmpty || text.length > 120) continue;
        out.add(DanmakuItem(
          t: t,
          text: text,
          color: int.tryParse(p[3]) ?? 0xFFFFFF,
          size: int.tryParse(p[2]) ?? 25,
          mode: int.tryParse(p[1]) ?? 1,
        ));
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  static Uint8List _inflate(Uint8List raw) {
    for (final dec in [ZLibDecoder(raw: true), ZLibDecoder()]) {
      try {
        return Uint8List.fromList(dec.convert(raw));
      } catch (_) {}
    }
    try {
      return Uint8List.fromList(gzip.decode(raw));
    } catch (_) {}
    return raw;
  }

  static String _unescape(String s) => s
      .replaceAll("&lt;", "<")
      .replaceAll("&gt;", ">")
      .replaceAll("&quot;", '"')
      .replaceAll("&apos;", "'")
      .replaceAll("&amp;", "&");

  // ---------------------------------------------------------------------------
  // protobuf 解析 (只用标准库: seg.so 返回的是二进制 DanmakuElem 列表)
  // ---------------------------------------------------------------------------
  static List<DanmakuItem> _parseSeg(Uint8List raw) {
    final out = <DanmakuItem>[];
    final c = _Pb(raw);
    while (!c.done) {
      final key = c.varint();
      if (key == null) break;
      final fn = key >> 3;
      final wt = key & 7;
      if (wt == 2) {
        final len = c.varint();
        if (len == null || c.i + len > raw.length) break;
        final sub = Uint8List.sublistView(raw, c.i, c.i + len);
        c.i += len;
        if (fn == 1) {
          final d = _parseElem(sub);
          if (d != null) out.add(d);
        }
      } else if (wt == 0) {
        if (c.varint() == null) break;
      } else if (wt == 5) {
        c.i += 4;
      } else if (wt == 1) {
        c.i += 8;
      } else {
        break;
      }
    }
    return out;
  }

  static DanmakuItem? _parseElem(Uint8List raw) {
    final c = _Pb(raw);
    var progress = 0;
    var mode = 1;
    var size = 25;
    var color = 0xFFFFFF;
    var text = "";
    while (!c.done) {
      final key = c.varint();
      if (key == null) break;
      final fn = key >> 3;
      final wt = key & 7;
      if (wt == 0) {
        final v = c.varint();
        if (v == null) break;
        if (fn == 2) {
          progress = v;
        } else if (fn == 3) {
          mode = v;
        } else if (fn == 4) {
          size = v;
        } else if (fn == 5) {
          color = v;
        }
      } else if (wt == 2) {
        final len = c.varint();
        if (len == null || c.i + len > raw.length) break;
        final b = Uint8List.sublistView(raw, c.i, c.i + len);
        c.i += len;
        if (fn == 7) text = utf8.decode(b, allowMalformed: true).trim();
      } else if (wt == 5) {
        c.i += 4;
      } else if (wt == 1) {
        c.i += 8;
      } else {
        break;
      }
    }
    if (text.isEmpty || text.length > 120) return null;
    return DanmakuItem(
      t: progress / 1000.0,
      text: text,
      color: color,
      size: size,
      mode: mode,
    );
  }
}

/// 极简 protobuf varint 读取器
class _Pb {
  _Pb(this.buf);

  final Uint8List buf;
  int i = 0;

  bool get done => i >= buf.length;

  int? varint() {
    var v = 0;
    var shift = 0;
    while (i < buf.length) {
      final b = buf[i++];
      v |= (b & 0x7F) << shift;
      if ((b & 0x80) == 0) return v;
      shift += 7;
      if (shift > 63) return null;
    }
    return null;
  }
}