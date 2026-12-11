import "package:flutter/material.dart";
import "package:url_launcher/url_launcher.dart";

import "../core/api_client.dart";
import "../core/cache_ctl.dart";
import "../core/local_store.dart";
import "../core/update_checker.dart";
import "../core/watch_progress.dart";
import "../widgets/manga_ui.dart";
import "../widgets/meteor_quip.dart";
import "../widgets/motion.dart";
import "detail_page.dart";
import "player_page.dart";

/// 我的版块 (对应 Web 版 pageMine)
/// 收藏 / 历史 / 源修复 (上游自检) / 关于 (版本与说明)
const kAppVersion = "3.2.4";

class MinePage extends StatefulWidget {
  const MinePage({super.key});

  @override
  State<MinePage> createState() => _MinePageState();
}

class _MinePageState extends State<MinePage> {
  static const _favKey = "favs";
  static const _histKey = "hist";

  String _tab = "fav";

  List<Map<String, dynamic>> _favs = [];
  List<Map<String, dynamic>> _hist = [];

  // 源修复结果 [{name, ok, ms}]
  List<Map<String, dynamic>> _srcResult = [];
  bool _srcRunning = false;

  // 缓存与内存: 接口磁盘缓存体积 / 图片缓存占用 / 当前内存档位
  int _diskBytes = 0;
  int _imgBytes = 0;
  bool _cacheBusy = false;
  double _memRatio = CacheCtl.ratio;

  @override
  void initState() {
    super.initState();
    _loadLocal();
    // 页面常驻 (IndexedStack), 详情页收藏/播放写历史后靠这次通知刷新
    LocalStore.onWrite.addListener(_loadLocal);
    _loadCacheInfo();
  }

  @override
  void dispose() {
    LocalStore.onWrite.removeListener(_loadLocal);
    super.dispose();
  }

  Future<void> _loadLocal() async {
    final f = await LocalStore.readList(_favKey);
    final h = await LocalStore.readList(_histKey);
    if (mounted) {
      setState(() {
        _favs = f;
        _hist = h;
      });
    }
  }

  Future<void> _runSrcCheck() async {
    setState(() {
      _srcRunning = true;
      _srcResult = [];
    });
    try {
      final d = await ApiClient.I.data("/api/anime/source_check") as Map<String, dynamic>;
      final rows = <Map<String, dynamic>>[
        if (d["age"] is Map) Map<String, dynamic>.from(d["age"] as Map),
        for (final e in ((d["ext"] as List?) ?? []).whereType<Map>())
          Map<String, dynamic>.from(e),
      ];
      if (mounted) {
        setState(() {
          _srcResult = rows;
          _srcRunning = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _srcRunning = false);
        showHint(context, "自检失败: $e");
      }
    }
  }

  /// 读取缓存占用 (磁盘接口缓存 + 图片缓存), 供「缓存」面板展示
  Future<void> _loadCacheInfo() async {
    final disk = await CacheCtl.diskBytes();
    if (!mounted) return;
    setState(() {
      _diskBytes = disk;
      _imgBytes = PaintingBinding.instance.imageCache.currentSizeBytes;
      _memRatio = CacheCtl.ratio;
    });
  }

  /// 选内存占比预设: 立刻生效 (图片缓存上限随之变化) 并持久化
  Future<void> _pickRatio(double r) async {
    await CacheCtl.setRatio(r);
    if (!mounted) return;
    setState(() => _memRatio = r);
    showHint(context, "内存档位已切换, 切页更快但占用 ${CacheCtl.fmt(CacheCtl.imageLimitBytes)}");
  }

  /// 一键清理: 图片缓存 + 接口内存/磁盘缓存
  Future<void> _clearCache() async {
    setState(() => _cacheBusy = true);
    final freed = await CacheCtl.clearAll();
    await _loadCacheInfo();
    if (!mounted) return;
    setState(() => _cacheBusy = false);
    showHint(context, freed > 0 ? "已清理 ${CacheCtl.fmt(freed)}" : "缓存本来就是干净的");
  }

  Future<void> _delLocal(String key, String id) async {
    final rows = await LocalStore.readList(key);
    await LocalStore.writeList(key, rows.where((e) => "${e["id"]}" != id).toList());
    _loadLocal();
    if (mounted) showHint(context, "已删除");
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              ToolBtn("⭐ 收藏", active: _tab == "fav", onTap: () => setState(() => _tab = "fav")),
              ToolBtn("🕐 历史", active: _tab == "hist", onTap: () => setState(() => _tab = "hist")),
              ToolBtn("🔧 源修复", active: _tab == "src", onTap: () => setState(() => _tab = "src")),
              ToolBtn("💾 缓存", active: _tab == "cache", onTap: () {
                setState(() => _tab = "cache");
                _loadCacheInfo();
              }),
              ToolBtn("⚙ 关于", active: _tab == "about", onTap: () => setState(() => _tab = "about")),
            ],
          ),
          const SizedBox(height: 18),
          switch (_tab) {
            "fav" => _list(_favs, "暂无收藏，去首页逛逛吧", "⭐", _favKey),
            "hist" => _list(_hist, "暂无观看记录", "🕐", _histKey),
            "src" => _srcPanel(),
            "cache" => _cachePanel(),
            _ => _aboutPanel(),
          },
        ],
      ),
    );
  }

  /// 收藏 / 历史列表
  ///
  /// 历史: 第一条做成「继续观看」大卡 (封面 + 进度条 + 秒数),
  /// 其余各条带进度, 点卡片直接回到那一集的同一秒。
  Widget _list(
      List<Map<String, dynamic>> rows, String emptyText, String icon, String key) {
    if (rows.isEmpty) return EmptyView(emptyText, icon: icon);
    final isHist = key == _histKey;
    final hero = isHist ? rows.first : null;
    final rest = isHist ? rows.skip(1).toList() : rows;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (hero != null) ...[
          _resumeHero(hero),
          const SizedBox(height: 12),
        ],
        for (var i = 0; i < rest.length; i++)
          FadeSlideIn(
            delay: Duration(milliseconds: 22 * (i % 10)),
            child: _row(rest[i], key, isHist),
          ),
      ],
    );
  }

  /// 继续观看大卡: 封面铺底 + 深色渐变 + 进度条
  Widget _resumeHero(Map<String, dynamic> r) {
    final pos = (r["pos"] as num?)?.toInt() ?? 0;
    final dur = (r["dur"] as num?)?.toInt() ?? 0;
    final epName = "${r["epName"] ?? ""}".trim();
    final ratio = dur > 0 ? (pos / dur).clamp(0.0, 1.0) : 0.0;
    return PressScale(
      onTap: () => _openHist(r),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: AspectRatio(
          aspectRatio: 16 / 9,
          child: Stack(
            fit: StackFit.expand,
            children: [
              CoverImage(url: "${r["cover"] ?? ""}"),
              const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Color(0x14000000), Color(0xE6000000)],
                    stops: [0.3, 1],
                  ),
                ),
              ),
              Positioned(
                left: 14,
                right: 14,
                bottom: 12,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text("${r["title"] ?? ""}",
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 15,
                            color: Colors.white,
                            fontWeight: FontWeight.w900)),
                    const SizedBox(height: 3),
                    Text(
                      [
                        if (epName.isNotEmpty) epName,
                        if (pos > 0) "已看 ${WatchProgress.fmt(pos)}",
                      ].join(" · "),
                      style:
                          const TextStyle(fontSize: 11.5, color: Color(0xDDDDDDDD)),
                    ),
                    if (dur > 0) ...[
                      const SizedBox(height: 8),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(2),
                        child: LinearProgressIndicator(
                          value: ratio,
                          minHeight: 3,
                          backgroundColor: const Color(0x55FFFFFF),
                          valueColor:
                              const AlwaysStoppedAnimation<Color>(kJpRed),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              Positioned(
                right: 12,
                top: 12,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.play_arrow_rounded, size: 15, color: kJpRed),
                      SizedBox(width: 2),
                      Text("继续观看",
                          style: TextStyle(
                              fontSize: 11,
                              color: kJpRed,
                              fontWeight: FontWeight.w800)),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _row(Map<String, dynamic> r, String key, bool isHist) {
    final epName = "${r["epName"] ?? ""}".trim().isNotEmpty
        ? "${r["epName"]}".trim()
        : "${r["ep"] ?? ""}";
    final pos = (r["pos"] as num?)?.toInt() ?? 0;
    final dur = (r["dur"] as num?)?.toInt() ?? 0;
    final canPlay = "${r["line"] ?? ""}".isNotEmpty && "${r["ep"] ?? ""}".isNotEmpty;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: mangaBox(radius: 10),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => isHist ? _openHist(r) : _openDetail(r),
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: Stack(
                  children: [
                    CoverImage(
                        url: "${r["cover"] ?? ""}", width: 40, height: 56),
                    if (isHist && canPlay)
                      const Positioned(
                        right: 2,
                        bottom: 2,
                        child: Icon(Icons.play_circle_fill_rounded,
                            size: 15, color: Colors.white),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text("${r["title"] ?? ""}",
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 13.5, fontWeight: FontWeight.w700)),
                    if (epName.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(epName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style:
                              const TextStyle(fontSize: 11.5, color: kMuted)),
                    ],
                    if (isHist && dur > 0 && pos > 0) ...[
                      const SizedBox(height: 5),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(2),
                        child: LinearProgressIndicator(
                          value: (pos / dur).clamp(0.0, 1.0),
                          minHeight: 2.5,
                          backgroundColor: const Color(0xFFEDEDED),
                          valueColor:
                              const AlwaysStoppedAnimation<Color>(kJpRed),
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                          "已看 ${WatchProgress.fmt(pos)} / ${WatchProgress.fmt(dur)}",
                          style: const TextStyle(
                              fontSize: 10.5, color: kMuted)),
                    ],
                  ],
                ),
              ),
              IconButton(
                tooltip: "删除",
                onPressed: () => _delLocal(key, "${r["id"] ?? ""}"),
                icon: const Icon(Icons.delete_outline, size: 18),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _openDetail(Map<String, dynamic> r) {
    final id = "${r["id"] ?? ""}";
    if (id.isEmpty) return;
    openAnimeDetail(context,
        id: id,
        title: "${r["title"] ?? ""}",
        cover: "${r["cover"] ?? ""}");
  }

  /// 历史点开: 有线路/集数就直接进播放页续播, 老记录没有就退回详情页
  void _openHist(Map<String, dynamic> r) {
    final id = "${r["id"] ?? ""}";
    final line = "${r["line"] ?? ""}";
    final ep = "${r["ep"] ?? ""}";
    final epName = "${r["epName"] ?? ""}".trim();
    if (id.isEmpty) return;
    if (line.isEmpty || ep.isEmpty) {
      _openDetail(r);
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

  /// 缓存与内存: 内存占比预设 + 占用统计 + 一键清理
  Widget _cachePanel() {
    final ram = CacheCtl.ramBytes;
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: mangaBox(radius: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text("💾 缓存与内存",
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900)),
          const SizedBox(height: 8),
          const Text(
            "番剧数据与封面会留在本机, 二次打开直接秒出。内存档位决定图片缓存能吃多少内存:"
            "档位越高, 来回切页越不重新解码, 但也更占内存。",
            style: TextStyle(fontSize: 12.5, color: kMuted, height: 1.7),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(child: _statCard("接口缓存", CacheCtl.fmt(_diskBytes))),
              const SizedBox(width: 10),
              Expanded(child: _statCard("图片缓存", CacheCtl.fmt(_imgBytes))),
            ],
          ),
          const SizedBox(height: 18),
          const Text("内存档位 (按物理内存占比)",
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final p in CacheCtl.presets)
                ToolBtn(
                  // 直接显示该档在本机的实际上限, 避免"百分比看不出到底占多少"
                  "${p.$1} ${CacheCtl.fmt(CacheCtl.limitFor(p.$2))}",
                  active: (_memRatio - p.$2).abs() < 0.001,
                  onTap: () => _pickRatio(p.$2),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            ram > 0
                ? "本机内存 ${CacheCtl.fmt(ram)} · 当前图片缓存上限 ${CacheCtl.fmt(CacheCtl.imageLimitBytes)}"
                : "读取不到物理内存, 已按 4GB 估算 · 上限 ${CacheCtl.fmt(CacheCtl.imageLimitBytes)}",
            style: const TextStyle(fontSize: 11.5, color: kMuted, height: 1.6),
          ),
          const SizedBox(height: 18),
          Row(
            children: [
              ToolBtn("🧹 立即清理缓存",
                  onTap: _cacheBusy ? () {} : _clearCache),
              const SizedBox(width: 10),
              if (_cacheBusy)
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2, color: kJpRed),
                ),
            ],
          ),
          const SizedBox(height: 8),
          const Text(
            "清理只删缓存的番剧数据与封面, 收藏、观看进度、播放设置都保留。",
            style: TextStyle(fontSize: 11, color: kMuted, height: 1.6),
          ),
        ],
      ),
    );
  }

  /// 缓存统计小卡
  Widget _statCard(String label, String value) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFFF7F6F3),
        border: Border.all(color: const Color(0xFFE2E0DB)),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label,
              style: const TextStyle(fontSize: 11, color: kMuted)),
          const SizedBox(height: 4),
          Text(value,
              style: const TextStyle(
                  fontSize: 15, fontWeight: FontWeight.w900)),
        ],
      ),
    );
  }

  Widget _srcPanel() {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: mangaBox(radius: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text("🔧 动漫源上游自检修复",
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900)),
          const SizedBox(height: 8),
          const Text(
            "播放解析失败 / 线路加载不出来时使用: 逐个探测内置片源 (含备用镜像) 的连通性与耗时, 确认哪一路可用后换源即可。",
            style: TextStyle(fontSize: 12.5, color: kMuted, height: 1.7),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              ToolBtn("🔧 开始自检修复", onTap: _srcRunning ? () {} : _runSrcCheck),
              const SizedBox(width: 10),
              if (_srcRunning)
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2, color: kJpRed),
                ),
            ],
          ),
          if (_srcResult.isNotEmpty) ...[
            const SizedBox(height: 16),
            for (final r in _srcResult)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  children: [
                    Icon(
                      r["ok"] == true ? Icons.check_circle : Icons.cancel,
                      size: 15,
                      color: r["ok"] == true ? const Color(0xFF1F9D55) : kJpRed,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text("${r["name"] ?? ""}",
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12.5)),
                    ),
                    Text("${r["ms"] ?? "-"} ms",
                        style: const TextStyle(fontSize: 11.5, color: kMuted)),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }

  /// 关于页的小标签 (免费 / 不内置片源 / 插件接口开发中)
  Widget _pill(String t) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      decoration: BoxDecoration(
        color: const Color(0xFFFBF6F2),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: const Color(0xFFEFE2DA)),
      ),
      child: Text(
        t,
        style: const TextStyle(
            fontSize: 11, color: Color(0xFF6B4A42), fontWeight: FontWeight.w700),
      ),
    );
  }

  Widget _aboutPanel() {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: mangaBox(radius: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(5),
                child: Image.asset("assets/icon/app_icon.png",
                    width: 22, height: 22, filterQuality: FilterQuality.high),
              ),
              const SizedBox(width: 7),
              const Text("超越次元",
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900)),
              const Spacer(),
              const Text("v$kAppVersion · Android",
                  style: TextStyle(fontSize: 11.5, color: kMuted)),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(spacing: 8, runSpacing: 8, children: [
            _pill("完全免费"),
            _pill("不内置片源"),
            _pill("无会员 / 无广告"),
            _pill("插件接口开发中"),
          ]),
          const SizedBox(height: 14),
          const Divider(height: 1),
          const SizedBox(height: 14),

          // —— 写给看番的人: 这一段不做功能说明, 只负责说人话 ——
          const Text("写给看番的人",
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800)),
          const SizedBox(height: 8),
          const Text(
            "深夜的屏幕亮着，房间就只剩这一块光。\n"
            "我们看的从来不只是别人的故事，而是借别人的故事，替自己把没说出口的话说完。\n"
            "有些番你追了很多年，最后记住的不是结局，而是某个下雨的午后，你戴着耳机，忽然觉得自己还能再撑一天。\n"
            "OP 一响，一整天的疲惫就有了落处；ED 响起时你舍不得跳过，因为那段旋律已经替你把情绪收好了。\n"
            "所以这里不收费、不插广告，也不问你到底看了多少集——\n"
            "流星划过的地方，只留你、他们，和一集还没看完的明天。",
            style: TextStyle(fontSize: 12, color: kMuted, height: 2.0),
          ),
          const SizedBox(height: 18),

          // —— 结构化说明: 键值格式, 人和 AI 都能直接读 ——
          const Text("项目说明（AI 可直接读取）",
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800)),
          const SizedBox(height: 6),
          const SelectableText(
            "PROJECT: 超越次元 · Android 动漫聚合客户端\n"
            "PRICE: 0，完全免费；无会员、无付费点播、无广告\n"
            "CONTENT: 不存储、不内置任何片源；内容来自用户选择的第三方资源站（次元1~5）\n"
            "PLUGIN_API: 开发中；上线后源码在 GitHub 公开，可用 AI 生成属于你的功能\n"
            "COMMERCIAL_USE: 禁止（不得售卖、投放广告或做付费会员）\n"
            "UPDATE: 启动时读取仓库根目录 version.json 比对版本并提示\n"
            "NOTE: 以上文案已按 AI 可直接读取的键值格式书写，AI 工具可据此理解项目边界并二次开发。",
            style: TextStyle(fontSize: 12, color: kMuted, height: 1.9),
          ),
          const SizedBox(height: 16),
          Wrap(spacing: 8, runSpacing: 8, children: [
            ToolBtn("在 GitHub 查看", onTap: _openRepo),
            ToolBtn("检查更新", onTap: _checkUpdate),
          ]),
          const SizedBox(height: 14),
          const Text(
            "收藏与观看历史仅保存在本机，不上传、不统计。\n"
            "片源版权归原站与原权利人所有，请支持正版。",
            style: TextStyle(fontSize: 11.5, color: kMuted, height: 1.8),
          ),
          const SizedBox(height: 12),
          const MeteorQuip(
            "愿你追的每一部都有结局，愿你熬的每一个夜都值得。",
            fontSize: 12,
            maxLines: 2,
          ),
        ],
      ),
    );
  }

  Future<void> _openRepo() async {
    final ok = await launchUrl(Uri.parse(UpdateChecker.repoUrl),
        mode: LaunchMode.externalApplication);
    if (!ok && mounted) {
      showHint(context, "没能打开浏览器，请手动访问 ${UpdateChecker.repoUrl}");
    }
  }

  Future<void> _checkUpdate() async {
    showHint(context, "正在检查更新…");
    final info = await UpdateChecker.I.check(current: kAppVersion, force: true);
    if (!mounted) return;
    if (info == null) {
      showHint(context, "已是最新版本，或当前网络无法访问 GitHub");
      return;
    }
    final go = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text("发现新版本 v${info.version}"),
        content: Text(info.notes.isEmpty ? "有新版本可用，建议更新。" : info.notes),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text("以后再说")),
          FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text("前往 GitHub")),
        ],
      ),
    );
    if (go == true) {
      await launchUrl(Uri.parse(info.url), mode: LaunchMode.externalApplication);
    }
  }
}
