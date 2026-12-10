import "package:cached_network_image/cached_network_image.dart";
import "package:flutter/material.dart";
import "package:skeletonizer/skeletonizer.dart";

import "../core/quips.dart";
import "meteor_quip.dart";

/// 漫画风视觉常量 (与 Web 版一致: 白底 / 黑描边 / JUMP 红 / 硬阴影)
const kInk = Color(0xFF1A1A1A);
const kJpRed = Color(0xFFE60012);
const kPaper = Color(0xFFF4F2EE);
const kMuted = Color(0xFF555555);

/// 漫画卡片装饰: 白底 + 2px 黑边 + 右下硬阴影 + 圆角
BoxDecoration mangaBox({double radius = 12, Color color = Colors.white}) =>
    BoxDecoration(
      color: color,
      border: Border.all(color: kInk, width: 2),
      borderRadius: BorderRadius.circular(radius),
      boxShadow: const [BoxShadow(offset: Offset(3, 3), color: kInk)],
    );

/// 小工具按钮 (对应 Web 版 .tool-btn)
class ToolBtn extends StatelessWidget {
  const ToolBtn(this.label, {super.key, required this.onTap, this.active = false});
  final String label;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return OutlinedButton(
      onPressed: onTap,
      style: OutlinedButton.styleFrom(
        foregroundColor: active ? Colors.white : kInk,
        backgroundColor: active ? kJpRed : Colors.white,
        side: const BorderSide(color: kInk, width: 1.5),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        minimumSize: Size.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
      ),
      child: Text(label),
    );
  }
}

/// 空态 (对应 Web 版 .empty)
/// 通用空状态 (图标 + 一行说明 + 一句流星吐槽)
class EmptyView extends StatelessWidget {
  const EmptyView(this.text, {super.key, this.icon = "📭"});
  final String text;
  final String icon;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 36),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(icon, style: const TextStyle(fontSize: 26)),
            const SizedBox(height: 8),
            Text(text, style: const TextStyle(fontSize: 13, color: kMuted)),
            const SizedBox(height: 10),
            MeteorQuip(Quips.loadingNow(), fontSize: 11, maxLines: 2),
          ],
        ),
      ),
    );
  }
}

/// 轻提示 (对应 Web 版 toast)
void showHint(BuildContext context, String msg) {
  ScaffoldMessenger.of(context)
    ..clearSnackBars()
    ..showSnackBar(SnackBar(
      content: Text(msg),
      duration: const Duration(seconds: 2),
      behavior: SnackBarBehavior.floating,
      width: 360,
    ));
}

/// 封面图 (仿 Kazumi 的 cached_network_image):
/// 内存 + 磁盘双层缓存, 滚动/二次进入不重复请求与解码; 加载中给纸色底, 失败静默回退
class CoverImage extends StatelessWidget {
  const CoverImage({
    super.key,
    required this.url,
    this.fit = BoxFit.cover,
    this.width,
    this.height,
  });

  final String url;
  final BoxFit fit;
  final double? width;
  final double? height;

  static const Color _paperDark = Color(0xFFE8E5DF);

  @override
  Widget build(BuildContext context) {
    if (url.isEmpty) return const ColoredBox(color: _paperDark);
    // 按显示宽度解码: 原图多是 500~800px 的大图, 小卡片按原尺寸解码
    // 会白白吃掉内存与主线程时间 (首屏 100+ 张时非常明显)
    final target = width ?? 160;
    final decodeW = (target * 2.6).round().clamp(240, 720);
    return CachedNetworkImage(
      imageUrl: url,
      fit: fit,
      width: width,
      height: height,
      memCacheWidth: decodeW,
      fadeInDuration: const Duration(milliseconds: 180),
      placeholder: (_, __) => const ColoredBox(color: _paperDark),
      errorWidget: (_, __, ___) => const ColoredBox(color: _paperDark),
    );
  }
}

/// 番剧封面卡 (对应 Web 版 animeCard): 封面 + 集数角标 + 新番角标 + 标题
class AnimeCard extends StatefulWidget {
  const AnimeCard({
    super.key,
    required this.title,
    required this.cover,
    required this.onTap,
    this.ep = "",
    this.season = false,
    this.badge = "",
  });

  final String title;
  final String cover;
  final String ep;
  final bool season;

  /// 左上角自定义角标 (推荐页排名等)
  final String badge;
  final VoidCallback onTap;

  @override
  State<AnimeCard> createState() => _AnimeCardState();
}

class _AnimeCardState extends State<AnimeCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  transform: Matrix4.translationValues(0, _hover ? -3 : 0, 0),
                  decoration: mangaBox(radius: 10),
                  clipBehavior: Clip.antiAlias,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      CoverImage(url: widget.cover),
                      if (_hover)
                        const ColoredBox(
                          color: Color(0x33000000),
                          child: Center(
                            child: Icon(Icons.play_arrow_rounded,
                                size: 34, color: Colors.white),
                          ),
                        ),
                      if (widget.season)
                        const Positioned(
                          left: 4,
                          top: 4,
                          child: _Tag("🆕 本季", kJpRed),
                        ),
                      if (widget.badge.isNotEmpty)
                        Positioned(
                            left: 4, top: 4, child: _Tag(widget.badge, kJpRed)),
                      if (widget.ep.isNotEmpty)
                        Positioned(
                            right: 4, bottom: 4, child: _Tag(widget.ep, kInk)),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                widget.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Tag extends StatelessWidget {
  const _Tag(this.text, this.color);
  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        text,
        style: const TextStyle(
            fontSize: 9.5, color: Colors.white, fontWeight: FontWeight.w700),
      ),
    );
  }
}

/// 番剧网格 (自适应列数, 与首页一致)
/// 前 12 项做错峰淡入上浮, 避免整屏同时弹出, 之后的项目直接显示
class AnimeGrid extends StatefulWidget {
  const AnimeGrid({super.key, required this.children, this.extent = 190});
  final List<Widget> children;
  final double extent;

  @override
  State<AnimeGrid> createState() => _AnimeGridState();
}

class _AnimeGridState extends State<AnimeGrid>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 460),
  )..forward();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  Widget _animated(int i, Widget child) {
    if (i >= 12) return child;
    final start = (i * 0.3).clamp(0.0, 0.55);
    final anim = CurvedAnimation(
      parent: _c,
      curve: Interval(start, 1, curve: Curves.easeOutCubic),
    );
    return FadeTransition(
      opacity: anim,
      child: SlideTransition(
        position: Tween<Offset>(begin: const Offset(0, 0.05), end: Offset.zero)
            .animate(anim),
        child: child,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: EdgeInsets.zero,
      gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: widget.extent,
        childAspectRatio: 0.58,
        crossAxisSpacing: 16,
        mainAxisSpacing: 20,
      ),
      itemCount: widget.children.length,
      itemBuilder: (_, i) => _animated(i, widget.children[i]),
    );
  }
}

/// 懒加载番剧网格 (Sliver 版)
///
/// 之前的 AnimeGrid 是 `shrinkWrap: true` + 禁用滚动, 嵌在 SingleChildScrollView 里,
/// 这种用法会让视口失去边界, GridView 必须一次性布局并构建**全部**子项 ——
/// 番剧列表一长, 首屏就要解码几十上百张封面, 卡顿就来自这里。
/// 改用 SliverGrid + SliverChildBuilderDelegate 后, 只有真正进入视口的卡片才会
/// 被构建和发起图片解码, 长列表滚动的内存与帧耗时都是恒定的。
class AnimeSliverGrid extends StatelessWidget {
  const AnimeSliverGrid({
    super.key,
    required this.itemCount,
    required this.itemBuilder,
    this.extent = 190,
    this.padding = EdgeInsets.zero,
  });

  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;
  final double extent;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    return SliverPadding(
      padding: padding,
      sliver: SliverGrid(
        gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: extent,
          childAspectRatio: 0.58,
          crossAxisSpacing: 16,
          mainAxisSpacing: 20,
        ),
        delegate: SliverChildBuilderDelegate(
          itemBuilder,
          childCount: itemCount,
          // 滚出视口就释放, 不驻留内存
          addAutomaticKeepAlives: false,
        ),
      ),
    );
  }
}

/// 懒加载纵向列表 (Sliver 版): 用于「年度评分榜」这类长列表
class AnimeSliverList extends StatelessWidget {
  const AnimeSliverList({
    super.key,
    required this.itemCount,
    required this.itemBuilder,
    this.padding = EdgeInsets.zero,
  });

  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    return SliverPadding(
      padding: padding,
      sliver: SliverList(
        delegate: SliverChildBuilderDelegate(
          itemBuilder,
          childCount: itemCount,
          addAutomaticKeepAlives: false,
        ),
      ),
    );
  }
}

/// 网格加载骨架屏 (仿 Kazumi 的 skeletonizer):
/// 首屏直接给出卡片轮廓的呼吸动画, 比居中转圈更接近"内容已就位"的观感
class AnimeGridSkeleton extends StatelessWidget {
  const AnimeGridSkeleton({super.key, this.count = 12, this.extent = 190});

  final int count;
  final double extent;

  @override
  Widget build(BuildContext context) {
    return Skeletonizer(
      child: AnimeGrid(
        extent: extent,
        children: [
          for (var i = 0; i < count; i++)
            AnimeCard(title: "番剧标题占位番剧标题", cover: "", onTap: () {}),
        ],
      ),
    );
  }
}
