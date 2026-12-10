import "package:flutter/material.dart";

import "../core/api_client.dart";
import "../models/anime.dart";
import "../widgets/loading_view.dart";
import "../widgets/manga_ui.dart";
import "../widgets/motion.dart";
import "detail_page.dart";

/// 分类版块 (对应 Web 版 pageCatalog)
/// 类型筛选 + 排序切换 + 番剧网格 + 滚动加载下一页
class CatalogPage extends StatefulWidget {
  const CatalogPage({super.key});

  @override
  State<CatalogPage> createState() => _CatalogPageState();
}

class _CatalogPageState extends State<CatalogPage> {
  final _scroll = ScrollController();

  List<Anime> _items = [];
  List<List<String>> _genres = [];
  List<String> _common = [];
  List<List<String>> _orders = const [
    ["time", "最新"],
    ["hot", "热门"],
  ];

  String _genre = "";
  String _order = "time";
  int _page = 1;
  bool _hasMore = false;
  bool _loading = true;
  bool _loadingMore = false;
  String? _err;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _load(reset: true);
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_hasMore || _loading || _loadingMore) return;
    if (_scroll.position.pixels >= _scroll.position.maxScrollExtent - 400) {
      _load(reset: false);
    }
  }

  Future<void> _load({required bool reset}) async {
    if (reset) {
      setState(() {
        _loading = true;
        _err = null;
        _page = 1;
      });
    } else {
      setState(() => _loadingMore = true);
    }

    try {
      final d = await ApiClient.I.data("/api/anime/catalog", {
        "page": reset ? 1 : _page + 1,
        "genre": _genre,
        "order": _order,
      }) as Map<String, dynamic>;

      final raw = (d["items"] as List? ?? []);
      final items = <Anime>[];
      final seenTitle = <String>{
        if (!reset) for (final a in _items) _key(a.title),
      };
      for (final e in raw.whereType<Map>()) {
        final a = Anime.fromJson(Map<String, dynamic>.from(e));
        // 只留日韩番, 并按标题去重 (同一部番常被多个渠道收录)
        if (a.title.isEmpty || !_isJpKr(a)) continue;
        if (!seenTitle.add(_key(a.title))) continue;
        items.add(a);
      }

      // 类型表只在「全部」时下发, 切到具体类型后保留原来的 chips
      final gs = ((d["genres"] as List?) ?? [])
          .whereType<List>()
          .map((e) => e.map((x) => "$x").toList())
          .where((g) => g.length > 1 && _isJpKrName(g[1]))
          .toList();

      setState(() {
        if (gs.isNotEmpty) _genres = gs;
        final cs = ((d["common_genres"] as List?) ?? const [])
            .whereType<List>()
            .map((e) => e.isEmpty ? "" : "${e.last}")
            .where((e) => e.isNotEmpty)
            .toList();
        if (cs.isNotEmpty) _common = cs;
        _orders = ((d["orders"] as List?) ?? [])
            .whereType<List>()
            .map((e) => e.map((x) => "$x").toList())
            .toList();
        if (_orders.isEmpty) _orders = const [
          ["time", "最新"],
          ["hot", "热门"],
        ];
        _items = reset ? items : [..._items, ...items];
        _page = reset ? 1 : _page + 1;
        _hasMore = d["has_more"] == true;
        _loading = false;
        _loadingMore = false;
      });
    } catch (e) {
      setState(() {
        _err = "$e";
        _loading = false;
        _loadingMore = false;
      });
    }
  }

  void _switchGenre(String g) {
    if (_genre == g) return;
    setState(() => _genre = g);
    _load(reset: true);
  }

  void _switchOrder(String o) {
    if (_order == o) return;
    setState(() => _order = o);
    _load(reset: true);
  }

  @override
  Widget build(BuildContext context) {
    return Scrollbar(
      controller: _scroll,
      child: CustomScrollView(
        controller: _scroll,
        slivers: [
          SliverToBoxAdapter(child: _head()),
          if (_loading)
            const SliverFillRemaining(
              hasScrollBody: false,
              child: AnimeLoading(),
            )
          else if (_err != null)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: EmptyView(_err!, icon: "⚠️"),
              ),
            )
          else if (_items.isEmpty)
            const SliverToBoxAdapter(child: EmptyView("该分类暂无番剧"))
          else
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 20),
              sliver: SliverGrid(
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 3,
                  childAspectRatio: 0.62,
                  crossAxisSpacing: 6,
                  mainAxisSpacing: 10,
                ),
                delegate: SliverChildBuilderDelegate(
                  (_, i) => _card(_items[i], i),
                  childCount: _items.length,
                  addAutomaticKeepAlives: false,
                ),
              ),
            ),
          if (_loadingMore)
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 18),
                child: Center(
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2.5, color: kJpRed),
                  ),
                ),
              ),
            ),
          if (!_loading && !_hasMore && _items.isNotEmpty)
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.only(bottom: 24),
                child: Center(
                  child: Text("— 已经到底啦 —",
                      style: TextStyle(fontSize: 12, color: kMuted)),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 标题去重键: 去掉空白与标点, 只比较字面
  static String _key(String s) => s
      .toLowerCase()
      .replaceAll(RegExp(r"""[\s:：·.,，。、!！?？~～'’"“”()（）\[\]【】\-—_/\\]"""), "");

  /// 只要日韩番: types/region 带「日韩/日本/韩国」的保留, 明确国产/欧美的排除
  static bool _isJpKr(Anime a) {
    final t = "${a.types} ${a.region}";
    if (t.contains("日韩") || t.contains("日本") || t.contains("韩国")) return true;
    const excl = ["国产", "欧美", "美国", "大陆", "港台", "里番", "伦理", "福利"];
    return !excl.any(t.contains);
  }

  /// 分类名过滤: 只留日韩类目
  static bool _isJpKrName(String t) {
    if (t.contains("日韩") || t.contains("日本") || t.contains("韩国")) return true;
    const excl = ["国产", "欧美", "美国", "大陆", "港台", "里番", "伦理", "福利"];
    return !excl.any(t.contains) && (t.contains("动漫") || t.contains("动画"));
  }

  Widget _head() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(_genre.isEmpty ? "全部番剧" : _genre,
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w900)),
          const SizedBox(height: 10),
          SizedBox(
            height: 32,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                _chip("全部", _genre.isEmpty, () => _switchGenre("")),
                const SizedBox(width: 8),
                for (final g in _genres) ...[
                  _chip(g.length > 1 ? g[1] : g.first,
                      _genre == (g.length > 1 ? g[1] : g.first),
                      () => _switchGenre(g.length > 1 ? g[1] : g.first)),
                  const SizedBox(width: 8),
                ],
              ],
            ),
          ),
          const SizedBox(height: 8),
          if (_common.isNotEmpty)
            SizedBox(
              height: 32,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  for (final g in _common) ...[
                    _chip(g, _genre == g, () => _switchGenre(g)),
                    const SizedBox(width: 8),
                  ],
                ],
              ),
            ),
          if (_common.isNotEmpty) const SizedBox(height: 8),
          Row(
            children: [
              for (final o in _orders) ...[
                _chip(o.length > 1 ? o[1] : o.first, _order == o.first,
                    () => _switchOrder(o.first)),
                const SizedBox(width: 8),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _chip(String label, bool on, VoidCallback onTap) => PressScale(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: on ? kJpRed : Colors.white,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: on ? Colors.white : kInk,
            ),
          ),
        ),
      );

  /// 紧凑卡片 (与首页一致: 竖版封面 + 集数角标 + 两行标题)
  Widget _card(Anime a, int i) {
    return FadeSlideIn(
      delay: Duration(milliseconds: 16 * (i % 9)),
      child: PressScale(
        onTap: () => openAnimeDetail(context,
            id: a.id, title: a.title, cover: a.cover),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    CoverImage(url: a.cover),
                    if (a.ep.isNotEmpty)
                      Positioned(
                        right: 0,
                        bottom: 0,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 4, vertical: 1),
                          color: const Color(0xB3000000),
                          child: Text(
                            a.ep,
                            style: const TextStyle(
                                fontSize: 9,
                                color: Colors.white,
                                fontWeight: FontWeight.w600),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 5),
            Text(
              a.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                  fontSize: 10.5, height: 1.2, fontWeight: FontWeight.w600),
            ),
            // 题材标签 (热血 / 恋爱 / 校园…) — 标签为空时不留空行
            if (a.types.isNotEmpty) ...[
              const SizedBox(height: 2),
              Text(
                a.types,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 9, color: kMuted),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
