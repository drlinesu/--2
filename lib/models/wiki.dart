/// 游戏 Wiki 站点 (GameKee 聚合, 对齐 Web 版 _WIKIS 配置)
class WikiSite {
  /// GameKee 路径段, 空串表示全站首页
  final String slug;

  /// 漫画印章代表字 (图标加载失败时的回退)
  final String mark;
  final String name;
  final String desc;
  final String icon;

  const WikiSite({
    required this.slug,
    required this.mark,
    required this.name,
    required this.desc,
    this.icon = "",
  });
}

const kWikiSites = <WikiSite>[
  WikiSite(
    slug: "ys",
    mark: "原",
    name: "原神",
    desc: "提瓦特图鉴 · 角色攻略",
    icon: "https://ys.mihoyo.com/favicon.ico",
  ),
  WikiSite(
    slug: "sr",
    mark: "星",
    name: "崩坏:星穹铁道",
    desc: "星穹列车 · 开拓攻略",
    icon: "https://sr.mihoyo.com/favicon.ico",
  ),
  WikiSite(
    slug: "zzz",
    mark: "绝",
    name: "绝区零",
    desc: "新艾利都 · 绳匠手册",
    icon: "https://zzz.mihoyo.com/favicon.ico",
  ),
  WikiSite(
    slug: "ba",
    mark: "碧",
    name: "碧蓝档案",
    desc: "基沃托斯 · 老师图鉴",
    icon: "https://webcnstatic.yostar.net/ba_cn_web/prod/web/favicon.png",
  ),
  WikiSite(
    slug: "bh3",
    mark: "崩",
    name: "崩坏3",
    desc: "休伯利安 · 舰团手册",
    icon: "https://bh3.mihoyo.com/favicon.ico",
  ),
  WikiSite(
    slug: "ak",
    mark: "舟",
    name: "明日方舟",
    desc: "罗德岛 · 干员档案",
    icon: "https://ak.hypergryph.com/favicon.ico",
  ),
  WikiSite(
    slug: "wuwa",
    mark: "鸣",
    name: "鸣潮",
    desc: "今州城 · 共鸣者攻略",
    icon: "https://mc.kurogames.com/favicon.ico",
  ),
  WikiSite(
    slug: "",
    mark: "全",
    name: "全部 Wiki",
    desc: "GameKee 全站百科",
    icon: "https://www.gamekee.com/favicon.ico",
  ),
];
