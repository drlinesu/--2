import "package:flutter/material.dart";

import "../core/api_client.dart";
import "../core/app_bg.dart";
import "../core/local_store.dart";
import "../widgets/manga_ui.dart";

/// 插画版块 (对应 Web 版 pageIllus)
/// 随机推荐 / 我的收藏 双标签 + 瀑布流列布局 + 换一批 + 收藏 + 点击预览
class IllusPage extends StatefulWidget {
  const IllusPage({super.key});

  @override
  State<IllusPage> createState() => _IllusPageState();
}

class _IllusPageState extends State<IllusPage> {
  static const _favKey = "illus_fav";

  String _tab = "random";
  List<String> _urls = [];
  List<String> _favs = [];
  bool _loading = true;
  String? _err;

  @override
  void initState() {
    super.initState();
    _loadFavs();
    _loadRandom(refresh: false);
  }

  Future<void> _loadFavs() async {
    final rows = await LocalStore.readList(_favKey);
    if (mounted) {
      setState(() => _favs = rows.map((e) => "${e["url"] ?? ""}").where((e) => e.isNotEmpty).toList());
    }
  }

  Future<void> _loadRandom({required bool refresh}) async {
    setState(() {
      _loading = true;
      _err = null;
    });
    try {
      final d = await ApiClient.I.data("/api/anime/illus",
          {"n": 24, if (refresh) "refresh": "1"});
      final list = (d as List? ?? [])
          .whereType<Map>()
          .map((e) => "${e["url"] ?? ""}")
          .where((e) => e.isNotEmpty)
          .toList();
      if (mounted) {
        setState(() {
          _urls = list;
          _loading = false;
        });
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

  Future<void> _toggleFav(String url) async {
    final list = [..._favs];
    if (list.contains(url)) {
      list.remove(url);
    } else {
      list.add(url);
    }
    await LocalStore.writeList(_favKey, [for (final u in list) {"url": u}]);
    if (mounted) {
      setState(() => _favs = list);
      showHint(context, _favs.contains(url) ? "已加入收藏" : "已取消收藏");
    }
  }

  void _preview(String url) {
    showDialog<void>(
      context: context,
      barrierColor: const Color(0xCC000000),
      builder: (_) => GestureDetector(
        onTap: () => Navigator.of(context).pop(),
        child: StatefulBuilder(
          builder: (_, setDlg) {
            final isBg = AppBg.url.value == url;
            return Dialog(
              backgroundColor: Colors.transparent,
              insetPadding: const EdgeInsets.all(40),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: CoverImage(url: url, fit: BoxFit.contain),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 10,
                    runSpacing: 8,
                    children: [
                      ToolBtn(
                        _favs.contains(url) ? "★ 取消收藏" : "☆ 收藏",
                        active: _favs.contains(url),
                        onTap: () => _toggleFav(url),
                      ),
                      ToolBtn(
                        isBg ? "✓ 当前背景" : "🖼 设为背景",
                        active: isBg,
                        onTap: () async {
                          await _toggleBg(url);
                          if (mounted) setDlg(() {});
                        },
                      ),
                      ToolBtn("✕ 关闭", onTap: () => Navigator.of(context).pop()),
                    ],
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  /// 把插画设为 App 背景 / 取消当前背景
  Future<void> _toggleBg(String url) async {
    final on = AppBg.url.value == url;
    if (on) {
      await AppBg.clear();
    } else {
      await AppBg.set(url);
    }
    if (mounted) showHint(context, on ? "已恢复默认背景" : "已设为 App 背景");
  }

  @override
  Widget build(BuildContext context) {
    final list = _tab == "fav" ? _favs : _urls;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 10),
          child: Row(
            children: [
              const Text("🎨 插画画廊",
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900)),
              const Spacer(),
              ValueListenableBuilder<String>(
                valueListenable: AppBg.url,
                builder: (_, bg, __) => bg.isEmpty
                    ? const SizedBox.shrink()
                    : Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: ToolBtn("✕ 默认背景", onTap: () async {
                          await AppBg.clear();
                          if (!mounted) return;
                          showHint(this.context, "已恢复默认背景");
                        }),
                      ),
              ),
              if (_tab == "random")
                ToolBtn("🔄 换一批", onTap: () => _loadRandom(refresh: true)),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Row(
            children: [
              ToolBtn("🎲 随机推荐",
                  active: _tab == "random", onTap: () => setState(() => _tab = "random")),
              const SizedBox(width: 8),
              ToolBtn("★ 我的收藏 (${_favs.length})",
                  active: _tab == "fav", onTap: () => setState(() => _tab = "fav")),
            ],
          ),
        ),
        Expanded(child: _grid(list)),
      ],
    );
  }

  Widget _grid(List<String> list) {
    if (_tab == "random" && _loading) {
      return const Center(child: CircularProgressIndicator(color: kJpRed));
    }
    if (_tab == "random" && _err != null) {
      return EmptyView(_err!, icon: "⚠️");
    }
    if (list.isEmpty) {
      return EmptyView(_tab == "fav" ? "还没有收藏的插画" : "插图源暂不可用", icon: "🎨");
    }

    return LayoutBuilder(
      builder: (context, c) {
        final cols = (c.maxWidth / 260).floor().clamp(2, 6);
        // 瀑布流: 按列分发, 保持左右高度相近
        final buckets = List.generate(cols, (_) => <String>[]);
        for (var i = 0; i < list.length; i++) {
          buckets[i % cols].add(list[i]);
        }
        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 24),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var ci = 0; ci < cols; ci++) ...[
                if (ci > 0) const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    children: [
                      for (final url in buckets[ci])
                        _tile(url),
                    ],
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _tile(String url) {
    final faved = _favs.contains(url);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: () => _preview(url),
          child: Stack(
            children: [
              Container(
                decoration: mangaBox(radius: 10),
                clipBehavior: Clip.antiAlias,
                child: SizedBox(
                  height: 160,
                  child: CoverImage(
                      url: url, width: double.infinity, fit: BoxFit.cover),
                ),
              ),
              Positioned(
                left: 6,
                top: 6,
                child: ValueListenableBuilder<String>(
                  valueListenable: AppBg.url,
                  builder: (_, bg, __) => bg != url
                      ? const SizedBox.shrink()
                      : Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                          decoration: BoxDecoration(
                            color: kJpRed,
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(color: kInk, width: 1.5),
                          ),
                          child: const Text(
                            "✓ 背景",
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w800,
                              color: Colors.white,
                            ),
                          ),
                        ),
                ),
              ),
              Positioned(
                right: 6,
                top: 6,
                child: GestureDetector(
                  onTap: () => _toggleFav(url),
                  child: Container(
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                      color: faved ? kJpRed : const Color(0xCCFFFFFF),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: kInk, width: 1.5),
                    ),
                    child: Icon(
                      faved ? Icons.star : Icons.star_border,
                      size: 15,
                      color: faved ? Colors.white : kInk,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
