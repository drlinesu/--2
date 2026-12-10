import "dart:ui" show PointerDeviceKind;

import "package:flutter/material.dart";
import "package:flutter/services.dart";
import "package:media_kit/media_kit.dart";
import "package:url_launcher/url_launcher.dart";

import "core/app_bg.dart";
import "core/api_client.dart";
import "core/cache_ctl.dart";
import "core/update_checker.dart";
import "pages/catalog_page.dart";
import "pages/downloads_page.dart";
import "pages/home_page.dart";
import "pages/illus_page.dart";
import "pages/mine_page.dart";
import "pages/player_page.dart";
import "pages/reco_page.dart";
import "pages/splash_page.dart";
import "pages/wiki_page.dart";

/// 超越次元 · 移动版入口 (Android)
///
/// 与电脑端 (flutter-app) 完全独立的一份工程:
/// - 骨架: 窄屏用底部导航 (NavigationBar), 宽屏/横屏/平板自动切左侧栏
/// - 播放: libmpv + MediaCodec 硬解 + OpenGL ES 上的 Anime4K 轻量链
/// - 视觉: 沿用漫画风 (白底 / 黑描边 / JUMP 红 #E60012 / 硬阴影 / 圆角卡片)
Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  // 上次设为背景的插画 (无则留空)
  await AppBg.load();
  // 移动端: 状态栏透明 + 内容延伸到系统栏下, 由 SafeArea 自己兜住
  await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.dark,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarIconBrightness: Brightness.dark,
    ),
  );
  // 目录/列表滚动量大: 图片缓存上限按「物理内存占比」预设 (我的 → 缓存与内存 可调)
  await CacheCtl.init();
  runApp(App(probeUrl: _probeUrl(args), failoverUrl: _failoverUrl(args)));
}

String? _probeUrl(List<String> args) {
  const key = "--probe-player=";
  for (final a in args) {
    if (a.startsWith(key)) return a.substring(key.length);
  }
  return null;
}

String? _failoverUrl(List<String> args) {
  const key = "--probe-failover=";
  for (final a in args) {
    if (a.startsWith(key)) return a.substring(key.length);
  }
  return null;
}

class App extends StatelessWidget {
  const App({super.key, this.probeUrl, this.failoverUrl});

  final String? probeUrl;
  final String? failoverUrl;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: "超越次元",
      debugShowCheckedModeBanner: false,
      scrollBehavior: const _TouchScrollBehavior(),
      theme: ThemeData(
        useMaterial3: true,
        scaffoldBackgroundColor: const Color(0xFFF4F2EE),
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFE60012),
          primary: const Color(0xFFE60012),
        ),
        cardTheme: CardThemeData(
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: const BorderSide(width: 2),
          ),
        ),
        // 移动端触控: 去掉桌面端的小尺寸 hover 反馈, 保证点击热区 >= 48dp
        visualDensity: VisualDensity.standard,
        splashFactory: InkSparkle.splashFactory,
      ),
      home: failoverUrl != null
          ? PlayerPage(
              title: "自动切线自检",
              sources: [
                const PlaySource(
                    label: "失效线路", url: "http://127.0.0.1:9/dead.m3u8"),
                PlaySource(label: "备用线路", url: failoverUrl!),
              ],
            )
          : probeUrl == null
              // 启动动画盖在首页之上: 首页在底下同时加载, 流星砸下来后直接揭示
              ? const SplashOverlay(child: Shell())
              : PlayerPage(url: probeUrl!, title: "超分自检", autoDiag: true),
    );
  }
}

/// 响应式骨架:
/// - 宽度 < 720 (绝大多数竖屏手机): 底部 NavigationBar, 内容全宽
/// - 宽度 >= 720 (横屏 / 平板 / 折叠屏展开): 左侧窄栏 + 内容区, 与电脑端一致
class Shell extends StatefulWidget {
  const Shell({super.key});

  @override
  State<Shell> createState() => _ShellState();
}

class _ShellState extends State<Shell> {
  int _index = 0;

  static const _tabs = [
    (icon: Icons.home_outlined, activeIcon: Icons.home, label: "首页"),
    (icon: Icons.public_outlined, activeIcon: Icons.public, label: "Wiki"),
    (icon: Icons.grid_view_outlined, activeIcon: Icons.grid_view, label: "分类"),
    (icon: Icons.star_outline, activeIcon: Icons.star, label: "推荐"),
    (icon: Icons.image_outlined, activeIcon: Icons.image, label: "插画"),
    (icon: Icons.download_outlined, activeIcon: Icons.download, label: "下载"),
    (icon: Icons.person_outline, activeIcon: Icons.person, label: "我的"),
  ];

  static const _pages = [
    HomePage(),
    WikiPage(),
    CatalogPage(),
    RecoPage(),
    IllusPage(),
    DownloadsPage(),
    MinePage(),
  ];

  @override
  void initState() {
    super.initState();
    // 首屏稳定后再静默查一次更新, 不阻塞启动
    Future<void>.delayed(const Duration(seconds: 6), () {
      if (mounted) _checkUpdate();
    });
    // 首屏出图 4 秒后预热首页与分类默认页:
    // 走的是同一套磁盘缓存, 用户切到分类/下次冷启动时直接命中, 不用再干等网络
    Future<void>.delayed(const Duration(seconds: 4), () {
      if (mounted) _warmup();
    });
  }

  /// 后台预热常用数据 (串行, 不抢首屏带宽; 失败静默)
  Future<void> _warmup() async {
    try {
      await ApiClient.I.getJson("/api/anime/home");
    } catch (_) {}
    try {
      await ApiClient.I.data("/api/anime/catalog", {
        "page": "1",
        "genre": "",
        "order": "time",
      });
    } catch (_) {}
  }

  Future<void> _checkUpdate() async {
    final info = await UpdateChecker.I.check(current: kAppVersion);
    if (!mounted || info == null) return;
    final go = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text("发现新版本 v${info.version}"),
        content: Text(info.notes.isEmpty ? "有新版本可用，建议更新。" : info.notes),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text("以后再说"),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text("前往 GitHub"),
          ),
        ],
      ),
    );
    if (go == true) {
      await launchUrl(Uri.parse(info.url), mode: LaunchMode.externalApplication);
    }
  }

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 720;

    if (wide) {
      return Scaffold(
        backgroundColor: Colors.transparent,
        body: Stack(
          children: [
            const Positioned.fill(child: AppBgView()),
            Positioned.fill(
              child: Row(
                children: [
                  _RailNav(index: _index, onTap: (i) => setState(() => _index = i)),
                  Expanded(
                    child: SafeArea(
                      left: false,
                      child: _KeepAliveStack(index: _index, children: _pages),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    return Scaffold(
      backgroundColor: Colors.transparent,
      // 状态栏透明, 内容必须避开刘海/状态栏 (顶部); 底部由导航栏自己留白
      body: Stack(
        children: [
          const Positioned.fill(child: AppBgView()),
          Positioned.fill(
            child: SafeArea(
              bottom: false,
              child: _KeepAliveStack(index: _index, children: _pages),
            ),
          ),
        ],
      ),
      bottomNavigationBar: _BottomNav(
        index: _index,
        onTap: (i) => setState(() => _index = i),
      ),
    );
  }
}

/// 手机底部导航: 漫画风 —— 白底 + 顶部 2px 黑描边, 选中项红底白字 + 硬阴影
class _BottomNav extends StatelessWidget {
  const _BottomNav({required this.index, required this.onTap});

  final int index;
  final ValueChanged<int> onTap;

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    return Container(
      decoration: const BoxDecoration(
        color: Colors.white,
        border: Border(top: BorderSide(color: Colors.black, width: 2)),
      ),
      padding: EdgeInsets.only(bottom: bottomInset > 0 ? bottomInset : 6, top: 6),
      child: Row(
        children: [
          for (var i = 0; i < _ShellState._tabs.length; i++)
            Expanded(
              child: _NavCell(
                icon: _ShellState._tabs[i].icon,
                activeIcon: _ShellState._tabs[i].activeIcon,
                label: _ShellState._tabs[i].label,
                active: i == index,
                compact: _ShellState._tabs.length > 5,
                onTap: () => onTap(i),
              ),
            ),
        ],
      ),
    );
  }
}

class _NavCell extends StatelessWidget {
  const _NavCell({
    required this.icon,
    required this.activeIcon,
    required this.label,
    required this.active,
    required this.compact,
    required this.onTap,
  });

  final IconData icon;
  final IconData activeIcon;
  final String label;
  final bool active;
  final bool compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final fg = active ? Colors.white : const Color(0xFF4A4A4A);
    return Semantics(
      button: true,
      selected: active,
      label: label,
      child: InkResponse(
        onTap: onTap,
        radius: 34,
        containedInkWell: true,
        highlightShape: BoxShape.rectangle,
        child: SizedBox(
          height: 52,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                decoration: BoxDecoration(
                  color: active ? const Color(0xFFE60012) : Colors.transparent,
                  border: Border.all(
                    color: active ? Colors.black : Colors.transparent,
                    width: 2,
                  ),
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Icon(active ? activeIcon : icon, size: 20, color: fg),
              ),
              const SizedBox(height: 2),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.clip,
                style: TextStyle(
                  fontSize: compact ? 9.5 : 10.5,
                  height: 1.1,
                  fontWeight: active ? FontWeight.w800 : FontWeight.w600,
                  color: active ? const Color(0xFFE60012) : const Color(0xFF4A4A4A),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 宽屏 (横屏/平板) 的左侧窄栏, 与电脑端视觉一致
class _RailNav extends StatelessWidget {
  const _RailNav({required this.index, required this.onTap});

  final int index;
  final ValueChanged<int> onTap;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 86,
      decoration: const BoxDecoration(
        color: Colors.white,
        border: Border(right: BorderSide(color: Colors.black, width: 2)),
      ),
      child: SafeArea(
        right: false,
        child: Column(
          children: [
            const SizedBox(height: 12),
            Container(
              width: 46,
              height: 46,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: const Color(0xFFE60012),
                border: Border.all(color: Colors.black, width: 2),
                borderRadius: BorderRadius.circular(10),
                boxShadow: const [
                  BoxShadow(offset: Offset(2.5, 2.5), color: Colors.black),
                ],
              ),
              child: const Text(
                "超",
                style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w900,
                  color: Colors.white,
                ),
              ),
            ),
            const SizedBox(height: 10),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                children: [
                  for (var i = 0; i < _ShellState._tabs.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: InkWell(
                        onTap: () => onTap(i),
                        borderRadius: BorderRadius.circular(10),
                        child: Container(
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          decoration: BoxDecoration(
                            color: i == index
                                ? const Color(0xFFE60012)
                                : Colors.transparent,
                            border: Border.all(
                              color: i == index
                                  ? Colors.black
                                  : Colors.transparent,
                              width: 2,
                            ),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Column(
                            children: [
                              Icon(
                                i == index
                                    ? _ShellState._tabs[i].activeIcon
                                    : _ShellState._tabs[i].icon,
                                size: 20,
                                color: i == index
                                    ? Colors.white
                                    : const Color(0xFF1A1A1A),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                _ShellState._tabs[i].label,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: i == index
                                      ? FontWeight.w800
                                      : FontWeight.w600,
                                  color: i == index
                                      ? Colors.white
                                      : const Color(0xFF1A1A1A),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 懒加载 IndexedStack: 首次进入才构建, 之后常驻, 切回零重建
class _KeepAliveStack extends StatefulWidget {
  const _KeepAliveStack({required this.index, required this.children});

  final int index;
  final List<Widget> children;

  @override
  State<_KeepAliveStack> createState() => _KeepAliveStackState();
}

class _KeepAliveStackState extends State<_KeepAliveStack> {
  late final Set<int> _visited = {widget.index};

  @override
  void didUpdateWidget(covariant _KeepAliveStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    _visited.add(widget.index);
  }

  @override
  Widget build(BuildContext context) {
    return IndexedStack(
      index: widget.index,
      sizing: StackFit.expand,
      children: [
        for (var i = 0; i < widget.children.length; i++)
          if (_visited.contains(i)) widget.children[i] else const SizedBox.shrink(),
      ],
    );
  }
}

/// 触屏滚动: 保留 touch/stylus, 同时兼容外接鼠标/触控板
class _TouchScrollBehavior extends MaterialScrollBehavior {
  const _TouchScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => {
        PointerDeviceKind.touch,
        PointerDeviceKind.mouse,
        PointerDeviceKind.trackpad,
        PointerDeviceKind.stylus,
        PointerDeviceKind.invertedStylus,
      };
}