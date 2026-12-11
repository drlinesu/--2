import "dart:convert";

import "package:dio/dio.dart";

import "bangumi.dart";
import "package:flutter/foundation.dart" show compute;

/// 把 JSON 文本解到后台 isolate
///
/// 首页/季度表一次要解 1MB 左右的响应 (里面还塞着整季播放地址),
/// 在主 isolate 上解会让动画直接掉帧, 所以统一丢到 compute 里做。
Map<String, dynamic> _decodeJsonBody(String text) {
  final v = jsonDecode(text);
  if (v is Map) return Map<String, dynamic>.from(v);
  return const <String, dynamic>{};
}

/// 移动版直连数据层 (不依赖电脑端 Python 后端)
///
/// 电脑端的 /api/anime/* 是 Python 抓 AGE + maccms 的聚合层;
/// 手机上直接走 maccms 资源站的公开 JSON 接口, 把同样的数据结构在 Dart 里拼出来,
/// 页面代码无需改动 (ApiClient 内部把 /api/anime/* 路由到这里)。
///
/// 关键点: maccms 的 `ac=list` 只返回标题/备注, 没有封面和年份,
/// 所以列表一律用 `ac=detail` 取 (单集播放地址一起带回, 体积约 80-110KB/页),
/// 分类 id 也按各站自己 class 表动态解析 (非凡与红牛的动漫分类 id 并不相同)。
class VodChannel {
  const VodChannel({required this.name, required this.api, this.mirrors = const []});

  final String name;
  final String api;
  final List<String> mirrors;
}

/// 一条番剧条目 (统一结构, 供 Anime.fromJson 消费)
class VodItem {
  const VodItem({
    required this.ch,
    required this.vodId,
    required this.title,
    this.cover = "",
    this.remarks = "",
    this.typeName = "",
    this.className = "",
    this.year = "",
    this.area = "",
    this.intro = "",
    this.updatedAt = "",
    this.pubdate = "",
    this.score = 0,
    this.hits = 0,
    this.tags = const [],
    this.tier = "",
  });

  final int ch;
  final String vodId;
  final String title;
  final String cover;
  final String remarks;

  /// 站点一级分类 (日韩动漫 / 国产动漫 ...), 个别片源为空
  final String typeName;

  /// 片源的 vod_class (动作,动画,家庭), 用来补全缺失的类型
  final String className;
  final String year;
  final String area;
  final String intro;
  final String updatedAt;

  /// 首播日期 (YYYY-MM-DD), 部分片源为空
  final String pubdate;

  /// 豆瓣评分, 无则 0 (站点自评分 vod_score 多为固定假分, 不采用)
  final double score;

  /// 站点播放量 (maccms 的 vod_hits), 分类「热门」用它排序
  final int hits;

  /// 题材标签 (热血/恋爱/校园…)
  ///
  /// 资源站的 vod_class 大多为空, 分类页要按题材筛就得自己打标:
  /// 标题 + 简介 + 站点分类里命中关键词就记一个标签, 最多 4 个。
  final List<String> tags;

  /// 编辑精选分层名, 非精选为空
  final String tier;

  String get id => "c$ch:$vodId";

  /// 类型文案: 一级分类 + vod_class 合并, 去重后最多 3 个
  String get typeText {
    final out = <String>[];
    for (final src in [typeName, className]) {
      for (final p in src.split(RegExp(r"[,，/、|]"))) {
        final v = p.trim();
        if (v.isEmpty || out.contains(v) || out.length >= 3) continue;
        out.add(v);
      }
    }
    return out.join(",");
  }

  /// 首播日, 解析失败为 null
  DateTime? get airDate => _dateOf(pubdate);

  /// 1=周一 … 7=周日, 0=日期未知
  int get weekday => airDate?.weekday ?? 0;

  /// 卡面用的「10-05」
  String get airText {
    final d = airDate;
    if (d == null) return "";
    final m = d.month < 10 ? "0${d.month}" : "${d.month}";
    final day = d.day < 10 ? "0${d.day}" : "${d.day}";
    return "$m-$day";
  }

  static DateTime? _dateOf(String s) {
    final m = RegExp(r"(20\d{2})[-/.](\d{1,2})[-/.](\d{1,2})").firstMatch(s);
    if (m == null) return null;
    final y = int.parse(m.group(1)!);
    final mo = int.parse(m.group(2)!);
    final d = int.parse(m.group(3)!);
    if (mo < 1 || mo > 12 || d < 1 || d > 31) return null;
    return DateTime(y, mo, d);
  }

  VodItem withTier(String t) => VodItem(
        ch: ch,
        vodId: vodId,
        title: title,
        cover: cover,
        remarks: remarks,
        typeName: typeName,
        className: className,
        year: year,
        area: area,
        intro: intro,
        updatedAt: updatedAt,
        pubdate: pubdate,
        score: score,
        hits: hits,
        tags: tags,
        tier: t,
      );

  Map<String, dynamic> toJson() => {
        "id": id,
        "title": title,
        "cover": cover,
        "ep": remarks,
        "remark": remarks,
        "types": typeText.isNotEmpty ? typeText : tags.take(2).join(","),
        "tags": tags,
        "year": year,
        "region": area,
        "desc": intro,
        "updated_at": updatedAt,
        "pubdate": pubdate,
        "air": airText,
        "weekday": weekday,
        "score": score,
        "hits": hits,
        "tier": tier,
      };
}

class MobileVod {
  MobileVod._();

  static final MobileVod I = MobileVod._();

  /// 内置渠道 (与电脑端 ext.py 的 EXT_VOD_APIS 保持一致, 去掉已关停的暴风/量子)
  ///
  /// 对外统一叫「次元1~5」, 不再暴露采集站名字。
  /// 数组顺序不能动: 条目 id 里带着渠道下标 (c1:123), 换顺序会让历史/收藏对不上。
  /// "干净线路优先" 交给 _parseLines 的排序和聚合顺序控制。
  static const List<VodChannel> channels = [
    VodChannel(
      name: "次元1",
      api: "https://api.ffzyapi.com/api.php/provide/vod/",
      mirrors: ["https://ffzy5.tv/api.php/provide/vod/"],
    ),
    VodChannel(
      name: "次元2",
      api: "https://hongniuzy2.com/api.php/provide/vod/",
      mirrors: ["https://www.hongniuzy3.com/api.php/provide/vod/"],
    ),
    // 下面三家是后补的渠道: 线路更全, 同一部番常能多出 2~4 条可切换线路
    VodChannel(
      name: "次元3",
      api: "https://jyzyapi.com/api.php/provide/vod/",
    ),
    VodChannel(
      name: "次元4",
      api: "https://tyyszy.com/api.php/provide/vod/",
    ),
    VodChannel(
      name: "次元5",
      api: "https://www.mdzyapi.com/api.php/provide/vod/",
    ),
  ];

  /// 渠道"干净程度"顺序: 贴片广告少的站排前面
  ///
  /// 2026-12 实测各站真实 m3u8:
  ///   天涯 / 红牛 / 金鹰 —— 清单里没有贴片广告块
  ///   非凡 —— 每集 1 段约 19.6 秒贴片广告
  ///   魔都 —— 每集 2 段约 17.6 秒, 广告分片还托管在另一个域名
  /// 首页、跨站线路聚合、默认线路都按这个顺序优先, 让"打开就能看正片"。
  static const List<int> _cleanOrder = [3, 1, 2, 0, 4];

  /// 渠道干净度排名 (越小越干净), 未知渠道排最后
  static int cleanRank(int ch) {
    final i = _cleanOrder.indexOf(ch);
    return i < 0 ? 99 : i;
  }

  /// 实测带贴片广告的渠道 (非凡 0 / 魔都 4), 线路列表用来打「含广告」标记
  static bool hasKnownAds(int ch) => ch == 0 || ch == 4;

  /// 明显带广告/推广的线路特征 (贴片广告源常用这些文件名)
  static const _adMarks = ["ad.", "ads.", "advert", "guanggao", "gg.mp4", "promo"];

  static bool _adishUrl(String u) {
    final s = u.toLowerCase();
    return _adMarks.any(s.contains);
  }

  static const _ua =
      "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36";

  final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 8),
    receiveTimeout: const Duration(seconds: 20),
    headers: const {"User-Agent": _ua, "Accept": "application/json,*/*"},
    responseType: ResponseType.json,
  ));

  /// 各渠道的动漫分类缓存 [id, name]
  final Map<int, List<List<String>>> _typesCache = {};

  /// 动漫类分类关键词 (资源站是影视综合站, 只保留动漫条目)
  static const _animeKeys = [
    "动漫", "动画", "新番", "日漫", "番剧", "剧场版", "OVA", "国漫", "泡面番"
  ];

  static const _adultKeys = ["里番", "伦理", "福利"];

  static bool _isAnimeType(String t) {
    final n = t.toLowerCase();
    // 擦边/里番分类直接排除, 不进入分类表也不进列表
    if (_adultKeys.any(n.contains)) return false;
    return _animeKeys.any((k) => n.contains(k.toLowerCase()));
  }

  Map<String, dynamic> _ok(dynamic data) => {"ok": true, "data": data};

  /// 请求某渠道 (失败自动切镜像)
  ///
  /// 响应按纯文本拿, JSON 解码丢到后台 isolate: 一页 detail 约 100KB,
  /// 5 个渠道并发就是 0.5MB+, 在主 isolate 解会让首屏动画卡住。
  Future<Map<String, dynamic>> _getJson(VodChannel ch, Map<String, String> q) async {
    Object? lastErr;
    for (final base in [ch.api, ...ch.mirrors]) {
      try {
        final r = await _dio.get(
          base,
          queryParameters: q,
          options: Options(responseType: ResponseType.plain),
        );
        final data = r.data;
        final text = data is String ? data : jsonEncode(data);
        final t = text.trim();
        if (t.startsWith("{") || t.startsWith("[")) {
          final decoded = await compute(_decodeJsonBody, text);
          if (decoded.isNotEmpty) return decoded;
        } else if (data is Map) {
          return Map<String, dynamic>.from(data);
        }
        lastErr = "响应格式异常";
      } catch (e) {
        lastErr = e;
      }
    }
    throw Exception("${ch.name} 不可用: $lastErr");
  }

  /// 片源常把中日文名拼在一起 (「超巡！超条前辈 超巡！超条先輩」), 去掉重复的那半
  static String _dedupeTitle(String s) {
    final parts =
        s.split(RegExp(r"\s+")).where((e) => e.trim().isNotEmpty).toList();
    if (parts.length < 2) return s;
    final head = parts.first;
    final tail = parts.sublist(1).join(" ");
    final a = _normTitle(head), b = _normTitle(tail);
    if (a.length < 3 || b.length < 3) return s;
    var same = a == b || a.contains(b) || b.contains(a);
    if (!same && a.length == b.length) {
      // 简繁/异体字只差一两个字也算重复
      var diff = 0;
      for (var i = 0; i < a.length && diff <= 2; i++) {
        if (a[i] != b[i]) diff++;
      }
      same = diff <= 2;
    }
    if (!same) return s;
    return head.length <= tail.length ? head : tail;
  }

  /// 把 maccms 条目转成统一条目
  VodItem? _toItem(int ch, Map m) {
    final name = "${m["vod_name"] ?? ""}".trim();
    if (name.isEmpty) return null;
    final typeName = "${m["type_name"] ?? ""}".trim();
    final pic = "${m["vod_pic"] ?? ""}".trim();
    final db = double.tryParse("${m["vod_douban_score"] ?? ""}") ?? 0;
    return VodItem(
      ch: ch,
      vodId: "${m["vod_id"] ?? ""}",
      title: _dedupeTitle(_clean(name)),
      cover: pic.startsWith("http") ? pic : "",
      remarks: _clean("${m["vod_remarks"] ?? ""}"),
      typeName: _clean(typeName),
      className: _clean("${m["vod_class"] ?? ""}"),
      year: _clean("${m["vod_year"] ?? ""}"),
      area: _clean("${m["vod_area"] ?? ""}"),
      intro: _clean("${m["vod_blurb"] ?? m["vod_content"] ?? ""}"),
      updatedAt: "${m["vod_time"] ?? ""}",
      pubdate: _clean("${m["vod_pubdate"] ?? ""}"),
      score: db > 0 ? db : 0,
      hits: int.tryParse("${m["vod_hits"] ?? 0}") ?? 0,
      tags: _tagsOf(
        name,
        _clean("${m["vod_blurb"] ?? m["vod_content"] ?? ""}"),
        typeName,
        _clean("${m["vod_class"] ?? ""}"),
      ),
    );
  }

  /// 去掉季数/年份后的短名: 「进击的巨人 第三季」→「进击的巨人」
  static String _shortKw(String s) {
    var t = s
        .replaceAll(RegExp(r"第\s*[0-9一二三四五六七八九十]+\s*[季期部篇]"), "")
        .replaceAll(RegExp(r"[（(【\[]?\s*[Ss]eason\s*\d+\s*[)）】\]]?"), "")
        .replaceAll(RegExp(r"[（(【\[]?\s*(19|20)\d{2}\s*[)）】\]]?"), "")
        .replaceAll(RegExp(r"\s+"), "")
        .trim();
    // 短名太短容易误命中, 不足 3 个字就不用了
    return t.length >= 3 ? t : "";
  }

  static String _clean(String s) => s
      // 二级转义: 源站简介里常见 "&amp;nbsp;", 先还原一层实体再统一清掉
      .replaceAll("&amp;", "&")
      .replaceAll(RegExp(r"&#\d+;"), " ")
      .replaceAll(RegExp(r"&[a-zA-Z]+;"), " ")
      .replaceAll(RegExp(r"<[^>]+>"), " ")
      // 清掉残留的实体名 (如 "&nbsp;" 被二次编码后变成裸 "nbsp;")
      .replaceAll(RegExp(r"\b(?:nbsp|amp|quot|ldquo|rdquo|hellip|mdash|middot|times);"),
          " ")
      .replaceAll(RegExp(r"\s+"), " ")
      .trim();

  /// 某渠道的动漫分类表 (取一次 class 字段后缓存)
  Future<List<List<String>>> _typesOf(int i) async {
    final hit = _typesCache[i];
    if (hit != null) return hit;
    final rows = <List<String>>[];
    try {
      final j = await _getJson(channels[i], {"ac": "list", "pg": "1"});
      for (final c in ((j["class"] as List?) ?? const []).whereType<Map>()) {
        final id = "${c["type_id"] ?? ""}";
        final nm = _clean("${c["type_name"] ?? ""}");
        if (id.isEmpty || nm.isEmpty || !_isAnimeType(nm)) continue;
        rows.add([id, nm]);
      }
    } catch (_) {}
    _typesCache[i] = rows;
    return rows;
  }

  /// 各站动漫分类的「主分类」: 优先日韩/日本动漫, 其次国产/中国动漫, 再兜底第一个
  String? _mainTypeId(List<List<String>> types) {
    if (types.isEmpty) return null;
    for (final kw in ["日韩动漫", "日本动漫", "国产动漫", "中国动漫", "国漫"]) {
      for (final t in types) {
        if (t[1].contains(kw)) return t[0];
      }
    }
    return types.first[0];
  }

  /// 首页取两个分类: 日韩/日本 + 国产/中国, 让首页既有新番也有国漫
  List<String> _homeTypeIds(List<List<String>> types) {
    final out = <String>[];
    for (final kw in ["日韩动漫", "日本动漫", "国产动漫", "中国动漫"]) {
      for (final t in types) {
        if (t[1].contains(kw) && !out.contains(t[0])) {
          out.add(t[0]);
          break;
        }
      }
      if (out.length >= 2) break;
    }
    if (out.isEmpty) {
      final m = _mainTypeId(types);
      if (m != null) out.add(m);
    }
    return out;
  }

  /// 按分类取一页 (带封面/年份/播放地址); 返回 (条目, 总页数)
  ///
  /// [light] 为 true 时走 `ac=list`: 一页只有 6KB, 是 `ac=detail` 的 1/20
  /// (detail 会把每集播放地址一起带回)。首页先用它把内容铺出来,
  /// 缺封面的条目再由 [_fillCovers] 批量补, 和 PC 端 ch_home 的做法一致。
  Future<(List<VodItem>, int)> _page(
    int i,
    int page, {
    String? typeId,
    String order = "time",
    bool light = false,
  }) async {
    final q = <String, String>{
      "ac": light ? "list" : "detail",
      "pg": "$page",
      "order": order,
    };
    if (typeId != null && typeId.isNotEmpty) q["t"] = typeId;
    final j = await _getJson(channels[i], q);
    final pageCount = int.tryParse("${j["pagecount"] ?? 1}") ?? 1;
    final items = [
      for (final m in ((j["list"] as List?) ?? const []).whereType<Map>())
        if (_toItem(i, m) case final it?) it
    ];
    return (items, pageCount);
  }

  /// 批量补封面: `ac=list` 不带 vod_pic, 用一次 `ac=detail&ids=` 补齐
  ///
  /// 只补前 [max] 条 (首屏可见的部分), 和 PC 端 vodch.py 的 _fill_covers 一致;
  /// 没补到的条目保持空封面, 卡面会显示占位图, 不影响进入详情后取完整数据。
  Future<List<VodItem>> _fillCovers(int i, List<VodItem> items,
      {int max = 24}) async {
    final miss = items.where((e) => e.cover.isEmpty).take(max).toList();
    if (miss.isEmpty) return items;
    try {
      final j = await _getJson(channels[i], {
        "ac": "detail",
        "ids": miss.map((e) => e.vodId).join(","),
      });
      final fresh = <String, VodItem>{};
      for (final m in ((j["list"] as List?) ?? const []).whereType<Map>()) {
        final it = _toItem(i, m);
        if (it != null && it.cover.isNotEmpty) fresh[it.vodId] = it;
      }
      if (fresh.isEmpty) return items;
      return [
        for (final e in items)
          if (fresh[e.vodId] case final f?) f else e
      ];
    } catch (_) {
      return items;
    }
  }

  /// 交错合并多路结果, 避免整屏都是同一个源
  List<VodItem> _interleave(List<List<VodItem>> pages) {
    final out = <VodItem>[];
    final maxLen = pages.fold<int>(0, (m, b) => b.length > m ? b.length : m);
    for (var k = 0; k < maxLen; k++) {
      for (final p in pages) {
        if (k < p.length) out.add(p[k]);
      }
    }
    return out;
  }

  /// 详情 (带回 vod_play_from / vod_play_url)
  Future<Map<String, dynamic>> _detailRaw(String vodId, int chIndex) async {
    final ch = channels[chIndex];
    final j = await _getJson(ch, {"ac": "detail", "ids": vodId});
    final list = (j["list"] as List?) ?? const [];
    if (list.isEmpty) throw Exception("该片源暂无此条目");
    return Map<String, dynamic>.from(list.first as Map);
  }

  /// 解析 vod_play_url → 线路结构 (能直链播放的线路排前面)
  List<Map<String, dynamic>> _parseLines(Map raw) {
    final froms = "${raw["vod_play_from"] ?? ""}".split(r"$$$");
    final urls = "${raw["vod_play_url"] ?? ""}".split(r"$$$");
    final lines = <Map<String, dynamic>>[];
    final n = froms.length > urls.length ? froms.length : urls.length;
    for (var i = 0; i < n; i++) {
      final name = (i < froms.length ? froms[i].trim() : "").isEmpty
          ? "线路${i + 1}"
          : froms[i].trim();
      final seg = i < urls.length ? urls[i] : "";
      final eps = <Map<String, dynamic>>[];
      for (final part in seg.split("#")) {
        final s = part.trim();
        if (s.isEmpty || !s.contains(r"$")) continue;
        final idx = s.indexOf(r"$");
        final nm = s.substring(0, idx).trim();
        final url = s.substring(idx + 1).trim();
        if (nm.isEmpty || url.isEmpty) continue;
        eps.add({"ep": url, "name": _clean(nm)});
      }
      if (eps.isNotEmpty) lines.add({"line": "x$i", "name": name, "episodes": eps});
    }
    // 直链 (m3u8/mp4) 的线路优先, 分享页那种需要二次解析的排后面;
    // 带广告特征的直链再往后放, 让"干净且能直连"的线路排在第一个
    bool direct(Map<String, dynamic> l) {
      final eps = (l["episodes"] as List?) ?? const [];
      if (eps.isEmpty) return false;
      final u = "${(eps.first as Map)["ep"] ?? ""}".toLowerCase();
      return u.contains(".m3u8") || u.contains(".mp4");
    }

    bool adLine(Map<String, dynamic> l) {
      final eps = (l["episodes"] as List?) ?? const [];
      return eps.whereType<Map>().any((e) => _adishUrl("${e["ep"] ?? ""}"));
    }

    final clean = lines.where((l) => direct(l) && !adLine(l)).toList();
    final ads = lines.where((l) => direct(l) && adLine(l)).toList();
    final rest = lines.where((l) => !direct(l)).toList();
    return [...clean, ...ads, ...rest];
  }

  // ---------------------------------------------------------------------------
  // 对外: 模拟电脑端 /api/anime/* 的返回结构
  // ---------------------------------------------------------------------------

  /// 跨渠道/跨页去重: 按归一化标题, 保留先出现的那条 (缺封面时让位给有封面的)
  List<VodItem> _dedupe(List<VodItem> list) {
    final pos = <String, int>{};
    final out = <VodItem>[];
    for (final e in list) {
      final k = _normTitle(e.title);
      if (k.isEmpty) continue;
      final hit = pos[k];
      if (hit == null) {
        pos[k] = out.length;
        out.add(e);
      } else if (out[hit].cover.isEmpty && e.cover.isNotEmpty) {
        out[hit] = e;
      }
    }
    return out;
  }

  /// 各站动漫分类表合并 (分类 id 只在自家站有效, 对外统一用分类名)
  Future<List<List<String>>> _allTypes() async {
    final hit = _allTypesCache;
    if (hit != null) return hit;
    final rows = <List<String>>[];
    final seen = <String>{};
    for (final t in await Future.wait(
        [for (var i = 0; i < channels.length; i++) _typesOf(i)])) {
      for (final r in t) {
        if (seen.add(r[1])) rows.add(r);
      }
    }
    if (rows.isNotEmpty) _allTypesCache = rows;
    return rows;
  }

  List<List<String>>? _allTypesCache;

  /// 动漫条目: 一级分类或 vod_class 命中动漫关键词
  bool _animeish(VodItem e) =>
      _isAnimeType(e.typeName) || _isAnimeType(e.className);

  /// 擦边/里番 (分类或标题命中即排除)
  bool _adultish(VodItem e) {
    final t = "${e.typeName} ${e.className} ${e.title}".toLowerCase();
    return _adultKeys.any(t.contains);
  }

  /// 转 json, 类型为空时用抓取时的分类名兜底 (修复「没有类型」的番)
  Map<String, dynamic> _json(VodItem e, [String fallbackType = ""]) {
    final j = e.toJson();
    // 卡面优先展示题材标签 (热血/恋爱/校园), 站点分类 (日韩动漫) 只做兜底,
    // 这样分类页一眼能看出这部番为什么出现在当前题材下
    if (e.tags.isNotEmpty) {
      j["types"] = e.tags.take(3).join(",");
    } else if (fallbackType.isNotEmpty && "${j["types"]}".isEmpty) {
      j["types"] = fallbackType;
    }
    return j;
  }

  Future<Map<String, dynamic>> home() async {
    final jobs = <Future<List<VodItem>>>[];
    // 按干净度顺序抓取, 交错合并后首屏优先出现无贴片广告的站
    for (final i in _cleanOrder) {
      jobs.add(() async {
        final types = await _typesOf(i);
        final ids = _homeTypeIds(types);
        // 首页只要「各站最新一页」: 单分类 + ac=list, 请求体从 ~100KB 降到 ~6KB
        final t = ids.isEmpty ? null : ids.first;
        final items = await _page(i, 1, typeId: t, light: true)
            .then((r) => r.$1)
            .catchError((_) => <VodItem>[]);
        return items;
      }());
    }
    final pages = await Future.wait(jobs.map((j) => j.timeout(
          const Duration(milliseconds: 2200),
          // 单个片源超时就先不等它, 下次打开命中缓存后再补全
          onTimeout: () => <VodItem>[],
        )));
    var merged = _dedupe(
      _interleave(pages)
          .where((e) => !_adultish(e))
          .where((e) => _animeish(e) || "${e.typeName}${e.className}".isEmpty)
          .toList(),
    );
    // list 接口不带封面: 按片源分组批量补前 24 条, 首屏与横排才有图
    final byCh = <int, List<VodItem>>{};
    for (final e in merged.take(60)) {
      byCh.putIfAbsent(e.ch, () => []).add(e);
    }
    final filled = <String, VodItem>{};
    await Future.wait(byCh.entries.map((kv) async {
      final rows = await _fillCovers(kv.key, kv.value);
      for (final e in rows) {
        filled[e.id] = e;
      }
    }));
    merged = [for (final e in merged) filled[e.id] ?? e];
    return {"list": merged.take(60).map((e) => _json(e)).toList()};
  }

  /// 常见分类: 资源站只有「日韩动漫/国产动漫」这种大类, 没有热血/机战这些标签,
/// 所以按关键词在标题+类型+简介里自己筛一遍, 让分类页有大家熟悉的题材入口。
  static const Map<String, List<String>> commonGenres = {
    "热血": ["热血", "战斗", "格斗", "少年", "冒险"],
    "冒险": ["冒险", "探险", "旅程", "奇幻"],
    "奇幻": ["奇幻", "魔法", "异世界", "幻想", "魔幻"],
    "科幻": ["科幻", "未来", "宇宙", "机甲", "赛博"],
    "机战": ["机战", "机甲", "机器人", "高达"],
    "恋爱": ["恋爱", "爱情", "告白", "少女", "乙女"],
    "搞笑": ["搞笑", "喜剧", "幽默", "沙雕"],
    "日常": ["日常", "生活", "温馨", "治愈"],
    "悬疑": ["悬疑", "推理", "侦探", "惊悚", "犯罪", "谜"],
    "治愈": ["治愈", "温馨", "亲情", "日常"],
    "运动": ["运动", "竞技", "篮球", "足球", "排球", "网球", "棒球"],
    "音乐": ["音乐", "乐队", "偶像", "歌唱", "演奏"],
    "校园": ["校园", "学园", "学生", "青春", "社团"],
    "战斗": ["战斗", "热血", "格斗", "战争", "对决"],
    "异世界": ["异世界", "转生", "穿越", "异界", "勇者"],
    "后宫": ["后宫", "修罗场", "多角", "婚约"],
    "美食": ["美食", "料理", "厨师", "食堂", "咖啡"],
  };

  static List<List<String>> get _commonRows =>
      [for (final k in commonGenres.keys) [k, k]];

  /// 题材标签规则: 标题/简介/站点分类里命中关键词就算一个标签
  ///
  /// 资源站的 vod_class 基本是空的, 分类页按题材筛一直筛不出东西,
  /// 所以进库时就把标签打上, 筛选直接用标签, 不再依赖站点分类。
  static const Map<String, List<String>> _tagRules = {
    "热血": ["热血", "战斗", "格斗", "对决", "决战", "觉醒", "少年", "拳"],
    "冒险": ["冒险", "旅程", "探索", "异世界", "转生", "穿越", "魔物", "勇者", "迷宫"],
    "奇幻": ["奇幻", "魔法", "魔女", "精灵", "幻想", "魔剑", "咒", "龙", "异世界"],
    "科幻": ["科幻", "未来", "宇宙", "机甲", "机器人", "赛博", "星际", "空间", "太空"],
    "机战": ["机甲", "高达", "机器人", "战机", "战舰", "兵器"],
    "恋爱": ["恋爱", "爱情", "告白", "恋", "女友", "男友", "婚约", "心动", "青梅竹马", "同居"],
    "搞笑": ["搞笑", "喜剧", "沙雕", "吐槽", "无厘头", "欢乐", "爆笑"],
    "日常": ["日常", "生活", "治愈", "温馨", "悠闲", "慢活", "旅馆"],
    "悬疑": ["悬疑", "推理", "侦探", "谜", "事件", "杀人", "犯罪", "真相", "诡异"],
    "治愈": ["治愈", "温馨", "亲情", "温暖", "田园", "咖啡"],
    "运动": ["运动", "篮球", "足球", "排球", "网球", "棒球", "游泳", "田径", "拳击", "赛跑", "滑板"],
    "音乐": ["音乐", "乐队", "偶像", "歌唱", "演奏", "钢琴", "吉他", "演出"],
    "校园": ["校园", "学园", "学生", "青春", "社团", "高校", "转校", "同班"],
    "战斗": ["战斗", "战争", "军", "战争", "厮杀"],
    "异世界": ["异世界", "转生", "穿越", "异界", "勇者", "魔王", "召唤"],
    "后宫": ["后宫", "修罗场", "婚约", "多角", "同居"],
    "美食": ["美食", "料理", "厨师", "食堂", "美食家", "咖啡"],
    "剧场版": ["剧场版", "电影版", "总集篇"],
  };

  /// 打标签: 最多 4 个, 按规则表顺序
  static List<String> _tagsOf(
      String title, String intro, String typeName, String className) {
    final t = "$title ${intro.length > 220 ? intro.substring(0, 220) : intro} "
            "$typeName $className"
        .toLowerCase();
    final out = <String>[];
    for (final e in _tagRules.entries) {
      if (out.length >= 4) break;
      if (e.value.any((k) => t.contains(k))) out.add(e.key);
    }
    return out;
  }

  static bool _hitGenre(VodItem e, List<String> kws) {
    // 先看打好的标签 (最准), 再看标题/分类/简介原文
    if (e.tags.any((t) => kws.contains(t))) return true;
    final t =
        "${e.title} ${e.typeName} ${e.className} ${e.tags.join(" ")} ${e.intro}"
            .toLowerCase();
    return kws.any((k) => t.contains(k.toLowerCase()));
  }

  /// 更新时间归一化成可比较的字符串 (个别站点给的是 10 位时间戳)
  static String _timeKey(VodItem e) {
    final s = e.updatedAt.trim();
    if (RegExp(r"^\d{10}$").hasMatch(s)) {
      final d = DateTime.fromMillisecondsSinceEpoch(int.parse(s) * 1000);
      return d.toIso8601String();
    }
    return s;
  }

  /// 按「最新 / 热门」本地重排
  ///
  /// 资源站的 order 参数并不可靠 (部分 ac=detail 直接忽略), 多个片源交错后
  /// 顺序也会乱, 所以统一在这里排: 最新看更新时间, 热门看播放量再退评分。
  static void _sortByOrder(List<VodItem> list, String order) {
    list.sort((a, b) {
      if (order == "hits") {
        final h = b.hits.compareTo(a.hits);
        if (h != 0) return h;
        final s = b.score.compareTo(a.score);
        if (s != 0) return s;
      }
      return _timeKey(b).compareTo(_timeKey(a));
    });
  }

  Future<Map<String, dynamic>> catalog(int page, String genre, String order) async {
    final orderKey = (order == "hot" || order == "hits") ? "hits" : "time";
    // 分类 id 各站不同: 对外统一传分类名, 同时兼容老版本传 id
    var genreName = genre.trim();
    final allTypes = await _allTypes();
    if (genreName.isNotEmpty && RegExp(r"^\d+$").hasMatch(genreName)) {
      for (final t in allTypes) {
        if (t[0] == genreName) {
          genreName = t[1];
          break;
        }
      }
    }

    // 常见题材: 站点上没有这种分类, 用 ac=list 多抓几页后本地按关键词筛
    //
    // 旧实现用 ac=detail 只抓 3 页: 每页约 100KB (还带整季播放地址), 5 个源就是 1.5MB,
    // 慢且候选只有 ~60 条, 点「热血」常常只出零星几部, 观感就是"分类没用"。
    // ac=list 每页约 6KB 且不带播放地址, 可以多抓几页把候选铺开。
    final kws = commonGenres[genreName];
    if (kws != null) {
      final packs = await Future.wait([
        for (var i = 0; i < channels.length; i++)
          () async {
            try {
              final types = await _typesOf(i);
              final id = _mainTypeId(types);
              final rows = <VodItem>[];
              for (var p = 1; p <= 4; p++) {
                final r = await _page(i, p,
                    typeId: id, order: orderKey, light: true);
                rows.addAll(r.$1);
                if (r.$1.length < 12) break; // 该站已经到底
              }
              return rows;
            } catch (_) {
              return <VodItem>[];
            }
          }(),
      ]);
      var hit = _dedupe([for (final p in packs) ...p])
          .where((e) => !_adultish(e) && _hitGenre(e, kws))
          .toList();
      _sortByOrder(hit, orderKey);
      // ac=list 不带封面, 命中结果按片源分批补图, 免得整页都是占位灰块
      final byCh = <int, List<VodItem>>{};
      for (final e in hit.take(36)) {
        byCh.putIfAbsent(e.ch, () => []).add(e);
      }
      final filled = <String, VodItem>{};
      await Future.wait(byCh.entries.map((kv) async {
        for (final e in await _fillCovers(kv.key, kv.value)) {
          filled[e.id] = e;
        }
      }));
      hit = [for (final e in hit) filled[e.id] ?? e];
      return {
        "items": [for (final e in hit) _json(e, genreName)],
        "genres": <List<String>>[],
        "common_genres": _commonRows,
        "orders": const [
          ["time", "最新"],
          ["hot", "热门"],
        ],
        "has_more": false,
      };
    }

    final jobs = <Future<(List<VodItem>, int)>>[];
    for (var i = 0; i < channels.length; i++) {
      jobs.add(() async {
        final types = await _typesOf(i);
        String? id;
        if (genreName.isNotEmpty) {
          for (final t in types) {
            if (t[1] == genreName) {
              id = t[0];
              break;
            }
          }
          // 各站叫法不统一 (日韩动漫 / 日本动漫 / 日漫), 精确匹配不到就做包含匹配,
          // 否则选了分类只有一部分片源出结果, 看着就像"分类没生效"
          if (id == null) {
            for (final t in types) {
              if (t[1].contains(genreName) || genreName.contains(t[1])) {
                id = t[0];
                break;
              }
            }
          }
          if (id == null) return (<VodItem>[], 0); // 该站确实没有这个分类
        } else {
          id = _mainTypeId(types);
        }
        return _page(i, page, typeId: id, order: orderKey);
      }());
    }
    final res = await Future.wait(jobs);
    final items = _dedupe(_interleave([for (final r in res) r.$1])
        .where((e) => !_adultish(e))
        .toList());
    // 5 个片源交错合并后顺序是乱的, 必须本地重排, 否则「最新」和「热门」一样
    _sortByOrder(items, orderKey);
    final pageCount = res.fold<int>(0, (a, b) => b.$2 > a ? b.$2 : a);

    return {
      "items": [for (final e in items) _json(e, genreName)],
      // 类型表取全渠道合并结果, 不再是单一站点那份 (原先只取 ch0 导致很多类型缺失)
      "genres": page == 1 && genre.isEmpty ? allTypes : <List<String>>[],
      "common_genres": _commonRows,
      "orders": const [
        ["time", "最新"],
        ["hot", "热门"],
      ],
      "has_more": page < pageCount,
    };
  }

  Future<Map<String, dynamic>> detail(String id) async {
    final (ch, vodId) = _splitId(id);
    final raw = await _detailRaw(vodId, ch);
    final it = _toItem(ch, raw);
    // 线路对外只叫「次元1/次元2…」, 不再暴露采集站原始线路名
    final lines = _parseLines(raw);
    for (var k = 0; k < lines.length; k++) {
      lines[k]["name"] = "次元${k + 1}";
      // 渠道号留一份给客户端排序: 有贴片广告的站排到后面
      lines[k]["channel"] = ch;
    }
    return {
      "id": id,
      "title": it?.title ?? "",
      "cover": it?.cover ?? "",
      "region": it?.area ?? "",
      "year": it?.year ?? "",
      "status": it?.remarks ?? "",
      "types": it?.typeName ?? "",
      "intro": it?.intro ?? "",
      "intro_full": _clean("${raw["vod_content"] ?? ""}"),
      "lines": lines,
    };
  }

  /// 标题归一化: 去掉空格与标点, 只留字面, 用于跨站同名匹配
  static String _normTitle(String s) => _clean(s)
      .toLowerCase()
      .replaceAll(RegExp(r"""[\s:：·.,，。、!！?？~～'’"“”()（）\[\]【】\-—_/\\]"""), "");

  /// 榜单条目里挑一个中文名 (Bangumi 查到的 name_cn 会被放到 alt 首位)
  static String _cnTitleOf(Map<String, dynamic> t) {
    for (final a in ((t["alt"] as List?) ?? const []).whereType<String>()) {
      if (RegExp(r"[\u4e00-\u9fa5]").hasMatch(a)) return a.trim();
    }
    final native = "${t["title"] ?? ""}";
    return RegExp(r"[\u4e00-\u9fa5]").hasMatch(native) ? native : "";
  }

  static const _cnNum = {
    "一": 1, "二": 2, "三": 3, "四": 4, "五": 5,
    "六": 6, "七": 7, "八": 8, "九": 9, "十": 10,
  };

  /// 解析季数: 第二季 / 第2期 / 2nd Season / Ⅲ → 2, 识别不出为 0
  static int _seasonNo(String s) {
    final cn = RegExp(r"第\s*([0-9一二三四五六七八九十]+)\s*[季期部]").firstMatch(s);
    if (cn != null) {
      final raw = cn.group(1)!;
      final n = int.tryParse(raw);
      if (n != null) return n;
      // 十一、十二 这类两位数
      if (raw.length == 2 && raw.startsWith("十")) {
        return 10 + (_cnNum[raw[1]] ?? 0);
      }
      return _cnNum[raw] ?? 0;
    }
    final en = RegExp(r"(\d+)\s*(?:st|nd|rd|th)\s*season", caseSensitive: false)
        .firstMatch(s);
    if (en != null) return int.tryParse(en.group(1)!) ?? 0;
    const romans = "ⅠⅡⅢⅣⅤⅥⅦⅧⅨⅩ";
    final rom = RegExp("[$romans]").firstMatch(s);
    if (rom != null) return romans.indexOf(rom.group(0)!) + 1;
    return 0;
  }

  /// 同名程度 0~1: 完全相同 → 1, 一者包含另一者 → 0.75 起按长度比加权
  static double _titleScore(String a, String b) {
    final x = _normTitle(a), y = _normTitle(b);
    if (x.isEmpty || y.isEmpty) return 0;
    if (x == y) return 1;
    if (x.contains(y) || y.contains(x)) {
      final short = x.length < y.length ? x.length : y.length;
      final long = x.length > y.length ? x.length : y.length;
      return 0.75 + 0.2 * short / long;
    }
    return 0;
  }

  /// 跨片源聚合线路 (对齐电脑端: 一次能看到所有片源站的线路)
  ///
  /// 用当前条目的标题去其它渠道搜同名番剧, 命中后取它的线路并补进来;
  /// 线路 id 加 "@渠道号" 后缀, 名字加渠道前缀 (红牛·线路1) 便于区分。
  /// 播放不受影响: maccms 的 ep 本身就是直链, 不依赖条目所属渠道。
  Future<List<Map<String, dynamic>>> aggregateLines(
      String id, String title) async {
    final kw = _clean(title);
    if (kw.isEmpty) return const [];
    var srcCh = -1;
    try {
      srcCh = _splitId(id).$1;
    } catch (_) {}

    final jobs = <Future<List<Map<String, dynamic>>>>[];
    // 按"干净程度"顺序聚合: 结果里先出现的是片头最干净的站
    for (final ci in _cleanOrder) {
      if (ci == srcCh || ci >= channels.length) continue;
      jobs.add(() async {
        try {
          Map? best;
          var bestScore = 0.0;
          // 先用原片名搜, 分数不够再用去掉「第X季」的短名补搜一次
          for (final q in [kw, _shortKw(kw)]) {
            if (q.isEmpty) continue;
            final j = await _getJson(
                channels[ci], {"ac": "videolist", "wd": q, "pg": "1"});
            for (final m in ((j["list"] as List?) ?? const []).whereType<Map>()) {
              final sc = _titleScore(kw, "${m["vod_name"] ?? ""}");
              if (sc > bestScore) {
                bestScore = sc;
                best = m;
              }
            }
            if (bestScore >= 0.72) break;
          }
          if (best == null || bestScore < 0.66) return <Map<String, dynamic>>[];
          final raw = await _detailRaw("${best["vod_id"]}", ci);
          // 线路名统一走「次元N」编号 (播放页会把多站线路连起来重排一次)
          final name = channels[ci].name;
          return [
            for (final l in _parseLines(raw).take(8))
              {
                "line": "${l["line"]}@$ci",
                "name": name,
                "channel": ci,
                "episodes": l["episodes"],
              }
          ];
        } catch (_) {
          return <Map<String, dynamic>>[];
        }
      }());
    }
    if (jobs.isEmpty) return const [];
    // 聚合只是增强, 最多等 9 秒, 超时就先用当前片源的线路播放
    final res = await Future.wait(jobs).timeout(
      const Duration(seconds: 13),
      onTimeout: () => [for (var i = 0; i < jobs.length; i++) <Map<String, dynamic>>[]],
    );
    return [for (final l in res) ...l];
  }

  /// 播放地址: maccms 的 ep 本身就是直链; 个别线路给的是播放页, 现场抓一次
  Future<Map<String, dynamic>> play(String id, String line, String ep) async {
    var url = ep.trim();
    if (!url.startsWith("http")) throw Exception("片源地址无效");
    if (!url.contains(".m3u8") && !url.contains(".mp4")) {
      try {
        final r = await _dio.get<String>(url,
            options: Options(responseType: ResponseType.plain));
        final m = RegExp(r'''https?://[^"'\s<>]+?\.m3u8[^"'\s<>]*''')
            .firstMatch("${r.data ?? ""}");
        if (m != null) url = m.group(0)!;
      } catch (_) {}
    }
    if (!url.contains(".m3u8") && !url.contains(".mp4")) {
      throw Exception("该线路取不到直链, 请切换线路");
    }
    return {"url": url, "via": "ext", "line": line};
  }

  /// 搜索 (推荐页 / 关键词)
  Future<Map<String, dynamic>> search(String kw) async {
    final jobs = <Future<List<VodItem>>>[];
    for (var i = 0; i < channels.length; i++) {
      jobs.add(() async {
        try {
          final j = await _getJson(channels[i], {
            "ac": "videolist",
            "wd": kw,
            "pg": "1",
          });
          return [
            for (final m in ((j["list"] as List?) ?? const []).whereType<Map>())
              if (_toItem(i, m) case final it?) it
          ];
        } catch (_) {
          return <VodItem>[];
        }
      }());
    }
    final pages = await Future.wait(jobs);
    return {
      "items": _dedupe([for (final l in pages) ...l])
          .map((e) => e.toJson())
          .toList(),
    };
  }

  /// 年度评分榜: 先取 AniList 该年的评分排行 (真·按年按分),
  /// 再逐个匹配到可播放片源; 数据源不可达时才退回片源本地排序。
  ///
  /// 关键: **榜单即排名**。以前匹配不到就整条丢掉再重新编号, 于是名次会塌缩、
  /// 甚至第 1 名凭空消失 (用户看到的"年度排名有问题")。现在名次一律用榜单原名次,
  /// 匹配不到的条目照样展示 (只是不能点开, 点一下改为去搜索这个名字)。
  Future<Map<String, dynamic>> byYear(int year) async {
    final tops = await Bangumi.I.yearTop(year, limit: 24);
    if (tops.isNotEmpty) {
      final found = List<Map<String, dynamic>?>.filled(tops.length, null);
      var cursor = 0;
      Future<void> worker() async {
        while (true) {
          final i = cursor++;
          if (i >= tops.length) return;
          final t = tops[i];
          final names = <String>{
            "${t["title"]}",
            for (final a in ((t["alt"] as List?) ?? const [])) "$a",
          }
              // 资源站按中文名搜, 而 AniList 标题常带 "(2026)" 这类年份后缀
              .map((e) => e
                  .replaceAll(RegExp(r"[（(]\s*\d{4}\s*[)）]"), "")
                  .trim())
              .where((e) => e.isNotEmpty)
              .toList();
          VodItem? hit;
          // 每部最多试 2 个片源, 每个片源最多试原名 + 别名(中文名在 alt 首位)
          for (var ci = 0; ci < channels.length && ci < 2 && hit == null; ci++) {
            for (final nm in names.take(3)) {
              hit = await _bestMatch(ci, nm, year: "${t["year"]}");
              if (hit != null) break;
            }
          }
          found[i] = hit?.toJson();
        }
      }

      await Future.wait([for (var i = 0; i < 4; i++) worker()]);

      final usedIds = <String>{};
      final rows = <Map<String, dynamic>>[];
      for (var i = 0; i < tops.length; i++) {
        final t = tops[i];
        final j = found[i];
        final id = "${j?["id"] ?? ""}";
        // 同一部被榜单里两个条目匹配到 (续作/别名), 第二次就不再重复给入口
        final dup = id.isNotEmpty && !usedIds.add(id);
        final playable = j != null && id.isNotEmpty && !dup;
        final zh = _cnTitleOf(t);
        rows.add({
          if (playable) ...j,
          "title": playable
              ? "${j["title"]}"
              : (zh.isNotEmpty ? zh : "${t["title"]}"),
          "cover": playable ? "${j["cover"]}" : "${t["cover"]}",
          "score": t["score"],
          "year": "${t["year"]}",
          "rank": i + 1,
          "playable": playable ? 1 : 0,
        });
      }
      if (rows.isNotEmpty) return {"items": rows};
    }

    // 兜底: 从片源里按年份筛, 有评分按评分排, 没评分按更新时间排
    // (以前筛不到就返回全部年份, 这是"年度榜年份不对"的根因)
    final jobs = <Future<List<VodItem>>>[];
    for (var i = 0; i < channels.length; i++) {
      jobs.add(() async {
        try {
          final types = await _typesOf(i);
          final id = _mainTypeId(types);
          final out = <VodItem>[];
          for (var p = 1; p <= 3; p++) {
            try {
              out.addAll((await _page(i, p, typeId: id)).$1);
            } catch (_) {
              break;
            }
          }
          return out;
        } catch (_) {
          return <VodItem>[];
        }
      }());
    }
    final pages = await Future.wait(jobs);
    final rows = _dedupe([for (final l in pages) ...l])
        .where((e) => !_adultish(e) && e.year == "$year")
        .toList()
      ..sort((a, b) {
        final s = b.score.compareTo(a.score);
        return s != 0 ? s : b.updatedAt.compareTo(a.updatedAt);
      });
    return {
      "items": [
        for (var i = 0; i < rows.length; i++)
          {...rows[i].toJson(), "rank": i + 1}
      ],
    };
  }

  // ---------------------------------------------------------------------------
  // 编辑精选: B 站讨论度 + 业界口碑 (片单参照 Bangumi 排名与历年口碑榜整理)
  // ---------------------------------------------------------------------------

  static const Map<String, List<String>> _curatedTiers = {
    "殿堂级神作": [
      "钢之炼金术师FA", "命运石之门", "星际牛仔", "虫师", "白箱", "乒乓",
      "化物语", "四叠半神话大系", "蜂蜜与四叶草", "新世纪福音战士", "魔法少女小圆", "冰菓",
    ],
    "口碑佳作": [
      "进击的巨人", "葬送的芙莉莲", "孤独摇滚", "药屋少女的呢喃", "迷宫饭",
      "来自深渊", "奇巧计程车", "夏日重现", "无职转生", "排球少年",
      "强风吹拂", "夏目友人帐", "辉夜大小姐想让我告白", "赛马娘",
    ],
    "当季热议": [
      "鬼灭之刃", "咒术回战", "间谍过家家", "我推的孩子", "电锯人",
      "胆大党", "擅长逃跑的殿下", "败犬女主太多了", "怪兽8号", "地狱乐",
    ],
  };

  (DateTime, Map<String, dynamic>)? _curatedCache;
  Future<Map<String, dynamic>>? _curatedFlight;

  /// 编辑精选 (首次调用要逐部搜片源, 结果缓存 24 小时)
  Future<Map<String, dynamic>> curated() {
    final hit = _curatedCache;
    if (hit != null && DateTime.now().difference(hit.$1).inHours < 24) {
      return Future.value(hit.$2);
    }
    return _curatedFlight ??= _buildCurated().whenComplete(() {
      _curatedFlight = null;
    });
  }

  Future<Map<String, dynamic>> _buildCurated() async {
    final wanted = [for (final l in _curatedTiers.values) ...l];
    final found = <String, VodItem>{};
    var cursor = 0;
    // 5 路并发, 每部最多试 3 个片源, 命中即停
    Future<void> worker() async {
      while (true) {
        final i = cursor++;
        if (i >= wanted.length) return;
        final title = wanted[i];
        for (var ci = 0; ci < channels.length && ci < 3; ci++) {
          final hit = await _bestMatch(ci, title);
          if (hit != null) {
            found[title] = hit;
            break;
          }
        }
      }
    }

    await Future.wait([for (var i = 0; i < 5; i++) worker()]);

    final seen = <String>{};
    final tiers = <Map<String, dynamic>>[];
    final flat = <Map<String, dynamic>>[];
    for (final e in _curatedTiers.entries) {
      final rows = <Map<String, dynamic>>[];
      for (final t in e.value) {
        final it = found[t];
        if (it == null) continue;
        if (!seen.add(_normTitle(it.title))) continue;
        final j = it.withTier(e.key).toJson();
        rows.add(j);
        flat.add(j);
      }
      if (rows.isNotEmpty) tiers.add({"name": e.key, "items": rows});
    }
    final data = <String, dynamic>{"tiers": tiers, "items": flat};
    if (tiers.isNotEmpty) _curatedCache = (DateTime.now(), data);
    return data;
  }

  /// 在某渠道搜指定番, 返回最匹配的一条 (同名程度 + 动画分类加权)
  Future<VodItem?> _bestMatch(int ch, String title, {String year = ""}) async {
    try {
      final j = await _getJson(channels[ch], {
        "ac": "videolist",
        "wd": title,
        "pg": "1",
      });
      final nq = _normTitle(title);
      final cands = <(double, VodItem)>[];
      for (final m in ((j["list"] as List?) ?? const []).whereType<Map>()) {
        final it = _toItem(ch, m);
        if (it == null || it.cover.isEmpty) continue;
        var sc = _titleScore(title, it.title);
        if (sc <= 0) continue;
        final nt = _normTitle(it.title);
        if (nt == nq) {
          sc += 0.35; // 完全同名最可信
        } else if (nt.startsWith(nq)) {
          sc += 0.10;
        }
        // 越接近原片名越优先, 避免自动挑到第 N 季
        sc += 0.08 * nq.length / nt.length;
        if (_animeish(it)) {
          sc += 0.06;
        } else if ("${it.typeName}${it.className}".trim().isNotEmpty) {
          sc -= 0.6; // 真人版/国产剧之类的同名条目
        }
        if (RegExp(r"真人|剧场版|电影版|总集篇|完结篇|前篇|后篇|Q版|特集|狼烟|合集")
            .hasMatch(it.title)) {
          sc -= 0.5;
        } else if (RegExp(r"国语|粤语").hasMatch(it.title)) {
          sc -= 0.15;
        }
        // 季数校准: 「第2期」不能匹配成第一季 (年度榜点进去"不是这部"的主因)
        final wantS = _seasonNo(title);
        final gotS = _seasonNo(it.title);
        if (wantS > 0) {
          if (gotS > 0 && gotS != wantS) {
            sc -= 0.35;
          } else if (gotS == 0) {
            sc -= 0.10;
          }
        }
        // 年份校准: 同名续作很多, 年度榜要点的是"这一年的那一季"
        if (year.isNotEmpty && it.year.isNotEmpty) {
          final dy = (int.tryParse(it.year) ?? 0) - (int.tryParse(year) ?? 0);
          if (dy == 0) {
            sc += 0.15;
          } else if (dy.abs() <= 1) {
            sc += 0.05;
          } else if (dy.abs() >= 3) {
            sc -= 0.25;
          }
        }
        cands.add((sc, it));
      }
      if (cands.isEmpty) return null;
      // 同分时取年份更早的那部 (通常是最初季)
      cands.sort((a, b) {
        final d = b.$1.compareTo(a.$1);
        if (d != 0) return d;
        return a.$2.year.compareTo(b.$2.year);
      });
      return cands.first.$1 >= 0.72 ? cands.first.$2 : null;
    } catch (_) {
      return null;
    }
  }

  // ---------------------------------------------------------------------------
  // 季度新番表: 各站最新两页, 按首播日筛本季, 再按星期分组
  // ---------------------------------------------------------------------------

  (DateTime, Map<String, dynamic>)? _seasonCache;

  Future<Map<String, dynamic>> season() async {
    final hit = _seasonCache;
    if (hit != null && DateTime.now().difference(hit.$1).inHours < 3) {
      return hit.$2;
    }
    final now = DateTime.now();
    final since = now.subtract(const Duration(days: 120));

    final jobs = <Future<List<VodItem>>>[];
    for (var i = 0; i < channels.length; i++) {
      jobs.add(() async {
        try {
          final types = await _typesOf(i);
          final id = _mainTypeId(types);
          final out = <VodItem>[];
          for (var p = 1; p <= 3; p++) {
            try {
              out.addAll((await _page(i, p, typeId: id)).$1);
            } catch (_) {
              break;
            }
          }
          return out;
        } catch (_) {
          return <VodItem>[];
        }
      }());
    }
    final all = _dedupe([for (final l in await Future.wait(jobs)) ...l])
        .where((e) => !_adultish(e))
        .where((e) => _animeish(e) || "${e.typeName}${e.className}".isEmpty)
        .toList();

    final rows = <VodItem>[];
    final undated = <VodItem>[];
    for (final e in all) {
      final d = e.airDate;
      if (d == null) {
        // 片源没给首播日, 当年的条目放「日期待定」, 不硬塞进某一天
        if (e.year == "${now.year}") undated.add(e);
      } else if (!d.isBefore(since)) {
        rows.add(e);
      }
    }
    rows.sort((a, b) {
      final x = a.airDate ?? now, y = b.airDate ?? now;
      return x != y ? x.compareTo(y) : b.updatedAt.compareTo(a.updatedAt);
    });

    const labels = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"];
    final buckets = <String, List<VodItem>>{for (final l in labels) l: <VodItem>[]};
    for (final e in rows) {
      buckets[labels[(e.weekday == 0 ? 1 : e.weekday) - 1]]!.add(e);
    }
    if (undated.isNotEmpty) buckets["日期待定"] = undated;

    final groups = <Map<String, dynamic>>[];
    for (final e in buckets.entries) {
      if (e.value.isEmpty) continue;
      groups.add({
        "label": e.key,
        "items": e.value.map((x) => x.toJson()).toList(),
      });
    }

    const seasons = ["冬", "春", "夏", "秋"];
    final data = <String, dynamic>{
      "season": "${now.year} ${seasons[(now.month - 1) ~/ 3]}番",
      "groups": groups,
      "items": rows.map((e) => e.toJson()).toList(),
    };
    if (groups.isNotEmpty) _seasonCache = (DateTime.now(), data);
    return data;
  }

  /// 片源自检 (我的 → 源健康)
  Future<Map<String, dynamic>> sourceCheck() async {
    final rows = await Future.wait([
      for (final ch in channels)
        () async {
          final t0 = DateTime.now();
          try {
            await _getJson(ch, {"ac": "list", "pg": "1"});
            final ms = DateTime.now().difference(t0).inMilliseconds;
            return {"name": ch.name, "ok": true, "ms": ms, "msg": "正常"};
          } catch (e) {
            final ms = DateTime.now().difference(t0).inMilliseconds;
            return {"name": ch.name, "ok": false, "ms": ms, "msg": "$e"};
          }
        }()
    ]);
    return {"ext": rows};
  }

  /// 公开随机图源 (免登录)
  static const _illusApis = [
    "https://www.dmoe.cc/random.php",
    "https://api.paugram.com/wallpaper/",
    "https://t.alcy.cc/ycy",
    "https://api.ixiaowai.cn/api/api.php",
    "https://pic.re/image",
    "https://api.shoujo.icu/random",
  ];

  /// 随机插画: 公开图源都是 302 随机跳转, 先把最终直链解析出来再交给图片组件;
/// 解析失败的不放进列表 (避免整屏灰块), 结果缓存 3 分钟
  Future<List<Map<String, dynamic>>> illus(int n) async {
    final now = DateTime.now();
    final hit = _illusCache[n];
    if (hit != null && now.difference(hit.$1).inMinutes < 3) return hit.$2;

    final stamp = now.millisecondsSinceEpoch;
    final seeds = <String>[];
    for (var i = 0; i < n * 2; i++) {
      final api = _illusApis[i % _illusApis.length];
      seeds.add("$api${api.contains("?") ? "&" : "?"}_=$stamp$i");
    }

    final resolved = await Future.wait(seeds.map(_resolveImage));
    final out = <Map<String, dynamic>>[];
    final seen = <String>{};
    for (final u in resolved) {
      if (u == null || !seen.add(u)) continue;
      out.add({"url": u});
      if (out.length >= n) break;
    }
    // 全部解析失败时退化为原始随机接口, 至少让用户看到能出的那几张
    if (out.isEmpty) {
      out.addAll([
        for (var i = 0; i < n; i++)
          {"url": seeds[i % seeds.length]}
      ]);
    }
    _illusCache[n] = (now, out);
    return out;
  }

  final Map<int, (DateTime, List<Map<String, dynamic>>)> _illusCache = {};

  /// 只读 1KB 拿最终跳转地址, 不下载整张图
  Future<String?> _resolveImage(String url) async {
    try {
      final r = await _dio.get<List<int>>(
        url,
        options: Options(
          responseType: ResponseType.bytes,
          followRedirects: true,
          validateStatus: (s) => s != null && s < 400,
          headers: const {"Range": "bytes=0-1024", "Accept": "image/*,*/*"},
          receiveTimeout: const Duration(seconds: 8),
        ),
      );
      final finalUrl = r.realUri.toString();
      final ct = "${r.headers.value("content-type") ?? ""}".toLowerCase();
      if (ct.isNotEmpty && !ct.contains("image") && !ct.contains("octet")) {
        return null;
      }
      return finalUrl.contains("http") ? finalUrl : null;
    } catch (_) {
      return null;
    }
  }

  /// 路由: /api/anime/* → 直连实现; 其余返回 null 交给原逻辑
  Future<Map<String, dynamic>?> handle(String path, Map<String, dynamic>? query) async {
    final q = query ?? const <String, dynamic>{};
    switch (path) {
      case "/api/anime/home":
        return {"ok": true, ...await home()};
      case "/api/anime/catalog":
        return _ok(await catalog(
          int.tryParse("${q["page"] ?? 1}") ?? 1,
          "${q["genre"] ?? ""}",
          "${q["order"] ?? "time"}",
        ));
      case "/api/anime/detail":
        return _ok(await detail("${q["id"] ?? ""}"));
      case "/api/anime/agg_lines":
        return _ok({
          "lines": await aggregateLines(
              "${q["id"] ?? ""}", "${q["title"] ?? ""}"),
        });
      case "/api/anime/play":
        return _ok(await play("${q["id"] ?? ""}", "${q["line"] ?? "x0"}", "${q["ep"] ?? ""}"));
      case "/api/anime/reco/feature":
      case "/api/anime/search":
        return _ok(await search("${q["kw"] ?? q["q"] ?? ""}"));
      case "/api/anime/reco/year":
        return _ok(await byYear(int.tryParse("${q["year"] ?? ""}") ?? DateTime.now().year));
      case "/api/anime/reco/curated":
        return _ok(await curated());
      case "/api/anime/season":
        return _ok(await season());
      case "/api/anime/source_check":
        return _ok(await sourceCheck());
      case "/api/anime/illus":
        return _ok(await illus(
            int.tryParse("${q["n"] ?? 24}")?.clamp(4, 36) ?? 24));
      default:
        return null;
    }
  }

  (int, String) _splitId(String id) {
    // 形如 c0:12345
    final m = RegExp(r"^c(\d+):(.+)$").firstMatch(id.trim());
    if (m == null) throw Exception("片源编号无效");
    final ch = int.parse(m.group(1)!);
    if (ch >= channels.length) throw Exception("片源渠道已变更, 请返回重选");
    return (ch, m.group(2)!);
  }
}