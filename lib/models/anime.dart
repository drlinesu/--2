/// 番剧数据模型 (对齐现有后端 /api/anime/* 返回结构)
class Anime {
  final String id;
  final String title;
  final String cover;
  final String ep;
  final bool season;

  /// 首页排版用的附加信息 (片源有就带, 没有则为空串)
  final String remark; // 「更新至第09集」
  final String types;  // 「日韩动漫,热血」
  final String year;
  final String region;
  final String desc;

  /// 首播信息 (新番表按它分组)
  final String air;    // 「10-05」
  final int weekday;   // 1=周一 … 7=周日, 0=未知
  final double score;  // 豆瓣评分, 无则 0
  final String tier;   // 编辑精选分层, 非精选为空

  const Anime({
    required this.id,
    required this.title,
    this.cover = "",
    this.ep = "",
    this.season = false,
    this.remark = "",
    this.types = "",
    this.year = "",
    this.region = "",
    this.desc = "",
    this.air = "",
    this.weekday = 0,
    this.score = 0,
    this.tier = "",
  });

  factory Anime.fromJson(Map<String, dynamic> j) => Anime(
        id: "${j["id"] ?? ""}",
        title: "${j["title"] ?? j["name"] ?? ""}",
        cover: "${j["cover"] ?? j["img"] ?? ""}",
        ep: "${j["ep"] ?? ""}",
        season: j["season"] == true,
        remark: "${j["remark"] ?? ""}",
        types: "${j["types"] ?? ""}",
        year: "${j["year"] ?? ""}",
        region: "${j["region"] ?? ""}",
        desc: "${j["desc"] ?? ""}",
        air: "${j["air"] ?? ""}",
        weekday: (j["weekday"] as num?)?.toInt() ?? 0,
        score: (j["score"] as num?)?.toDouble() ?? 0,
        tier: "${j["tier"] ?? ""}",
      );
}

class Episode {
  final String ep;
  final String name;
  const Episode(this.ep, this.name);
}

class AnimeLine {
  final String line;
  final String name;
  final List<Episode> episodes;
  const AnimeLine({required this.line, required this.name, this.episodes = const []});
}

class AnimeDetail {
  final String id;
  final String title;
  final String cover;
  final String desc;
  final List<AnimeLine> lines;

  const AnimeDetail({
    required this.id,
    required this.title,
    this.cover = "",
    this.desc = "",
    this.lines = const [],
  });
}
