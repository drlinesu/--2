import "package:flutter/material.dart";

import "../core/api_client.dart";
import "../core/local_store.dart";
import "../core/quips.dart";
import "../widgets/loading_view.dart";
import "../widgets/manga_ui.dart";
import "../widgets/meteor_quip.dart";
import "detail_page.dart";
import "search_page.dart";

/// 推荐版块 (对应 Web 版 pageReco)
/// 关键词推荐 (整句描述) + 搜索历史 + 热门题材 + 年度评分榜
class RecoPage extends StatefulWidget {
  const RecoPage({super.key});

  @override
  State<RecoPage> createState() => _RecoPageState();
}

class _RecoPageState extends State<RecoPage> {
  static const _presets = [
    "热血", "治愈", "催泪", "恋爱", "搞笑", "悬疑", "科幻", "奇幻",
    "机战", "校园", "异世界", "运动", "时间循环",
  ];
  static const _histKey = "reco_hist";

  // 页面内缓存: 切走再回来仍保留上次结果
  static List<Map<String, dynamic>> _cacheItems = [];
  static String _cacheKw = "";
  static int _cacheYear = 0;
  static List<Map<String, dynamic>> _cacheYearRows = [];

  final _kwCtrl = TextEditingController();
  final _scroll = ScrollController();

  List<String> _hist = [];
  List<Map<String, dynamic>> _items = [];
  List<Map<String, dynamic>> _yearRows = [];
  List<Map<String, dynamic>> _tiers = [];
  bool _tierLoading = true;
  int _year = DateTime.now().year;
  bool _searching = false;
  bool _yearLoading = false;
  // 连点年份时, 只认最后一次请求的结果 (否则 2026 的数据会盖在 2025 上)
  int _yearSeq = 0;
  String? _err;

  @override
  void initState() {
    super.initState();
    _kwCtrl.text = _cacheKw;
    _items = _cacheItems;
    _yearRows = _cacheYearRows;
    _year = _cacheYear == 0 ? DateTime.now().year : _cacheYear;
    _loadHist();
    _loadCurated();
    _loadYear(_year, useCache: _cacheYear == _year && _cacheYearRows.isNotEmpty);
  }

  @override
  void dispose() {
    _kwCtrl.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _loadHist() async {
    final h = await LocalStore.readStrings(_histKey);
    if (mounted) setState(() => _hist = h);
  }

  Future<void> _pushHist(String kw) async {
    final k = kw.trim();
    if (k.isEmpty) return;
    final arr = [k, ..._hist.where((x) => x != k)].take(12).toList();
    await LocalStore.writeStrings(_histKey, arr);
    if (mounted) setState(() => _hist = arr);
  }

  Future<void> _delHist(String kw) async {
    final arr = _hist.where((x) => x != kw).toList();
    await LocalStore.writeStrings(_histKey, arr);
    if (mounted) setState(() => _hist = arr);
  }

  Future<void> _search(String kw) async {
    final k = kw.trim();
    if (k.isEmpty) {
      showHint(context, "请输入关键词");
      return;
    }
    setState(() {
      _searching = true;
      _err = null;
    });
    await _pushHist(k);
    try {
      final d = await ApiClient.I.data("/api/anime/reco/feature", {"kw": k})
          as Map<String, dynamic>;
      final items = ((d["items"] as List?) ?? [])
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
      _cacheKw = k;
      _cacheItems = items;
      if (mounted) {
        setState(() {
          _items = items;
          _searching = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _err = "$e";
          _searching = false;
        });
      }
    }
  }

  Future<void> _loadYear(int y, {bool useCache = false}) async {
    final seq = ++_yearSeq;
    setState(() {
      _year = y;
      _yearLoading = !useCache;
    });
    if (useCache) return;
    try {
      // v=2: 年度榜算法换过 (名次改用榜单原名次), 旧缓存要作废
      final d = await ApiClient.I.data("/api/anime/reco/year", {"year": y, "v": 2})
          as Map<String, dynamic>;
      final rows = ((d["items"] as List?) ?? [])
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
      if (seq != _yearSeq) return; // 已经点了别的年份, 这次结果作废
      _cacheYear = y;
      _cacheYearRows = rows;
      if (mounted) setState(() {
        _yearRows = rows;
        _yearLoading = false;
      });
    } catch (e) {
      if (mounted && seq == _yearSeq) {
        setState(() => _yearLoading = false);
      }
    }
  }

  /// 编辑精选: 后端按人工片单逐部匹配片源, 分「殿堂级 / 口碑 / 当季热议」
  Future<void> _loadCurated() async {
    try {
      final d = await ApiClient.I.data("/api/anime/reco/curated")
          as Map<String, dynamic>;
      final tiers = <Map<String, dynamic>>[];
      for (final t in ((d["tiers"] as List?) ?? const []).whereType<Map>()) {
        final items = ((t["items"] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
        if (items.isEmpty) continue;
        tiers.add({"name": "${t["name"] ?? ""}", "items": items});
      }
      if (!mounted) return;
      setState(() {
        _tiers = tiers;
        _tierLoading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _tierLoading = false);
    }
  }

  void _openItem(Map<String, dynamic> it) {
    openAnimeDetail(context,
        id: "${it["id"] ?? ""}",
        title: "${it["title"] ?? ""}",
        cover: "${it["cover"] ?? ""}");
  }

  @override
  Widget build(BuildContext context) {
    final years = [for (var i = 0; i < 8; i++) DateTime.now().year - i];
    return Scrollbar(
      controller: _scroll,
      child: CustomScrollView(
        controller: _scroll,
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(20, 20, 20, 0),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
            const Text("关键词推荐",
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900)),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _kwCtrl,
                    maxLength: 60,
                    textInputAction: TextInputAction.search,
                    onSubmitted: _search,
                    decoration: InputDecoration(
                      counterText: "",
                      hintText: "支持整句描述, 如: 想看傲娇又高冷的校园恋爱 / 末世机甲热血战斗...",
                      hintStyle: const TextStyle(fontSize: 12.5, color: kMuted),
                      filled: true,
                      fillColor: Colors.white,
                      contentPadding:
                          const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: const BorderSide(color: kInk, width: 2),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: const BorderSide(color: kJpRed, width: 2),
                      ),
                    ),
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
                const SizedBox(width: 10),
                ToolBtn("推荐", active: true, onTap: () => _search(_kwCtrl.text)),
              ],
            ),
            if (_hist.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final h in _hist)
                    InputChip(
                      label: Text(h, style: const TextStyle(fontSize: 12)),
                      onPressed: () {
                        _kwCtrl.text = h;
                        _search(h);
                      },
                      onDeleted: () => _delHist(h),
                      deleteIcon: const Icon(Icons.close, size: 14),
                      backgroundColor: Colors.white,
                      side: const BorderSide(color: kInk, width: 1.5),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8)),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 14),
            const Text("热门题材",
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: kMuted)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final p in _presets)
                  ToolBtn(p, onTap: () {
                    _kwCtrl.text = p;
                    _search(p);
                  }),
              ],
            ),
                const SizedBox(height: 18),
                ],
              ),
            ),
          ),
          // 编辑精选: 没搜索时展示, 避免把搜索结果挤到后面
          if (_items.isEmpty && _err == null && !_searching) ...[
            const SliverPadding(
              padding: EdgeInsets.fromLTRB(20, 26, 20, 0),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text("编辑精选",
                        style: TextStyle(
                            fontSize: 20, fontWeight: FontWeight.w900)),
                    SizedBox(height: 4),
                    Text("参照 Bangumi 评分与 B 站讨论度整理 · 类型不限",
                        style: TextStyle(fontSize: 12, color: kMuted)),
                  ],
                ),
              ),
            ),
            if (_tierLoading)
              const SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.symmetric(vertical: 30),
                  child: AnimeLoading(),
                ),
              )
            else ...[
              // 每日推荐: 每天从高分片单里换一部, 顶在精选最前面
              if (_dailyPick != null)
                SliverToBoxAdapter(child: _dailyCard(_dailyPick!)),
              for (final t in _tiers) ...[
                SliverToBoxAdapter(child: _tierHeader(t)),
                // 每层按片单顺序整列铺开, 用紧凑列表行, 一屏能扫更多信息
                AnimeSliverList(
                  itemCount: (t["items"] as List).length,
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  itemBuilder: (_, i) {
                    final it = (t["items"] as List)[i] as Map<String, dynamic>;
                    return KeyedSubtree(
                      key: ValueKey("curated-${t["name"]}-$i"),
                      child: _curatedRow(it),
                    );
                  },
                ),
                const SliverToBoxAdapter(child: SizedBox(height: 6)),
              ],
            ],
            const SliverToBoxAdapter(child: SizedBox(height: 10)),
          ],
          if (_searching)
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 36),
                child: AnimeLoading(text: "正在搜索..."),
              ),
            )
          else if (_err != null)
            SliverToBoxAdapter(child: EmptyView(_err!, icon: "⚠️"))
          else if (_items.isEmpty)
            const SliverToBoxAdapter(
                child: EmptyView("输入或点选关键词, 按评分推荐番剧", icon: "🔍"))
          else
            // 懒加载: 只构建视口内的推荐卡片
            AnimeSliverGrid(
              itemCount: _items.length,
              padding: const EdgeInsets.symmetric(horizontal: 20),
              itemBuilder: (_, i) {
                final it = _items[i];
                return AnimeCard(
                  key: ValueKey("reco-${it["id"] ?? i}"),
                  title: "${it["title"] ?? ""}",
                  cover: "${it["cover"] ?? ""}",
                  badge: "NO.${it["rank"] ?? ""}",
                  ep: (it["score"] is num && (it["score"] as num) > 0)
                      ? "⭐${it["score"]}"
                      : "",
                  onTap: () => _openItem(it),
                );
              },
            ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(20, 34, 20, 0),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Text("年度评分榜",
                          style: TextStyle(
                              fontSize: 20, fontWeight: FontWeight.w900)),
                      const SizedBox(width: 12),
                      const Text("按评分排名 · 数据源 Bangumi/AniList",
                          style: TextStyle(fontSize: 12, color: kMuted)),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final y in years)
                        ToolBtn("$y",
                            active: _year == y, onTap: () => _loadYear(y)),
                    ],
                  ),
                  const SizedBox(height: 14),
                ],
              ),
            ),
          ),
          if (_yearLoading)
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 30),
                child: AnimeLoading(text: "正在整理年度榜..."),
              ),
            )
          else if (_yearRows.isEmpty)
            const SliverToBoxAdapter(child: EmptyView("该年份暂无评分数据"))
          else
            // 懒加载: 年度榜可能几十上百条, 只构建视口内的行
            AnimeSliverList(
              itemCount: _yearRows.length,
              padding: const EdgeInsets.symmetric(horizontal: 20),
              itemBuilder: (_, i) => KeyedSubtree(
                key: ValueKey("year-${_yearRows[i]["id"] ?? i}"),
                child: _yearRow(_yearRows[i]),
              ),
            ),
          const SliverToBoxAdapter(child: SizedBox(height: 32)),
        ],
      ),
    );
  }

  /// 今日推荐: 从精选里按评分取前 20 部, 再按日期轮换
  ///
  /// 同一天永远是同一部 (不随刷新跳动), 第二天自动换下一位。
  Map<String, dynamic>? get _dailyPick {
    final all = <Map<String, dynamic>>[
      for (final t in _tiers)
        for (final e in (t["items"] as List)) e as Map<String, dynamic>,
    ];
    if (all.isEmpty) return null;
    final ranked = [...all]..sort((a, b) {
        final sa = (a["score"] as num?)?.toDouble() ?? 0;
        final sb = (b["score"] as num?)?.toDouble() ?? 0;
        return sb.compareTo(sa);
      });
    final pool = ranked.take(20).toList();
    final now = DateTime.now();
    final seed = now.year * 372 + now.month * 31 + now.day;
    return pool[seed % pool.length];
  }

  /// 每日推荐大卡: 封面 + 关键信息 + 一句吐槽 + 直达按钮
  Widget _dailyCard(Map<String, dynamic> it) {
    final now = DateTime.now();
    final score = (it["score"] as num?)?.toDouble() ?? 0;
    final meta = ["${it["year"] ?? ""}", "${it["types"] ?? ""}"]
        .where((s) => s.isNotEmpty)
        .join(" · ");
    final title = "${it["title"] ?? ""}";
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: mangaBox(radius: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  color: kJpRed,
                  child: const Text("今日推荐",
                      style: TextStyle(
                          fontSize: 10,
                          color: Colors.white,
                          fontWeight: FontWeight.w800)),
                ),
                const SizedBox(width: 8),
                Text("${now.month} 月 ${now.day} 日 · 每天换一部",
                    style: const TextStyle(fontSize: 10.5, color: kMuted)),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: CoverImage(
                      url: "${it["cover"] ?? ""}", width: 84, height: 118),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontSize: 15, fontWeight: FontWeight.w900)),
                      if (meta.isNotEmpty) ...[
                        const SizedBox(height: 3),
                        Text(meta,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontSize: 11.5, color: kMuted)),
                      ],
                      if (score > 0) ...[
                        const SizedBox(height: 2),
                        Text("⭐ $score · 口碑推荐",
                            style: const TextStyle(
                                fontSize: 11.5, fontWeight: FontWeight.w700)),
                      ],
                      const SizedBox(height: 6),
                      MeteorQuip(Quips.ofAnime(title),
                          fontSize: 11, maxLines: 2),
                      const SizedBox(height: 8),
                      ToolBtn("去追这部",
                          active: true, onTap: () => _openItem(it)),
                    ],
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 精选条目: 紧凑列表行 (封面 + 标题 + 年份/类型 + 评分), 一屏扫更多
  Widget _curatedRow(Map<String, dynamic> it) {
    final score = (it["score"] as num?)?.toDouble() ?? 0;
    final meta = ["${it["year"] ?? ""}", "${it["types"] ?? ""}"]
        .where((s) => s.isNotEmpty)
        .join(" · ");
    final ep = "${it["ep"] ?? ""}";
    return InkWell(
      onTap: () => _openItem(it),
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: mangaBox(radius: 10),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: CoverImage(
                  url: "${it["cover"] ?? ""}", width: 44, height: 60),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text("${it["title"] ?? ""}",
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 13.5, fontWeight: FontWeight.w700)),
                  if (meta.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(meta,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style:
                            const TextStyle(fontSize: 11.5, color: kMuted)),
                  ],
                  if (ep.isNotEmpty) ...[
                    const SizedBox(height: 1),
                    Text(ep,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style:
                            const TextStyle(fontSize: 10.5, color: kMuted)),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (score > 0)
              Text("⭐ $score",
                  style: const TextStyle(
                      fontSize: 12.5, fontWeight: FontWeight.w700)),
          ],
        ),
      ),
    );
  }

  /// 一层精选的标题行 (条目本身交给下面的列表按顺序铺开)
  Widget _tierHeader(Map<String, dynamic> t) {
    final items = (t["items"] as List);
    final name = "${t["name"]}";
    final desc = _tierDesc[name] ?? "";
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(width: 3, height: 14, color: kJpRed),
              const SizedBox(width: 6),
              Text(name,
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.w900)),
              const SizedBox(width: 8),
              Text("${items.length} 部",
                  style: const TextStyle(fontSize: 11, color: kMuted)),
            ],
          ),
          if (desc.isNotEmpty) ...[
            const SizedBox(height: 5),
            MeteorQuip(desc, fontSize: 10.5, iconSize: 12, maxLines: 1),
          ],
        ],
      ),
    );
  }

  static const Map<String, String> _tierDesc = {
    "殿堂级神作": "不看会遗憾的那一档",
    "口碑佳作": "评分稳、看完不亏",
    "当季热议": "这季弹幕最热闹的",
  };

  Widget _yearRow(Map<String, dynamic> it) {
    final rank = (it["rank"] as num?)?.toInt() ?? 0;
    // playable 是 3.2.4 新增字段; 兜底分支 (按年份筛片源) 没有这个字段,
    // 那种情况只要有 id 就能播
    final flag = (it["playable"] as num?)?.toInt();
    final playable =
        flag == null ? "${it["id"] ?? ""}".isNotEmpty : flag != 0;
    final meta = [
      "${it["year"] ?? ""}",
      if ("${it["eps"] ?? ""}".isNotEmpty) "${it["eps"]} 集",
      if (!playable) "次元1~5 暂未收录",
    ].where((s) => s.isNotEmpty).join(" · ");

    return InkWell(
      onTap: () {
        // 名次来自榜单, 但片源不一定有: 没有就带着这个中文名去搜索
        if (playable) {
          _openItem(it);
          return;
        }
        Navigator.of(context).push(MaterialPageRoute<void>(
          builder: (_) => SearchPage(initialQuery: "${it["title"] ?? ""}"),
        ));
      },
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: mangaBox(radius: 10),
        child: Row(
          children: [
            SizedBox(
              width: 34,
              child: Text(
                "$rank",
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w900,
                  color: rank <= 3 ? kJpRed : kInk,
                ),
              ),
            ),
            const SizedBox(width: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: CoverImage(
                  url: "${it["cover"] ?? ""}", width: 44, height: 60),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text("${it["title"] ?? ""}",
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700)),
                  if (meta.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(meta, style: const TextStyle(fontSize: 11.5, color: kMuted)),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            // 移动端片源没有评分数据, 只在真有分数时显示, 避免整屏 "⭐0"
            if (it["score"] is num && (it["score"] as num) > 0)
              Text("⭐ ${it["score"]}",
                  style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700)),
          ],
        ),
      ),
    );
  }
}
