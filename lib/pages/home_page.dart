import "dart:async";
import "dart:math" as math;

import "package:flutter/material.dart";

import "../core/api_client.dart";
import "../core/local_store.dart";
import "../core/quips.dart";
import "../core/watch_progress.dart";
import "../models/anime.dart";
import "../widgets/loading_view.dart";
import "../widgets/manga_ui.dart";
import "../widgets/meteor_quip.dart";
import "../widgets/motion.dart";
import "detail_page.dart";
import "player_page.dart";
import "search_page.dart";

/// 首页 · 移动端流式排版
///
/// 参考主流追番 App (MI 动漫一类) 的首屏结构:
///   顶部标题栏 -> 大图轮播 -> 分类快捷筛选 -> 横向新番卡 -> 双列推荐网格
/// 全部区块共用同一份首页数据, 切换分类只做本地过滤, 不再请求网络。
class HomePage extends StatefulWidget {
  const HomePage({super.key, this.onOpenAnime});
  final void Function(Anime a)? onOpenAnime;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  List<Anime> _all = const [];
  bool _loading = true;
  String? _err;

  // 轮播
  final PageController _pc = PageController(viewportFraction: 0.86);
  Timer? _autoTimer;
  int _bannerIdx = 0;

  // 无限下拉: 首屏之后按分类接口翻页, 只收日韩番
  final ScrollController _scroll = ScrollController();
  int _morePage = 0;
  bool _loadingMore = false;
  bool _hasMore = true;

  /// 继续观看 (本机观看历史, 有记录才显示这一排)
  List<Map<String, dynamic>> _recent = const [];

  /// 本季新番表 (后端已按首播星期分组) 与编辑精选
  List<Map<String, dynamic>> _seasonGroups = const [];
  String _seasonName = "";
  bool _seasonLoading = true;
  List<Anime> _curated = const [];
  bool _curatedLoading = true;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _load();
    _loadRecent();
    // 季度表要并发打 15 个请求 (5 源 × 3 页), 让首页先出画再补,
    // 否则首次打开时"首页 + 季度表"一起压上来, 首屏会明显卡住
    Future.delayed(const Duration(milliseconds: 600), () {
      if (mounted) _loadSeason();
    });
    // 编辑精选要逐部去各站匹配 (首次约 36 次查询), 排在首页之后,
    // 先让用户看到列表, 再慢慢补精选, 首屏体感快很多
    Future.delayed(const Duration(milliseconds: 900), () {
      if (mounted) _loadCurated();
    });
    // 从播放页回来 / 写入新进度时刷新这一排
    LocalStore.onWrite.addListener(_loadRecent);
  }

  @override
  void dispose() {
    LocalStore.onWrite.removeListener(_loadRecent);
    _autoTimer?.cancel();
    _pc.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _loadRecent() async {
    final rows = await WatchProgress.recent(limit: 10);
    if (!mounted) return;
    setState(() => _recent = rows);
  }

  void _onScroll() {
    if (!_hasMore || _loadingMore || _loading) return;
    if (!_scroll.hasClients) return;
    if (_scroll.position.pixels >= _scroll.position.maxScrollExtent - 600) {
      _loadMore();
    }
  }

  /// 继续往下拉: 用分类接口的「热门」翻页, 过滤日韩并去重
  Future<void> _loadMore() async {
    if (_loadingMore || !_hasMore) return;
    setState(() => _loadingMore = true);
    try {
      final j = await ApiClient.I.data("/api/anime/catalog", {
        "page": _morePage + 2,
        "genre": "",
        "order": "hot",
      });
      final raw = (j["items"] as List?) ?? const [];
      final seen = {for (final a in _all) _key(a.title)};
      final add = raw
          .whereType<Map>()
          .map((e) => Anime.fromJson(Map<String, dynamic>.from(e)))
          .where((a) => a.title.isNotEmpty && _isJpKr(a))
          .where((a) => seen.add(_key(a.title)))
          .toList();
      if (!mounted) return;
      setState(() {
        _morePage += 1;
        _all = [..._all, ...add];
        _hasMore = j["has_more"] == true;
        _loadingMore = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loadingMore = false;
        _hasMore = false;
      });
    }
  }

  Future<void> _load() async {
    try {
      final j = await ApiClient.I.getJson("/api/anime/home");
      final raw = (j["list"] ?? j["items"] ?? j["data"] ?? []) as List;
      final list = raw
          .whereType<Map>()
          .map((e) => Anime.fromJson(Map<String, dynamic>.from(e)))
          .where((a) => a.title.isNotEmpty && _isJpKr(a))
          .toList();
      if (!mounted) return;
      setState(() {
        _all = list;
        _loading = false;
        _err = null;
      });
      _startBanner();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _err = "$e";
        _loading = false;
      });
    }
  }

  Future<void> _refresh() async {
    setState(() {
      _seasonLoading = true;
      _curatedLoading = true;
    });
    await Future.wait([_load(), _loadSeason(), _loadCurated()]);
  }

  /// 本季新番表: 后端按首播日筛出本季后按星期分组, 这里只做地区过滤
  Future<void> _loadSeason() async {
    try {
      final d = await ApiClient.I.data("/api/anime/season") as Map<String, dynamic>;
      final groups = <Map<String, dynamic>>[];
      for (final g in ((d["groups"] as List?) ?? const []).whereType<Map>()) {
        final items = ((g["items"] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => Anime.fromJson(Map<String, dynamic>.from(e)))
            .where((a) => a.title.isNotEmpty && _isJpKr(a))
            .toList();
        if (items.isEmpty) continue;
        groups.add({"label": "${g["label"] ?? ""}", "items": items});
      }
      if (!mounted) return;
      setState(() {
        _seasonGroups = groups;
        _seasonName = "${d["season"] ?? ""}";
        _seasonLoading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _seasonLoading = false);
    }
  }

  /// 编辑精选: 片源按人工片单逐部匹配, 首次稍慢 (后端缓存 6 小时)
  Future<void> _loadCurated() async {
    try {
      final d = await ApiClient.I.data("/api/anime/reco/curated")
          as Map<String, dynamic>;
      final items = ((d["items"] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => Anime.fromJson(Map<String, dynamic>.from(e)))
          .where((a) => a.title.isNotEmpty)
          .toList();
      if (!mounted) return;
      setState(() {
        _curated = items;
        _curatedLoading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _curatedLoading = false);
    }
  }

  /// 轮播自动播放: 每 4 秒换一张, 手指拖动时由 PageView 自己接管
  void _startBanner() {
    _autoTimer?.cancel();
    if (_banners.length < 2) return;
    _autoTimer = Timer.periodic(const Duration(seconds: 4), (_) {
      if (!mounted || !_pc.hasClients) return;
      final next = (_bannerIdx + 1) % _banners.length;
      _pc.animateToPage(
        next,
        duration: const Duration(milliseconds: 420),
        curve: Curves.easeOutCubic,
      );
    });
  }

  /// 去重键: 去掉空白与标点, 避免同一部番被多个渠道重复收录
  static String _key(String s) => s
      .toLowerCase()
      .replaceAll(RegExp(r"""[\s:：·.,，。、!！?？~～'’"“”()（）\[\]【】\-—_/\\]"""), "");

  /// 只要日韩番: 片源的 types/region 里带「日韩 / 日本 / 韩国」的才保留
  static bool _isJpKr(Anime a) {
    final t = "${a.types} ${a.region}";
    if (t.contains("日韩") || t.contains("日本") || t.contains("韩国")) return true;
    // 片源没标地区时, 只要不是明确的国产/欧美/里番, 按日番处理
    const excl = ["国产", "欧美", "美国", "大陆", "港台", "里番"];
    return !excl.any(t.contains);
  }

  List<Anime> get _filtered => _all;

  List<Anime> get _banners => _all.take(5).toList();

  void _open(Anime a) {
    if (widget.onOpenAnime != null) {
      widget.onOpenAnime!(a);
      return;
    }
    openAnimeDetail(context, id: a.id, title: a.title, cover: a.cover);
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const SingleChildScrollView(
        padding: EdgeInsets.all(20),
        child: AnimeGridSkeleton(),
      );
    }
    if (_err != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.cloud_off_outlined, size: 34),
              const SizedBox(height: 10),
              const Text("加载失败",
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
              const SizedBox(height: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: SelectableText(_err!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 12, color: kMuted)),
              ),
              const SizedBox(height: 14),
              ToolBtn("重试", onTap: () {
                setState(() {
                  _loading = true;
                  _err = null;
                });
                _load();
              }),
            ],
          ),
        ),
      );
    }
    if (_all.isEmpty) return const EmptyView("暂无数据", icon: "🍥");

    final list = _filtered;
    final rail = list.take(12).toList();
    final rest = list.length > 12 ? list.sublist(12) : list;
    final seasonCount = _seasonGroups.fold<int>(
        0, (n, g) => n + ((g["items"] as List?)?.length ?? 0));

    return RefreshIndicator(
      color: kJpRed,
      onRefresh: _refresh,
      child: CustomScrollView(
        controller: _scroll,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverToBoxAdapter(child: _header()),
          // 继续观看: 本机有历史时排在最上面, 点一下回到上次那一秒
          if (_recent.isNotEmpty)
            SliverToBoxAdapter(child: _continueRail()),
          if (rail.isNotEmpty)
            SliverToBoxAdapter(child: _banner(rail)),
          // 本季新番: 按首播星期分组, 周一 → 周日
          if (_seasonGroups.isNotEmpty) ...[
            SliverToBoxAdapter(child: _sectionTitle(
                _seasonName.isEmpty ? "本季新番" : "$_seasonName 新番表",
                "按首播日分组 · $seasonCount 部")),
            for (final g in _seasonGroups)
              SliverToBoxAdapter(child: _dayGroup(
                  "${g["label"] ?? ""}", (g["items"] as List).cast<Anime>())),
          ] else if (_seasonLoading) ...[
            SliverToBoxAdapter(
                child: _sectionTitle("本季新番", "正在整理新番表…")),
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 22),
                child: AnimeLoading(compact: true),
              ),
            ),
          ] else if (rail.isNotEmpty) ...[
            SliverToBoxAdapter(child: _sectionTitle("本季新番", "${rail.length} 部")),
            SliverToBoxAdapter(child: _rail(rail)),
          ],
          // 编辑精选: 口碑片单命中片源的结果, 没拿到就退回首页原始列表
          SliverToBoxAdapter(child: _sectionTitle(
              _curated.isNotEmpty ? "编辑精选" : "为你推荐",
              _curated.isNotEmpty
                  ? "B站热议 × 业界口碑 · ${_curated.length} 部"
                  : "${rest.length} 部")),
          if (_curatedLoading && _curated.isEmpty)
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 26),
                child: AnimeLoading(compact: true),
              ),
            )
          else if (_curated.isNotEmpty)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 14),
              sliver: SliverGrid(
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 3,
                  childAspectRatio: 0.62,
                  crossAxisSpacing: 6,
                  mainAxisSpacing: 10,
                ),
                delegate: SliverChildBuilderDelegate(
                  (context, i) => _card(_curated[i], i),
                  childCount: _curated.length,
                  addAutomaticKeepAlives: false,
                ),
              ),
            )
          else
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 14),
              sliver: SliverGrid(
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 3,
                  childAspectRatio: 0.62,
                  crossAxisSpacing: 6,
                  mainAxisSpacing: 10,
                ),
                delegate: SliverChildBuilderDelegate(
                  (context, i) => _card(rest[i], i),
                  childCount: rest.length,
                  addAutomaticKeepAlives: false,
                ),
              ),
            ),
          if (_curated.isNotEmpty) ...[
            SliverToBoxAdapter(child: _sectionTitle("最新收录", "${rest.length} 部")),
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
                  (context, i) => _card(rest[i], i),
                  childCount: rest.length,
                  addAutomaticKeepAlives: false,
                ),
              ),
            ),
          ],
          SliverToBoxAdapter(child: _moreFooter()),
        ],
      ),
    );
  }

  /// 一天一组: 星期标签 + 横向新番卡
  Widget _dayGroup(String label, List<Anime> items) {
    if (items.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: kInk,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(label,
                    style: const TextStyle(
                        fontSize: 10,
                        color: Colors.white,
                        fontWeight: FontWeight.w800)),
              ),
              const SizedBox(width: 6),
              Text("${items.length} 部",
                  style: const TextStyle(fontSize: 10, color: kMuted)),
            ],
          ),
        ),
        _rail(items),
      ],
    );
  }

  /// 继续观看横排: 封面铺底 + 进度条, 一眼看出看到哪了
  Widget _continueRail() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionTitle("继续观看", "接着上次看到的地方"),
        SizedBox(
          height: 96,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
            itemCount: _recent.length,
            separatorBuilder: (_, __) => const SizedBox(width: 8),
            itemBuilder: (_, i) => _continueCard(_recent[i]),
          ),
        ),
      ],
    );
  }

  Widget _continueCard(Map<String, dynamic> r) {
    final pos = (r["pos"] as num?)?.toInt() ?? 0;
    final dur = (r["dur"] as num?)?.toInt() ?? 0;
    final epName = "${r["epName"] ?? ""}".trim();
    return SizedBox(
      width: 168,
      child: PressScale(
        onTap: () => _openRecent(r),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(9),
          child: Stack(
            fit: StackFit.expand,
            children: [
              CoverImage(url: "${r["cover"] ?? ""}"),
              const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Color(0x00000000), Color(0xD9000000)],
                    stops: [0.35, 1],
                  ),
                ),
              ),
              Positioned(
                left: 8,
                right: 8,
                bottom: 7,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text("${r["title"] ?? ""}",
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 11.5,
                            color: Colors.white,
                            fontWeight: FontWeight.w800)),
                    const SizedBox(height: 2),
                    Text(
                      [
                        if (epName.isNotEmpty) epName,
                        if (pos > 0) WatchProgress.fmt(pos),
                      ].join(" · "),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 9.5, color: Color(0xFFD8D8D8)),
                    ),
                    if (dur > 0) ...[
                      const SizedBox(height: 4),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(2),
                        child: LinearProgressIndicator(
                          value: (pos / dur).clamp(0.0, 1.0),
                          minHeight: 2,
                          backgroundColor: const Color(0x55FFFFFF),
                          valueColor:
                              const AlwaysStoppedAnimation<Color>(kJpRed),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const Positioned(
                right: 7,
                top: 7,
                child: Icon(Icons.play_circle_fill_rounded,
                    size: 18, color: Colors.white70),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _openRecent(Map<String, dynamic> r) {
    final id = "${r["id"] ?? ""}";
    final line = "${r["line"] ?? ""}";
    final ep = "${r["ep"] ?? ""}";
    final epName = "${r["epName"] ?? ""}".trim();
    if (id.isEmpty) return;
    if (line.isEmpty || ep.isEmpty) {
      openAnimeDetail(context,
          id: id,
          title: "${r["title"] ?? ""}",
          cover: "${r["cover"] ?? ""}");
      return;
    }
    Navigator.of(context).push(fadeRoute<void>(PlayerPage(
      title: "${r["title"] ?? ""}${epName.isEmpty ? "" : " · $epName"}",
      cover: "${r["cover"] ?? ""}",
      sources: [
        PlaySource(
          label: epName.isEmpty ? "第$ep 集" : epName,
          id: id,
          line: line,
          ep: ep,
        ),
      ],
    )));
  }

  /// 列表底部: 加载中 / 到底了
  Widget _moreFooter() {
    if (_loadingMore) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 18),
        child: Center(
          child: SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(strokeWidth: 2.4, color: kJpRed),
          ),
        ),
      );
    }
    if (!_hasMore) {
      return const Padding(
        padding: EdgeInsets.only(bottom: 24),
        child: Center(
          child: Text("— 已经到底啦 —",
              style: TextStyle(fontSize: 12, color: kMuted)),
        ),
      );
    }
    return const SizedBox(height: 30);
  }

  /// 紧凑卡片 (贴近 Kazumi: 轻圆角封面 + 一行小标题, 无粗描边硬阴影)
  ///
  /// 不在每张卡上挂入场动画: 首页一次要铺 100+ 张, 上百个隐式动画同时跑
  /// 会让首屏和滚动都掉帧 (这正是"第一次用很卡"的主因之一)。
  Widget _card(Anime a, [int i = 0]) {
    final tag = _epTag(a);
    return PressScale(
      onTap: () => _open(a),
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
                  if (tag.isNotEmpty)
                    Positioned(
                      right: 0,
                      bottom: 0,
                      child: Container(
                        padding:
                            const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                        color: const Color(0xB3000000),
                        child: Text(
                          tag,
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
        ],
      ),
    );
  }

  /// 集数角标: 优先用 remark 里的「第N集」, 退化到 ep
  String _epTag(Anime a) {
    if (a.ep.isNotEmpty) return a.ep;
    final m = RegExp(r"第\s*(\d+)\s*[集话話]").firstMatch(a.remark);
    if (m != null) return "第${m.group(1)}集";
    return "";
  }

  Widget _header() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 4, 2),
      child: Row(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: Image.asset(
              "assets/icon/app_icon.png",
              width: 26,
              height: 26,
              filterQuality: FilterQuality.high,
            ),
          ),
          const SizedBox(width: 7),
          const Text("超越次元",
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w900)),
          const Spacer(),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
            decoration: BoxDecoration(
              color: const Color(0xFF1F9D55),
              borderRadius: BorderRadius.circular(20),
            ),
            child: Text("${_all.length} 部",
                style: const TextStyle(
                    fontSize: 9.5,
                    color: Colors.white,
                    fontWeight: FontWeight.w700)),
          ),
          IconButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const SearchPage()),
            ),
            icon: const Icon(Icons.search_rounded, size: 18),
            visualDensity: VisualDensity.compact,
            tooltip: "搜索",
          ),
          IconButton(
            onPressed: () {
              setState(() => _loading = true);
              _load();
            },
            icon: const Icon(Icons.refresh_rounded, size: 18),
            visualDensity: VisualDensity.compact,
            tooltip: "刷新",
          ),
        ],
      ),
    );
  }

  Widget _banner(List<Anime> list) {
    final items = _banners.isEmpty ? list : _banners;
    final h = math.min(150.0, math.max(120.0, MediaQuery.of(context).size.width * 0.40));
    return Column(
      children: [
        SizedBox(
          height: h,
          child: PageView.builder(
            controller: _pc,
            itemCount: items.length,
            onPageChanged: (i) => setState(() => _bannerIdx = i),
            itemBuilder: (_, i) => _bannerCard(items[i]),
          ),
        ),
        const SizedBox(height: 8),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            for (var i = 0; i < items.length; i++)
              AnimatedContainer(
                duration: const Duration(milliseconds: 220),
                margin: const EdgeInsets.symmetric(horizontal: 3),
                width: i == _bannerIdx ? 16 : 6,
                height: 6,
                decoration: BoxDecoration(
                  color: i == _bannerIdx ? kJpRed : const Color(0xFFCFCFCF),
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
          ],
        ),
      ],
    );
  }

  Widget _bannerCard(Anime a) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
      child: GestureDetector(
        onTap: () => _open(a),
        child: Container(
          decoration: mangaBox(radius: 10),
          clipBehavior: Clip.antiAlias,
          child: Stack(
            fit: StackFit.expand,
            children: [
              CoverImage(url: a.cover),
              // 底部渐变遮罩, 保证白字在任何封面上都可读
              const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.center,
                    end: Alignment.bottomCenter,
                    colors: [Color(0x00000000), Color(0xE6000000)],
                  ),
                ),
              ),
              Positioned(
                left: 10,
                right: 44,
                bottom: 8,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (a.remark.isNotEmpty)
                      Container(
                        padding:
                            const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                        decoration: BoxDecoration(
                          color: kJpRed,
                          borderRadius: BorderRadius.circular(3),
                        ),
                        child: Text(a.remark,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontSize: 8.5,
                                color: Colors.white,
                                fontWeight: FontWeight.w800)),
                      ),
                    const SizedBox(height: 4),
                    Text(
                      a.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 14,
                          color: Colors.white,
                          fontWeight: FontWeight.w900),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      [
                        if (a.year.isNotEmpty) a.year,
                        if (a.region.isNotEmpty) a.region,
                        if (a.types.isNotEmpty) a.types.split(",").first,
                      ].join(" · "),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 10, color: Color(0xFFDDDDDD)),
                    ),
                  ],
                ),
              ),
              Positioned(
                right: 8,
                bottom: 8,
                child: Container(
                  width: 28,
                  height: 28,
                  decoration: const BoxDecoration(
                      color: Colors.white, shape: BoxShape.circle),
                  child: const Icon(Icons.play_arrow_rounded,
                      size: 18, color: kJpRed),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }


  Widget _sectionTitle(String title, String sub) {
    // 标题下补一句吐槽 (流星图标 + 弹幕口吻), 让分区不像表格
    final quip = Quips.sectionOf(title).isNotEmpty
        ? Quips.sectionOf(title)
        : (title.contains("新番")
            ? Quips.sectionOf("本季新番")
            : (title.contains("推荐") ? Quips.sectionOf("编辑精选") : ""));
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(width: 3, height: 13, color: kJpRed),
              const SizedBox(width: 6),
              Text(title,
                  style: const TextStyle(
                      fontSize: 13.5, fontWeight: FontWeight.w900)),
              const SizedBox(width: 6),
              Expanded(
                child: Text(sub,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 10.5, color: kMuted)),
              ),
            ],
          ),
          if (quip.isNotEmpty) ...[
            const SizedBox(height: 4),
            MeteorQuip(quip, fontSize: 10.5, iconSize: 12, maxLines: 1),
          ],
        ],
      ),
    );
  }

  /// 横向滑动的新番卡
  Widget _rail(List<Anime> list) {
    return SizedBox(
      height: 152,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 2, 12, 4),
        itemCount: list.length,
        separatorBuilder: (_, __) => const SizedBox(width: 4),
        itemBuilder: (_, i) {
          final a = list[i];
          final tag = _epTag(a);
          return SizedBox(
            width: 84,
            child: PressScale(
              onTap: () => _open(a),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    height: 112,
                    decoration: mangaBox(radius: 8),
                    clipBehavior: Clip.antiAlias,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        CoverImage(url: a.cover),
                        // 首播日 (新番表用, 片源没给日期则不显示)
                        if (a.air.isNotEmpty)
                          Positioned(
                            left: 0,
                            top: 0,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 4, vertical: 1),
                              color: const Color(0xB3000000),
                              child: Text(a.air,
                                  style: const TextStyle(
                                      fontSize: 8.5,
                                      color: Colors.white,
                                      fontWeight: FontWeight.w700)),
                            ),
                          ),
                        if (tag.isNotEmpty)
                          Positioned(
                            right: 0,
                            bottom: 0,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 5, vertical: 2),
                              color: kJpRed,
                              child: Text(tag,
                                  style: const TextStyle(
                                      fontSize: 9.5,
                                      color: Colors.white,
                                      fontWeight: FontWeight.w800)),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    a.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 10.5, height: 1.2, fontWeight: FontWeight.w600),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
