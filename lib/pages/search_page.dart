import "package:flutter/material.dart";

import "../core/api_client.dart";
import "../models/anime.dart";
import "../widgets/loading_view.dart";
import "../widgets/manga_ui.dart";
import "../widgets/motion.dart";
import "detail_page.dart";

/// 搜索页: 顶部输入框 + 3 列紧凑结果网格 (与首页同一套卡片密度)
class SearchPage extends StatefulWidget {
  const SearchPage({super.key, this.initialQuery = ""});

  /// 进入即搜的关键词 (年度榜里片源暂未收录的条目会带名字跳进来)
  final String initialQuery;

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  final TextEditingController _ctl = TextEditingController();
  final FocusNode _focus = FocusNode();

  List<Anime> _res = const [];
  bool _loading = false;
  String? _err;
  String _kw = "";

  @override
  void initState() {
    super.initState();
    _ctl.addListener(_onText);
    final init = widget.initialQuery.trim();
    if (init.isNotEmpty) _ctl.text = init;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (init.isNotEmpty) {
        _go(init);
      } else {
        _focus.requestFocus();
      }
    });
  }

  void _onText() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _ctl.removeListener(_onText);
    _ctl.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _go([String? input]) async {
    final kw = (input ?? _ctl.text).trim();
    if (kw.isEmpty) return;
    _focus.unfocus();
    setState(() {
      _loading = true;
      _err = null;
      _kw = kw;
    });
    try {
      final d = await ApiClient.I.data("/api/anime/search", {"kw": kw});
      final rows = d is List
          ? d
          : (d is Map ? (d["items"] ?? d["list"] ?? const []) as List : const []);
      final list = rows
          .whereType<Map>()
          .map((e) => Anime.fromJson(Map<String, dynamic>.from(e)))
          .where((a) => a.title.isNotEmpty)
          .toList();
      if (!mounted) return;
      setState(() {
        _res = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _err = "$e";
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: kPaper,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 6, 10, 6),
              child: Row(
                children: [
                  IconButton(
                    onPressed: () => Navigator.of(context).maybePop(),
                    icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 18),
                  ),
                  Expanded(
                    child: Container(
                      height: 38,
                      decoration: BoxDecoration(
                        color: Colors.white,
                        border: Border.all(color: kInk, width: 1.4),
                        borderRadius: BorderRadius.circular(19),
                      ),
                      child: Row(
                        children: [
                          const SizedBox(width: 10),
                          const Icon(Icons.search, size: 18, color: kMuted),
                          const SizedBox(width: 6),
                          Expanded(
                            child: TextField(
                              controller: _ctl,
                              focusNode: _focus,
                              textInputAction: TextInputAction.search,
                              onSubmitted: _go,
                              style: const TextStyle(fontSize: 13),
                              decoration: const InputDecoration(
                                isDense: true,
                                border: InputBorder.none,
                                hintText: "搜索番剧名 / 角色 / 年份",
                                hintStyle: TextStyle(fontSize: 12.5, color: kMuted),
                              ),
                            ),
                          ),
                          if (_ctl.text.isNotEmpty)
                            GestureDetector(
                              onTap: () => setState(_ctl.clear),
                              child: const Padding(
                                padding: EdgeInsets.symmetric(horizontal: 8),
                                child: Icon(Icons.close, size: 16, color: kMuted),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  GestureDetector(
                    onTap: _go,
                    child: const Text("搜索",
                        style: TextStyle(
                            fontSize: 13, fontWeight: FontWeight.w800, color: kJpRed)),
                  ),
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
      return const AnimeLoading(text: "正在搜索...");
    }
    if (_err != null) {
      return EmptyView("搜索失败\n$_err", icon: "⚠️");
    }
    if (_kw.isEmpty) {
      return const EmptyView("输入关键词开始搜索", icon: "🔍");
    }
    if (_res.isEmpty) {
      return EmptyView("没有找到「$_kw」相关番剧", icon: "🥲");
    }
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 20),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        childAspectRatio: 0.62,
        crossAxisSpacing: 6,
        mainAxisSpacing: 10,
      ),
      itemCount: _res.length,
      itemBuilder: (_, i) => _card(_res[i]),
    );
  }

  Widget _card(Anime a) {
    return PressScale(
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
                  if (a.remark.isNotEmpty)
                    Positioned(
                      right: 0,
                      bottom: 0,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 4, vertical: 1),
                        color: const Color(0xB3000000),
                        child: Text(a.remark,
                            maxLines: 1,
                            style: const TextStyle(
                                fontSize: 9,
                                color: Colors.white,
                                fontWeight: FontWeight.w600)),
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
}