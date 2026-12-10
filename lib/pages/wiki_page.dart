import "package:flutter/material.dart";

import "../models/wiki.dart";
import "wiki_browse_page.dart";

const _jpRed = Color(0xFFE60012);
const _inkBlack = Color(0xFF1A1A1A);

/// Wiki 版块: GameKee 游戏百科聚合, 8 张漫画印章卡片 (对齐 Web 版 pageWiki)
class WikiPage extends StatelessWidget {
  const WikiPage({super.key});

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            "📚 游戏 Wiki",
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900, letterSpacing: 0.5),
          ),
          const SizedBox(height: 8),
          const Text(
            "GameKee 游戏百科 · 点击卡片进入攻略站, 加载失败可在浏览页「自检修复」",
            style: TextStyle(fontSize: 13, color: Color(0xFF555555)),
          ),
          const SizedBox(height: 18),
          LayoutBuilder(
            builder: (context, c) {
              // 自适应列数: 卡片最小 150, 保持与首页网格一致的紧凑感
              final cols = (c.maxWidth / 170).floor().clamp(2, 8);
              return GridView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: cols,
                  crossAxisSpacing: 16,
                  mainAxisSpacing: 16,
                  mainAxisExtent: 152,
                ),
                itemCount: kWikiSites.length,
                itemBuilder: (_, i) => _WikiCard(site: kWikiSites[i], index: i),
              );
            },
          ),
        ],
      ),
    );
  }
}

class _WikiCard extends StatefulWidget {
  const _WikiCard({required this.site, required this.index});
  final WikiSite site;
  final int index;

  @override
  State<_WikiCard> createState() => _WikiCardState();
}

class _WikiCardState extends State<_WikiCard> {
  bool _hover = false;

  void _open() {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => WikiBrowsePage(site: widget.site),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final site = widget.site;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: _open,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
          transform: Matrix4.translationValues(0, _hover ? -3 : 0, 0),
          padding: const EdgeInsets.fromLTRB(12, 18, 12, 14),
          decoration: BoxDecoration(
            color: Colors.white,
            border: Border.all(color: _inkBlack, width: 2),
            borderRadius: BorderRadius.circular(12),
            boxShadow: const [BoxShadow(offset: Offset(3, 3), color: _inkBlack)],
          ),
          child: Stack(
            children: [
              Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  _StampIcon(site: site, hover: _hover),
                  const SizedBox(height: 10),
                  Text(
                    site.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.5,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    site.desc,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11.5, color: Color(0xFF555555)),
                  ),
                ],
              ),
              // 右上角 GK 角标
              Positioned(
                right: 0,
                top: 0,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(
                    color: _jpRed,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: const Text(
                    "GK",
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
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

/// 漫画印章图标: 官方 favicon 优先, 加载失败回退代表字; 悬停切黑底白字+集中线
class _StampIcon extends StatelessWidget {
  const _StampIcon({required this.site, required this.hover});
  final WikiSite site;
  final bool hover;

  @override
  Widget build(BuildContext context) {
    final fallback = Text(
      site.mark,
      style: TextStyle(
        fontSize: 25,
        height: 1,
        fontWeight: FontWeight.w900,
        color: hover ? Colors.white : _jpRed,
      ),
    );

    return AnimatedContainer(
      duration: const Duration(milliseconds: 180),
      width: 58,
      height: 58,
      decoration: BoxDecoration(
        color: hover ? _inkBlack : Colors.white,
        border: Border.all(color: _inkBlack, width: 2),
        borderRadius: BorderRadius.circular(8),
        // 悬停时加一圈红色集中线感 (用渐变模拟漫画放射背景)
        gradient: hover
            ? const RadialGradient(
                colors: [_inkBlack, _inkBlack, Color(0xFF3A3A3A)],
                stops: [0.0, 0.62, 1.0],
              )
            : null,
      ),
      alignment: Alignment.center,
      child: site.icon.isEmpty
          ? fallback
          : ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: Image.network(
                site.icon,
                width: 40,
                height: 40,
                fit: BoxFit.contain,
                errorBuilder: (_, __, ___) => fallback,
              ),
            ),
    );
  }
}
