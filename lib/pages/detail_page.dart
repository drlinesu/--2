import "dart:async";

import "package:flutter/material.dart";

import "../core/api_client.dart";
import "../core/download_manager.dart";
import "../core/local_store.dart";
import "../core/quips.dart";
import "../core/vod_api.dart";
import "../core/watch_progress.dart";
import "../widgets/loading_view.dart";
import "../widgets/manga_ui.dart";
import "../widgets/meteor_quip.dart";
import "../widgets/motion.dart";
import "player_page.dart";

/// 打开番剧详情页 (列表卡片统一入口)
Future<void> openAnimeDetail(
  BuildContext context, {
  required String id,
  String title = "",
  String cover = "",
}) {
  if (id.isEmpty) {
    showHint(context, "该条目缺少片源 id, 无法进入详情");
    return Future.value();
  }
  return Navigator.of(context).push(
    fadeRoute<void>(
      DetailPage(id: id, fallbackTitle: title, fallbackCover: cover),
    ),
  );
}

/// 番剧详情页 (对应 Web 版 pageDetail)
/// 封面 + 信息 + 简介 + 线路切换 + 剧集网格 -> 解析真实片源后进入播放页
class DetailPage extends StatefulWidget {
  const DetailPage({
    super.key,
    required this.id,
    this.fallbackTitle = "",
    this.fallbackCover = "",
  });

  final String id;
  final String fallbackTitle;
  final String fallbackCover;

  @override
  State<DetailPage> createState() => _DetailPageState();
}

class _DetailPageState extends State<DetailPage> {
  Map<String, dynamic>? _d;
  List<Map<String, dynamic>> _lines = [];
  int _lineIdx = 0;

  /// 用户是否手动点过线路 (没点过时, 聚合排序后默认落在最干净的渠道)
  bool _linePicked = false;
  bool _loading = true;
  bool _expanded = false;
  String? _err;
  String? _playing; // 正在解析的剧集 key

  bool _fav = false;

  /// 上次看到哪儿 (有记录时按钮变成「继续观看」)
  Map<String, dynamic>? _resume;

  @override
  void initState() {
    super.initState();
    _load();
    _checkFav();
    unawaited(_loadResume());
  }

  Future<void> _loadResume() async {
    final r = await WatchProgress.latest(widget.id);
    if (mounted) setState(() => _resume = r);
  }

  Future<void> _checkFav() async {
    final rows = await LocalStore.readList("favs");
    final hit = rows.any((e) => "${e["id"]}" == widget.id);
    if (mounted) setState(() => _fav = hit);
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _err = null;
    });
    try {
      final d = await ApiClient.I.data("/api/anime/detail", {"id": widget.id})
          as Map<String, dynamic>;
      final lines = ((d["lines"] as List?) ?? [])
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
      if (mounted) {
        setState(() {
          _d = d;
          _lines = lines;
          _lineIdx = 0;
          _loading = false;
        });
        // 线路聚合在后台补, 不挡详情首屏
        unawaited(_loadAgg(d));
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _err = "$e";
          _loading = false;
        });
      }
    }
  }

  /// 跨片源聚合线路: 其它站点上的同名片, 线路一并补进来 (对齐电脑端)
  Future<void> _loadAgg(Map<String, dynamic> d) async {
    try {
      final agg = await ApiClient.I.data("/api/anime/agg_lines", {
        "id": widget.id,
        "title": "${d["title"] ?? widget.fallbackTitle}",
      });
      final extra = ((agg is Map ? agg["lines"] : null) as List?) ?? const [];
      if (!mounted || extra.isEmpty) return;
      setState(() {
        final merged = [
          ..._lines,
          ...extra.whereType<Map>().map((e) => Map<String, dynamic>.from(e)),
        ];
        // 无贴片广告的站优先: 按渠道干净度做稳定排序 (同渠道保持原线路顺序),
        // 排完重编「次元1/2/3…」, 默认线路自然落在最干净的那条
        final keyed = [
          for (var i = 0; i < merged.length; i++) (i, merged[i])
        ];
        keyed.sort((a, b) {
          final r = MobileVod.cleanRank(_chOf(a.$2))
              .compareTo(MobileVod.cleanRank(_chOf(b.$2)));
          return r != 0 ? r : a.$1.compareTo(b.$1);
        });
        final sorted = [for (final e in keyed) e.$2];
        for (var i = 0; i < sorted.length; i++) {
          // 无广告的站排前面, 名字上直接标出来, 不用点进去才知道
          final tag = MobileVod.hasKnownAds(_chOf(sorted[i])) ? " · 含广告" : " · 无广告";
          sorted[i]["name"] = "次元${i + 1}$tag";
        }
        final cur = _lineIdx < _lines.length ? "${_lines[_lineIdx]["line"]}" : "";
        _lines = sorted;
        if (_linePicked) {
          final idx = sorted.indexWhere((e) => "${e["line"]}" == cur);
          _lineIdx = idx < 0 ? 0 : idx;
        } else {
          // 用户没手动选过: 直接落到最干净的渠道, 打开就是无广告线路
          _lineIdx = 0;
        }
      });
    } catch (_) {
      // 聚合失败不影响主线路
    }
  }

  /// 一条线路属于哪个渠道: 优先 channel 字段, 老数据从 "x0@3" 尾巴取
  static int _chOf(Map<String, dynamic> l) {
    final v = l["channel"];
    if (v is int) return v;
    return int.tryParse("${l["line"] ?? ""}".split("@").last) ?? 99;
  }

  Future<void> _toggleFav() async {
    final rows = await LocalStore.readList("favs");
    if (rows.any((e) => "${e["id"]}" == widget.id)) {
      await LocalStore.writeList(
          "favs", rows.where((e) => "${e["id"]}" != widget.id).toList());
      if (mounted) {
        setState(() => _fav = false);
        showHint(context, "已取消收藏");
      }
    } else {
      await LocalStore.writeList("favs", [
        {
          "id": widget.id,
          "title": _title,
          "cover": _cover,
          "ep": "",
        },
        ...rows,
      ]);
      if (mounted) {
        setState(() => _fav = true);
        showHint(context, "已加入收藏");
      }
    }
  }

  String get _title {
    final t = "${_d?["title"] ?? ""}".trim();
    return t.isEmpty ? widget.fallbackTitle : t;
  }

  String get _cover {
    final c = "${_d?["cover"] ?? ""}".trim();
    return c.isEmpty ? widget.fallbackCover : c;
  }

  /// 播放按钮文案: 有记录时直接告诉用户上次看到第几集、第几秒
  String get _resumeText {
    final r = _resume;
    if (r == null) return "▶ 从第一集开始";
    final pos = (r["pos"] as num?)?.toInt() ?? 0;
    if (pos < 5) return "▶ 从第一集开始";
    final epName = "${r["epName"] ?? ""}".trim();
    return "▶ 继续看${epName.isEmpty ? "" : " $epName"} · ${WatchProgress.fmt(pos)}";
  }

  /// 从当前线路第一集开始
  void _playFirst() {
    if (_lines.isEmpty) {
      showHint(context, "该番剧暂无可用线路");
      return;
    }
    final eps = (_lines[_lineIdx]["episodes"] as List?) ?? const [];
    if (eps.isEmpty) {
      showHint(context, "该线路暂无剧集");
      return;
    }
    _play(_lines[_lineIdx], Map<String, dynamic>.from(eps.first as Map));
  }

  /// 继续观看: 按记录里的线路 / 集数找到对应条目
  void _playResume() {
    final r = _resume;
    if (r == null || _lines.isEmpty || _playing != null) return;
    final lineId = "${r["line"] ?? ""}";
    final epId = "${r["ep"] ?? ""}";
    var lineIdx = _lines.indexWhere((e) => "${e["line"]}" == lineId);
    if (lineIdx < 0) lineIdx = _lineIdx.clamp(0, _lines.length - 1);
    final eps = ((_lines[lineIdx]["episodes"] as List?) ?? [])
        .whereType<Map>()
        .toList();
    if (eps.isEmpty) {
      _playFirst();
      return;
    }
    var ep = eps.first;
    for (final e in eps) {
      if ("${e["ep"]}" == epId) {
        ep = e;
        break;
      }
    }
    _play(_lines[lineIdx], Map<String, dynamic>.from(ep));
  }

  Future<void> _play(Map<String, dynamic> line, Map<String, dynamic> ep) async {
    final key = "${line["line"]}-${ep["ep"]}";
    setState(() => _playing = key);
    try {
      final r = await ApiClient.I.data("/api/anime/play", {
        "id": widget.id,
        "line": "${line["line"]}",
        "ep": "${ep["ep"]}",
      }) as Map<String, dynamic>;

      final url = "${r["url"] ?? ""}";
      if (url.isEmpty) throw Exception("未取到播放地址");

      // 写入观看历史 (带上线路 / 集数, 「我的」里可以直接点回来继续看)
      final hist = await LocalStore.readList("hist");
      await LocalStore.writeList("hist", [
        {
          "id": widget.id,
          "title": _title,
          "cover": _cover,
          "line": "${line["line"]}",
          "ep": "${ep["ep"]}",
          "epName": "${ep["name"] ?? ep["ep"]}",
          "pos": 0,
          "dur": 0,
          "ts": DateTime.now().millisecondsSinceEpoch,
        },
        ...hist.where((e) => "${e["id"]}" != widget.id),
      ]);

      if (!mounted) return;
      setState(() => _playing = null);

      // 多片源链: 当前线路优先, 其余线路按同名集匹配, 直链缺省时由播放页现场解析
      final srcs = <PlaySource>[
        PlaySource(
          label: "${line["name"] ?? "线路"}",
          url: url,
          page: "${r["page"] ?? ""}",
          // 带上 id/线路/剧集: 播放页要靠它拉选集与详情, 缺了就会显示"暂无可选集数"
          id: widget.id,
          line: "${line["line"]}",
          ep: "${ep["ep"]}",
        ),
      ];
      for (final l in _lines) {
        if ("${l["line"]}" == "${line["line"]}") continue;
        final eps = (l["episodes"] as List?) ?? const [];
        Map<String, dynamic>? hit;
        for (final e in eps.whereType<Map>()) {
          if ("${e["name"]}" == "${ep["name"]}") {
            hit = Map<String, dynamic>.from(e);
            break;
          }
        }
        if (hit == null) continue;
        srcs.add(PlaySource(
          label: "${l["name"] ?? "线路"}",
          id: widget.id,
          line: "${l["line"]}",
          ep: "${hit["ep"]}",
        ));
      }

      await Navigator.of(context).push(fadeRoute<void>(
        PlayerPage(
          title: "$_title · ${ep["name"] ?? ""}",
          cover: _cover,
          sources: srcs,
        ),
      ));
      // 从播放页回来: 刷新「继续观看」按钮与选集上的历史标记
      unawaited(_loadResume());
    } catch (e) {
      if (mounted) {
        setState(() => _playing = null);
        showHint(context, "解析失败: $e");
      }
    }
  }

  Future<void> _download(Map<String, dynamic> line, Map<String, dynamic> ep) async {
    try {
      // 移动端下载在本机完成: 先解析出直链, 再交给本地下载队列
      final r = await ApiClient.I.data("/api/anime/play", {
        "id": widget.id,
        "line": "${line["line"]}",
        "ep": "${ep["ep"]}",
      }) as Map<String, dynamic>;
      final url = "${r["url"] ?? ""}";
      if (url.isEmpty) throw Exception("未取到播放地址");
      await DownloadManager.I.enqueue(
        url: url,
        title: _title,
        ep: "${ep["name"] ?? ""}",
        cover: _cover,
      );
      if (mounted) showHint(context, "已加入下载队列, 可在「下载」版块查看进度");
    } catch (e) {
      if (mounted) showHint(context, "下载启动失败: $e");
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: kPaper,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
              child: Row(
                children: [
                  ToolBtn("‹ 返回", onTap: () => Navigator.of(context).pop()),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      _title.isEmpty ? "详情" : _title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
                    ),
                  ),
                  ToolBtn(_fav ? "★ 已收藏" : "☆ 收藏",
                      active: _fav, onTap: _toggleFav),
                ],
              ),
            ),
            Expanded(child: _body()),
          ],
        ),
      ),
    );
  }

  Widget _body() {
    if (_loading) {
      return const AnimeLoading();
    }
    if (_err != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            EmptyView("详情加载失败\n$_err", icon: "⚠️"),
            ToolBtn("↻ 重试", onTap: _load),
          ],
        ),
      );
    }
    final d = _d!;
    final meta = [
      if ("${d["year"] ?? ""}".isNotEmpty) "${d["year"]}",
      if ("${d["region"] ?? ""}".isNotEmpty) "${d["region"]}",
      if ("${d["status"] ?? ""}".isNotEmpty) "${d["status"]}",
      if ("${d["types"] ?? ""}".isNotEmpty) "${d["types"]}",
    ];
    final intro = "${d["intro"] ?? ""}";
    // 手机竖屏时封面收窄, 否则右侧信息列只剩 100dp 左右, 按钮会被挤到溢出
    final narrow = MediaQuery.sizeOf(context).width < 600;
    final coverW = narrow ? 118.0 : 200.0;
    final coverH = narrow ? 165.0 : 280.0;

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 28),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 封面 + 概要
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: coverW,
                height: coverH,
                decoration: mangaBox(radius: 12),
                clipBehavior: Clip.antiAlias,
                child: CoverImage(url: _cover),
              ),
              const SizedBox(width: 18),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(_title,
                        style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w900)),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final m in meta)
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 3),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              border: Border.all(color: kInk, width: 1.5),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(m,
                                style: const TextStyle(
                                    fontSize: 11.5, fontWeight: FontWeight.w700)),
                          ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    if (intro.isNotEmpty)
                      GestureDetector(
                        onTap: () => setState(() => _expanded = !_expanded),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(intro,
                                maxLines: _expanded ? 20 : 4,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontSize: 13, height: 1.7, color: Color(0xFF333333))),
                            const SizedBox(height: 4),
                            Text(_expanded ? "收起 ▲" : "展开 ▼",
                                style: const TextStyle(fontSize: 12, color: kJpRed)),
                          ],
                        ),
                      ),
                    const SizedBox(height: 12),
                    // 每部番固定一句吐槽 (按片名哈希取, 刷新也不会变)
                    MeteorQuip(Quips.ofAnime(_title),
                        fontSize: 12, color: const Color(0xFF555555)),
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        Flexible(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Row(
                              children: [
                                ToolBtn(
                                  _resumeText,
                                  active: true,
                                  onTap:
                                      _resume != null ? _playResume : _playFirst,
                                ),
                                if (_resumeText != "▶ 从第一集开始") ...[
                                  const SizedBox(width: 10),
                                  GestureDetector(
                                    onTap: _playing == null ? _playFirst : null,
                                    child: const Text("从头看",
                                        style: TextStyle(
                                            fontSize: 12,
                                            color: kMuted,
                                            decoration:
                                                TextDecoration.underline)),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 24),
          // 线路切换
          if (_lines.isNotEmpty) ...[
            const Text("播放线路",
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w900)),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (var i = 0; i < _lines.length; i++)
                  PressScale(
                    onTap: () => setState(() {
                      _lineIdx = i;
                      _linePicked = true;
                    }),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 160),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 7),
                      decoration: BoxDecoration(
                        color: i == _lineIdx ? kJpRed : Colors.white,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        "${_lines[i]["name"] ?? "线路${i + 1}"}",
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: i == _lineIdx ? Colors.white : kInk,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 18),
            const Text("选集",
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w900)),
            const SizedBox(height: 10),
            _episodes(),
          ] else
            const EmptyView("该番剧暂无可用线路", icon: "📺"),
        ],
      ),
    );
  }

  /// 该集是不是上次看到的位置 (选集里挂一个历史小图标)
  bool _isResumeEp(Map line, Map ep) {
    final r = _resume;
    if (r == null) return false;
    if ("${r["line"]}" != "${line["line"]}") return false;
    if ("${r["ep"]}" != "${ep["ep"]}") return false;
    return ((r["pos"] as num?)?.toInt() ?? 0) >= 5;
  }

  Widget _episodes() {
    final line = _lines[_lineIdx];
    final eps = ((line["episodes"] as List?) ?? [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
    if (eps.isEmpty) return const EmptyView("该线路暂无剧集");

    return LayoutBuilder(
      builder: (_, c) {
        final w = (c.maxWidth - 8) / 2;
        return Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final ep in eps)
              SizedBox(
                width: w,
                child: PressScale(
                  onTap: _playing == null ? () => _play(line, ep) : null,
                  child: Container(
                    height: 40,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      children: [
                        if (_isResumeEp(line, ep))
                          const Padding(
                            padding: EdgeInsets.only(right: 4),
                            child: Icon(Icons.history_rounded,
                                size: 13, color: kJpRed),
                          ),
                        Expanded(
                          child: Text(
                            "${ep["name"] ?? ep["ep"]}",
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontSize: 12, fontWeight: FontWeight.w600),
                          ),
                        ),
                        if (_playing == "${line["line"]}-${ep["ep"]}")
                          const SizedBox(
                            width: 13,
                            height: 13,
                            child: CircularProgressIndicator(
                                strokeWidth: 2, color: kJpRed),
                          )
                        else
                          GestureDetector(
                            onTap: () => _download(line, ep),
                            child: const Padding(
                              padding: EdgeInsets.only(left: 6),
                              child: Icon(Icons.download_outlined,
                                  size: 15, color: kMuted),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
