import "dart:async";
import "dart:convert";

import "package:dio/dio.dart";

/// 番剧资料 (播放页「介绍」tab)
///
/// 数据源优先级:
///   1. Bangumi 官方 API       api.bgm.tv  (部分网络被墙, 直连失败即跳过)
///   2. 公共中转镜像            allorigins / cors.eu.org / codetabs
///   3. AniList GraphQL        兜底, 保证"介绍"页始终有评分与剧情简介
///
/// 搜索接口: Bangumi 的 /v0/search/subjects 只接受 POST, 镜像不支持 POST,
/// 所以直连时用 POST 搜索, 走镜像时退回老接口 /search/subject/{kw}?type=2。
class BangumiInfo {
  const BangumiInfo({
    required this.id,
    required this.name,
    required this.nameCn,
    required this.summary,
    required this.date,
    required this.platform,
    required this.score,
    required this.rank,
    required this.votes,
    required this.eps,
    required this.tags,
    required this.cover,
    required this.url,
    this.source = "bangumi",
    this.infobox = const <List<String>>[],
    this.characters = const <BangumiCharacter>[],
  });

  final int id;
  final String name;      // 原名 (多为日文)
  final String nameCn;    // 中文名
  final String summary;   // 简介全文
  final String date;      // 放送开始
  final String platform;  // TV / 剧场版 / OVA …
  final double score;     // 评分 (10 分制)
  final int rank;         // 排名
  final int votes;        // 评分人数
  final int eps;          // 集数
  final List<String> tags;
  final String cover;
  final String url;
  final String source;    // bangumi / anilist

  /// 制作信息 (取自有用的 infobox 键): [["动画制作", "Bibury Animation Studios"], …]
  final List<List<String>> infobox;

  /// 角色 & 声优 (Bangumi 详情接口没带, 单独补; AniList 兜底时随查询返回)
  final List<BangumiCharacter> characters;

  String get displayTitle => nameCn.isNotEmpty ? nameCn : name;

  String get sourceLabel =>
      source == "anilist" ? "AniList (Bangumi 不可达)" : "Bangumi 番组计划";

  /// 制作公司: 动画制作优先, 其次 制作/製作
  String get studio {
    for (final key in const ["动画制作", "制作", "製作"]) {
      for (final row in infobox) {
        if (row.length >= 2 && row[0] == key && row[1].isNotEmpty) return row[1];
      }
    }
    return "";
  }

  /// 舞台 / 取景地 (Bangumi 有收录才显示)
  String get location {
    for (final key in const ["取景地", "舞台", "背景"]) {
      for (final row in infobox) {
        if (row.length >= 2 && row[0] == key && row[1].isNotEmpty) return row[1];
      }
    }
    return "";
  }
}

/// 角色 + 声优 (取自 Bangumi /v0/subjects/{id}/characters)
class BangumiCharacter {
  const BangumiCharacter({
    required this.name,
    required this.relation,
    required this.actors,
  });

  final String name;
  final String relation;    // 主角 / 配角
  final List<String> actors; // 声优 (可能为空)

  bool get isMain => relation.contains("主角");
}

class Bangumi {
  Bangumi._();

  static final Bangumi I = Bangumi._();

  static const String _api = "https://api.bgm.tv";
  static const String _ua = "chao-yue-mobile/3.0 (android personal app)";

  /// (前缀, 是否需要对原地址做 url encode)
  static const List<(String, bool)> _mirrors = [
    ("https://api.allorigins.win/raw?url=", true),
    ("https://cors.eu.org/", false),
    ("https://api.codetabs.com/v1/proxy?quest=", true),
  ];

  final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 5),
    receiveTimeout: const Duration(seconds: 9),
    headers: const {
      "User-Agent": _ua,
      "Accept": "application/json",
      "Accept-Language": "zh-CN,zh;q=0.9",
    },
    responseType: ResponseType.plain,
  ));

  final Map<String, BangumiInfo?> _cache = {};
  final Map<int, List<BangumiCharacter>> _charCache = {};

  /// 年度评分榜缓存 (同一年只拉一次, 页面来回切不再请求)
  final Map<int, List<Map<String, dynamic>>> _yearCache = {};

  /// 介绍页展示的制作信息键 (按此顺序; 没收录的自动跳过)
  static const List<String> _infoKeys = [
    "动画制作", "制作", "製作", "导演", "原作", "脚本", "系列构成",
    "人物设定", "总作画监督", "音乐", "美术监督", "摄影监督",
    "音响监督", "剪辑", "放送开始", "播放电视台", "话数",
    "取景地", "舞台", "背景", "官方网站",
  ];

  /// 直连与三个镜像同时发, 谁先给出合法 JSON 就用谁 (避免逐个等超时)
  Future<dynamic> _get(String path) async {
    final url = "$_api$path";
    final urls = <String>[
      url,
      for (final m in _mirrors) m.$2 ? "${m.$1}${Uri.encodeComponent(url)}" : "${m.$1}$url",
    ];
    final done = Completer<dynamic>();
    var pending = urls.length;
    for (final u in urls) {
      unawaited(() async {
        try {
          final r = await _dio.get<dynamic>(
            u,
            options: Options(receiveTimeout: const Duration(seconds: 6)),
          );
          final body = r.data;
          final txt = body is String ? body.trim() : "";
          if (txt.startsWith("{") || txt.startsWith("[")) {
            final j = jsonDecode(txt);
            if (!done.isCompleted) done.complete(j);
            return;
          }
        } catch (_) {}
        if (--pending == 0 && !done.isCompleted) {
          done.completeError(Exception("bangumi 不可达"));
        }
      }());
    }
    return done.future;
  }

  /// 按标题取资料 (Bangumi 优先, AniList 兜底), 结果按标题缓存
  Future<BangumiInfo?> lookup(String title) async {
    final kw = title.trim();
    if (kw.isEmpty) return null;
    if (_cache.containsKey(kw)) return _cache[kw];

    BangumiInfo? info;
    try {
      final hit = await _search(kw)
          .timeout(const Duration(seconds: 8), onTimeout: () => null);
      if (hit != null) {
        info = await _detail(hit, kw)
            .timeout(const Duration(seconds: 6), onTimeout: () => null);
      }
    } catch (_) {}
    info ??= await _anilist(kw);
    // 只缓存成功结果: 网络失败时下次还能重试
    if (info != null) _cache[kw] = info;
    return info;
  }

  /// 搜索: 直连 POST 与镜像老接口并行, 谁先给出结果用谁
  Future<Map<String, dynamic>?> _search(String kw) async {
    final done = Completer<Map<String, dynamic>?>();
    var pending = 2;

    void finish(Map<String, dynamic>? hit) {
      if (hit != null && !done.isCompleted) done.complete(hit);
      if (--pending == 0 && !done.isCompleted) done.complete(null);
    }

    // 1) 直连 POST (官方推荐方式, 关键词召回最准)
    unawaited(() async {
      try {
        final r = await _dio.post<dynamic>(
          "$_api/v0/search/subjects?limit=8",
          data: {
            "keyword": kw,
            "filter": {"type": [2]},
          },
          options: Options(
            contentType: Headers.jsonContentType,
            responseType: ResponseType.plain,
            receiveTimeout: const Duration(seconds: 7),
          ),
        );
        final body = r.data;
        final d = body is String ? jsonDecode(body) : body;
        final hit = _sortByTitle(_fromV0(d), kw);
        finish(hit.isEmpty ? null : hit.first);
      } catch (_) {
        finish(null);
      }
    }());

    // 2) 镜像 + 老接口
    unawaited(() async {
      try {
        final d = await _get("/search/subject/${Uri.encodeComponent(kw)}?type=2&max_results=10");
        final hit = _sortByTitle(_fromLegacy(d), kw);
        finish(hit.isEmpty ? null : hit.first);
      } catch (_) {
        finish(null);
      }
    }());

    return done.future;
  }

  Future<BangumiInfo?> _detail(Map<String, dynamic> hit, String kw) async {
    final id = hit["id"];
    if (id == null) return null;
    final d = await _get("/v0/subjects/$id");
    if (d is! Map) return null;
    final rating = (d["rating"] as Map?) ?? const {};
    final images = (d["images"] as Map?) ?? const {};
    return BangumiInfo(
      id: int.tryParse("$id") ?? 0,
      name: "${d["name"] ?? hit["name"] ?? ""}",
      nameCn: "${d["name_cn"] ?? hit["name_cn"] ?? ""}",
      summary: "${d["summary"] ?? ""}".trim(),
      date: "${d["date"] ?? ""}",
      platform: "${d["platform"] ?? ""}",
      score: double.tryParse("${rating["score"] ?? 0}") ?? 0,
      rank: int.tryParse("${rating["rank"] ?? 0}") ?? 0,
      votes: int.tryParse("${rating["total"] ?? 0}") ?? 0,
      eps: int.tryParse("${d["eps"] ?? 0}") ?? 0,
      tags: [
        for (final t in ((d["tags"] as List?) ?? const []).whereType<Map>())
          "${t["name"] ?? ""}",
      ].where((e) => e.isNotEmpty).take(8).toList(),
      cover: "${images["large"] ?? images["common"] ?? ""}",
      url: "https://bgm.tv/subject/$id",
      infobox: _parseInfobox(d["infobox"]),
    );
  }

  /// infobox 原样是 [{key, value}] (value 可能是字符串或列表), 这里只保留有用的键
  List<List<String>> _parseInfobox(dynamic raw) {
    if (raw is! List) return const [];
    final map = <String, String>{};
    for (final e in raw.whereType<Map>()) {
      final k = "${e["key"] ?? ""}".trim();
      final v = e["value"];
      final val = v is String
          ? v.trim()
          : v is List
              ? v
                  .map((x) => x is Map ? "${x["v"] ?? ""}" : "$x")
                  .where((s) => s.trim().isNotEmpty)
                  .join(" / ")
              : "";
      if (k.isNotEmpty && val.isNotEmpty) map[k] = val;
    }
    return [
      for (final k in _infoKeys)
        if (map.containsKey(k) && map[k]!.isNotEmpty) [k, map[k]!],
    ].take(14).toList();
  }

  /// 角色 & 声优 (Bangumi); 网络不通时返回 null (与"确实没收录"区分开)
  Future<List<BangumiCharacter>?> characters(int id) async {
    if (id <= 0) return const [];
    final hit = _charCache[id];
    if (hit != null) return hit;
    try {
      final d = await _get("/v0/subjects/$id/characters")
          .timeout(const Duration(seconds: 9), onTimeout: () => null);
      if (d is! List) return null; // 线路失败, 不写缓存, 允许重试
      final rows = <BangumiCharacter>[];
      for (final e in d.whereType<Map>()) {
        final name = "${e["name"] ?? ""}".trim();
        if (name.isEmpty) continue;
        final actors = [
          for (final a in ((e["actors"] as List?) ?? const []).whereType<Map>())
            if ("${a["name"] ?? ""}".trim().isNotEmpty) "${a["name"]}".trim(),
        ];
        rows.add(BangumiCharacter(
          name: name,
          relation: "${e["relation"] ?? ""}",
          actors: actors,
        ));
      }
      final main = <BangumiCharacter>[];
      final other = <BangumiCharacter>[];
      for (final c in rows) {
        (c.isMain ? main : other).add(c);
      }
      final out = [...main, ...other].take(14).toList();
      _charCache[id] = out;
      return out;
    } catch (_) {
      return null;
    }
  }

  /// 清掉某标题的缓存, 供「重新获取」使用
  void forget(String title) {
    _cache.remove(title.trim());
  }

  /// 某年的动画评分排行 (推荐页「年度评分榜」)
  ///
  /// 数据源用 AniList 的 seasonYear + SCORE_DESC:
  /// Bangumi 官方没有"按年 + 按评分"的排行接口 (v0 搜索只接受 POST,
  /// 手机网络下走 GET 镜像不通), 所以这里用 AniList 拿排名与分数,
  /// 再用番名去各片源匹配出可播放的条目。
  ///
  /// 返回: {title, alt[], score(10 分制), year, cover, genres[]}, 已按评分降序
  Future<List<Map<String, dynamic>>> yearTop(int year, {int limit = 24}) async {
    final hit = _yearCache[year];
    if (hit != null) return hit;
    try {
      // 多要一批 (50 条) 再按热度过滤: 评分是平均分, 只有几十个人打分的冷门番
      // 也能刷出 90+, 不过滤的话"年度排名"会被生面孔占满, 看起来就像排错了
      final r = await _dio.post<dynamic>(
        "https://graphql.anilist.co",
        data: {
          "query":
              r"query($y:Int,$n:Int){Page(page:1,perPage:$n){media(type:ANIME,seasonYear:$y,sort:[SCORE_DESC,POPULARITY_DESC],isAdult:false){id title{native romaji} synonyms averageScore popularity format startDate{year} coverImage{large} genres}}}",
          "variables": {"y": year, "n": 50},
        },
        options: Options(
          contentType: Headers.jsonContentType,
          responseType: ResponseType.plain,
          receiveTimeout: const Duration(seconds: 15),
        ),
      );
      final body = r.data;
      final d = body is String ? jsonDecode(body) : body;
      final media =
          (((d["data"] as Map?)?["Page"] as Map?)?["media"] as List?) ?? const [];
      final rows = <Map<String, dynamic>>[];
      for (final m in media.whereType<Map>()) {
        final t = (m["title"] as Map?) ?? const {};
        final native = "${t["native"] ?? ""}".trim();
        final romaji = "${t["romaji"] ?? ""}".trim();
        final title = native.isNotEmpty ? native : romaji;
        if (title.isEmpty) continue;
        final sc = int.tryParse("${m["averageScore"] ?? 0}") ?? 0;
        if (sc <= 0) continue;
        // 纯音乐条目 (OP/ED 的 MV) 也挂在动画条目下, 但它们不是番
        if ("${m["format"] ?? ""}" == "MUSIC") continue;
        // 打分人数太少的名次不可信 (热度是投票规模最接近的代理指标)
        final pop = int.tryParse("${m["popularity"] ?? 0}") ?? 0;
        if (pop < 1200) continue;
        final alts = [
          if (romaji.isNotEmpty && romaji != title) romaji,
          for (final s in ((m["synonyms"] as List?) ?? const []))
            if ("$s".trim().isNotEmpty) "$s".trim(),
        ];
        rows.add({
          "title": title,
          "romaji": romaji,
          "alt": alts.take(3).toList(),
          "score": sc / 10,
          "year": int.tryParse("${(m["startDate"] as Map?)?["year"] ?? 0}") ?? year,
          "cover": "${(m["coverImage"] as Map?)?["large"] ?? ""}",
          "genres": [
            for (final g in ((m["genres"] as List?) ?? const []))
              if ("$g".isNotEmpty) "$g",
          ],
        });
        if (rows.length >= limit) break;
      }
      // AniList 只给日文/罗马音标题, 而资源站一律用中文名搜 —
      // 不补中文名的话年度榜几乎匹配不到可播放条目 (表现就是"榜单不对/是空的")
      await _fillZhTitles(rows);
      if (rows.isNotEmpty) _yearCache[year] = rows;
      return rows;
    } catch (_) {
      return const [];
    }
  }

  /// 给 AniList 榜单补中文名 (放进 alt 首位), 6 路并发
  Future<void> _fillZhTitles(List<Map<String, dynamic>> rows) async {
    var cursor = 0;
    // 连续 6 条都查不到说明 Bangumi 不可达 (而不是个别番没中文名), 直接收工
    var miss = 0;
    Future<void> worker() async {
      while (true) {
        final i = cursor++;
        if (i >= rows.length || miss >= 6) return;
        final r = rows[i];
        final zh = await _zhTitleOf(r);
        if (zh.isEmpty) {
          miss++;
          continue;
        }
        miss = 0;
        final alt = (r["alt"] as List?)?.whereType<String>().toList() ?? <String>[];
        alt.remove(zh);
        alt.insert(0, zh);
        r["alt"] = alt.take(4).toList();
      }
    }

    // 总耗时上限 8 秒: Bangumi 不可达时不能把年度榜一起拖死
    await Future.wait([for (var i = 0; i < 6; i++) worker()])
        .timeout(const Duration(seconds: 8), onTimeout: () => const []);
  }

  /// 用 Bangumi 搜日文/罗马音, 取回中文名 (name_cn 优先)
  Future<String> _zhTitleOf(Map<String, dynamic> r) async {
    final title = "${r["title"] ?? ""}"
        .replaceAll(RegExp(r"[（(]\s*\d{4}\s*[)）]"), "")
        .trim();
    final romaji = "${r["romaji"] ?? ""}".trim();
    for (final kw in [title, if (romaji.isNotEmpty && romaji != title) romaji]) {
      if (kw.isEmpty) continue;
      try {
        final hit = await _search(kw)
            .timeout(const Duration(seconds: 3), onTimeout: () => null);
        if (hit == null) continue;
        final cn = "${hit["name_cn"] ?? ""}".trim();
        final nm = "${hit["name"] ?? ""}".trim();
        final pick = cn.isNotEmpty ? cn : nm;
        if (pick.isNotEmpty && pick != title) return pick;
      } catch (_) {}
    }
    return "";
  }

  List<Map<String, dynamic>> _fromV0(dynamic d) {
    if (d is! Map) return const [];
    return [
      for (final it in ((d["data"] as List?) ?? const []).whereType<Map>())
        {
          "id": it["id"],
          "name": "${it["name"] ?? ""}",
          "name_cn": "${it["name_cn"] ?? ""}",
        }
    ].where((e) => e["id"] != null).toList();
  }

  List<Map<String, dynamic>> _fromLegacy(dynamic d) {
    if (d is! Map) return const [];
    return [
      for (final it in ((d["list"] as List?) ?? const []).whereType<Map>())
        {
          "id": it["id"],
          "name": "${it["name"] ?? ""}",
          "name_cn": "${it["name_cn"] ?? it["name"] ?? ""}",
        }
    ].where((e) => e["id"] != null).toList();
  }

  /// AniList 兜底: 搜到同名动画后取评分 / 集数 / 简介 / 类型
  Future<BangumiInfo?> _anilist(String kw) async {
    try {
      final r = await _dio.post<dynamic>(
        "https://graphql.anilist.co",
        data: {
          "query":
              r"query($s:String){Page(perPage:10){media(search:$s,type:ANIME){id title{romaji native english} synonyms description averageScore episodes startDate{year month day} genres "
              r"studios{edges{node{name isAnimationStudio}}} "
              r"staff(perPage:12){edges{role node{name{full}}}} "
              r"characters(sort:[ROLE,RELEVANCE,ID],perPage:12){edges{role node{name{full}} voiceActors(language:JAPANESE){name{full}}}}}}}",
          "variables": {"s": kw},
        },
        options: Options(
          contentType: Headers.jsonContentType,
          responseType: ResponseType.plain,
          receiveTimeout: const Duration(seconds: 12),
        ),
      );
      final body = r.data;
      final d = body is String ? jsonDecode(body) : body;
      final media = (((d["data"] as Map?)?["Page"] as Map?)?["media"] as List?)
          ?.whereType<Map>()
          .toList();
      if (media == null || media.isEmpty) return null;
      // 中文标题在 AniList 上召回很松, 逐条比对片名 (含别名), 对不上宁可不显示, 也不能张冠李戴
      var m = media.first;
      var bestScore = _aniScore(m, kw);
      for (final it in media.skip(1)) {
        final s = _aniScore(it, kw);
        if (s > bestScore) {
          bestScore = s;
          m = it;
        }
      }
      final need = _bigrams(_norm(kw)).length <= 2 ? 6 : 12;
      if (bestScore < need) return null;
      final t = (m["title"] as Map?) ?? const {};
      final sd = (m["startDate"] as Map?) ?? const {};
      final y = "${sd["year"] ?? ""}";
      final mo = int.tryParse("${sd["month"] ?? 0}") ?? 0;
      final dd = int.tryParse("${sd["day"] ?? 0}") ?? 0;
      final date = y.isEmpty
          ? ""
          : "$y${mo > 0 ? "-${mo.toString().padLeft(2, "0")}" : ""}${dd > 0 ? "-${dd.toString().padLeft(2, "0")}" : ""}";
      final desc = "${m["description"] ?? ""}"
          .replaceAll(RegExp(r"<br\s*/?>", caseSensitive: false), "\n")
          .replaceAll(RegExp(r"<[^>]+>"), "")
          .replaceAll("&quot;", "\"")
          .replaceAll("&#039;", "'")
          .replaceAll("&amp;", "&")
          .replaceAll("&mdash;", "—")
          .replaceAll(RegExp(r"\n{3,}"), "\n\n")
          .trim();
      final sc = int.tryParse("${m["averageScore"] ?? 0}") ?? 0;
      // 制作信息: 动画工作室 + 主要职位 (AniList 英文职位映射成中文)
      final rows = <String, String>{};
      final studioNames = [
        for (final e in (((m["studios"] as Map?)?["edges"] as List?) ?? const [])
            .whereType<Map>())
          if ((e["node"] as Map?)?["isAnimationStudio"] == true)
            "${(e["node"] as Map)["name"] ?? ""}",
      ].where((s) => s.isNotEmpty).take(2).toList();
      if (studioNames.isNotEmpty) rows["动画制作"] = studioNames.join(" / ");
      const roleMap = <String, String>{
        "Director": "导演",
        "Original Creator": "原作",
        "Original Story": "原作",
        "Series Composition": "系列构成",
        "Character Design": "人物设定",
        "Chief Animation Director": "总作画监督",
        "Music": "音乐",
        "Art Director": "美术监督",
        "Sound Director": "音响监督",
      };
      final staffEdges = ((m["staff"] as Map?)?["edges"] as List?) ?? const [];
      for (final e in staffEdges.whereType<Map>()) {
        final name =
            "${((e["node"] as Map?)?["name"] as Map?)?["full"] ?? ""}".trim();
        final role = "${e["role"] ?? ""}";
        if (name.isEmpty || role.isEmpty) continue;
        for (final part in role.split(",")) {
          final cn = roleMap[part.trim()];
          if (cn == null) continue;
          final old = rows[cn];
          rows[cn] = old == null ? name : "$old / $name";
        }
      }
      final infoRows = <List<String>>[
        for (final k in _infoKeys)
          if ((rows[k] ?? "").isNotEmpty) [k, rows[k]!],
      ].take(14).toList();

      // 角色 + 声优 (日语 CV)
      final chars = <BangumiCharacter>[];
      final charEdges =
          ((m["characters"] as Map?)?["edges"] as List?) ?? const [];
      for (final e in charEdges.whereType<Map>()) {
        final nm =
            "${((e["node"] as Map?)?["name"] as Map?)?["full"] ?? ""}".trim();
        if (nm.isEmpty) continue;
        final role = "${e["role"] ?? ""}".toUpperCase();
        final vas = [
          for (final v in ((e["voiceActors"] as List?) ?? const []).whereType<Map>())
            if ("${(v["name"] as Map?)?["full"] ?? ""}".trim().isNotEmpty)
              "${(v["name"] as Map)["full"]}".trim(),
        ];
        chars.add(BangumiCharacter(
          name: nm,
          relation: role == "MAIN" ? "主角" : "配角",
          actors: vas,
        ));
      }

      return BangumiInfo(
        id: int.tryParse("${m["id"]}") ?? 0,
        name: "${t["native"] ?? t["romaji"] ?? ""}",
        nameCn: "${t["romaji"] ?? ""}",
        summary: desc,
        date: date,
        platform: "TV",
        score: sc / 10,
        rank: 0,
        votes: 0,
        eps: int.tryParse("${m["episodes"] ?? 0}") ?? 0,
        tags: [
          for (final g in ((m["genres"] as List?) ?? const []))
            if ("$g".isNotEmpty) "$g",
        ].take(8).toList(),
        cover: "",
        url: "https://anilist.co/anime/${m["id"]}",
        source: "anilist",
        infobox: infoRows,
        characters: chars,
      );
    } catch (_) {
      return null;
    }
  }

  /// AniList 匹配度: 片名/别名完全相同最高, 其次包含, 再按中日共用汉字二元组重合数
  static int _aniScore(Map m, String kw) {
    final q = _norm(kw);
    if (q.isEmpty) return 0;
    final t = (m["title"] as Map?) ?? const {};
    final names = <String>{
      "${t["native"] ?? ""}",
      "${t["romaji"] ?? ""}",
      "${t["english"] ?? ""}",
      for (final s in ((m["synonyms"] as List?) ?? const [])) "$s",
    }.map(_norm).where((s) => s.isNotEmpty);
    var loose = false;
    for (final n in names) {
      if (n == q) return 100;
      if (n.contains(q) || q.contains(n)) loose = true;
    }
    if (loose) return 60;
    final qb = _bigrams(q);
    var best = 0;
    for (final n in names) {
      final nb = _bigrams(n);
      var hit = 0;
      for (final b in qb) {
        if (nb.contains(b)) hit++;
      }
      if (hit > best) best = hit;
    }
    return best * 6;
  }

  /// 中文标题的二元组 (只取汉字, 用于和日文原名粗略对齐)
  static Set<String> _bigrams(String s) {
    final out = <String>{};
    final rs = s.runes.toList();
    for (var i = 0; i + 1 < rs.length; i++) {
      if (_isCjk(rs[i]) && _isCjk(rs[i + 1])) {
        out.add(String.fromCharCodes([rs[i], rs[i + 1]]));
      }
    }
    return out;
  }

  static bool _isCjk(int c) => c >= 0x4E00 && c <= 0x9FFF;

  /// 按标题吻合度排序: 相同 > 包含 > 其它
  static List<Map<String, dynamic>> _sortByTitle(
      List<Map<String, dynamic>> list, String kw) {
    final k = _norm(kw);
    int score(Map<String, dynamic> it) {
      final names = {_norm("${it["name_cn"] ?? ""}"), _norm("${it["name"] ?? ""}")};
      if (names.contains(k)) return 2;
      for (final n in names) {
        if (n.isNotEmpty && (n.contains(k) || k.contains(n))) return 1;
      }
      return 0;
    }

    final copy = [...list];
    copy.sort((a, b) => score(b).compareTo(score(a)));
    return copy;
  }

  static String _norm(String s) => s
      .toLowerCase()
      .replaceAll(RegExp(r"""[\s:：·.,，。!！?？~～'’"“”()（）\[\]【】\-—_/\\]"""), "");
}