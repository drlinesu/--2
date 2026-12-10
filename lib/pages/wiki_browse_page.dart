import "dart:async";

import "package:flutter/material.dart";
import "package:flutter_inappwebview/flutter_inappwebview.dart";
import "package:url_launcher/url_launcher.dart";

import "../core/wiki_upstream.dart";
import "../models/wiki.dart";

const _jpRed = Color(0xFFE60012);
const _inkBlack = Color(0xFF1A1A1A);

/// Wiki 浏览页: 内置 WebView 直连 GameKee (对齐 Web 版 pageWikiBrowse)
/// - 加载遮罩: 进入时盖住白屏
/// - 15s 未加载完成 → 上游加载失败面板 (自检修复 / 直接重试 / 新窗口打开)
class WikiBrowsePage extends StatefulWidget {
  const WikiBrowsePage({super.key, required this.site});
  final WikiSite site;

  @override
  State<WikiBrowsePage> createState() => _WikiBrowsePageState();
}

class _WikiBrowsePageState extends State<WikiBrowsePage> {
  static const _loadTimeout = Duration(seconds: 15);

  String _url = "";
  bool _ready = false; // url 已解析
  bool _loaded = false; // 页面已 onLoadStop
  bool _failed = false; // 超时/出错 → 显示失败面板
  int _rev = 0; // 递增以强制重建 WebView 触发重新导航
  String _maskText = "正在进入 Wiki…";

  InAppWebViewController? _web;
  Timer? _failTimer;

  @override
  void initState() {
    super.initState();
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    final u = await WikiUpstream.I.url(widget.site.slug);
    if (!mounted) return;
    setState(() {
      _url = u;
      _ready = true;
      _maskText = "正在进入 ${widget.site.name} Wiki…";
    });
    _armFailTimer();
  }

  void _armFailTimer() {
    _failTimer?.cancel();
    _failTimer = Timer(_loadTimeout, () {
      if (mounted && !_loaded) setState(() => _failed = true);
    });
  }

  void _reload(String url) {
    setState(() {
      _url = url;
      _loaded = false;
      _failed = false;
      _maskText = "正在重新加载…";
      _rev++;
    });
    _armFailTimer();
  }

  Future<void> _selfCheck() async {
    _failTimer?.cancel();
    setState(() {
      _failed = false;
      _loaded = false;
      _maskText = "正在自检上游站点…";
    });

    final ok = await WikiUpstream.I.probe(widget.site.slug);
    if (!mounted) return;

    if (ok != null) {
      _reload(ok);
      _toast("自检完成: 已切换到可用上游");
    } else {
      setState(() {
        _failed = true;
        _maskText = "";
      });
      _toast("自检失败: 上游全部不可达");
    }
  }

  void _retry() => _reload(_url);

  Future<void> _openExternal() async {
    final uri = Uri.tryParse(_url);
    if (uri == null) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      _toast("无法打开外部浏览器");
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text(msg),
        duration: const Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
        width: 320,
      ));
  }

  @override
  void dispose() {
    _failTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF4F2EE),
      body: SafeArea(
        child: Column(
          children: [
            _topBar(),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                // 注意: WebView 内部是 Texture, 外面再套 ClipRRect 会让每帧多一次
                // saveLayer + 圆角裁剪, 鼠标在上面移动时会出现明显的顿感;
                // 这里改为前景描边 (不裁剪纹理) 保留漫画风边框
                child: Container(
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  foregroundDecoration: BoxDecoration(
                    border: Border.all(color: _inkBlack, width: 2),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: _ready ? _body() : const _Loading("正在解析上游地址…"),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _topBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Row(
        children: [
          _btn("‹ 返回", onTap: () => Navigator.of(context).pop()),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              "${widget.site.name} · GameKee Wiki",
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
            ),
          ),
          _btn("🔧 自检修复", onTap: _selfCheck),
          const SizedBox(width: 8),
          _btn("↗ 新窗口", onTap: _openExternal),
        ],
      ),
    );
  }

  Widget _btn(String label, {required VoidCallback onTap}) {
    return OutlinedButton(
      onPressed: onTap,
      style: OutlinedButton.styleFrom(
        foregroundColor: _inkBlack,
        backgroundColor: Colors.white,
        side: const BorderSide(color: _inkBlack, width: 2),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        minimumSize: Size.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
      ),
      child: Text(label),
    );
  }

  Widget _body() {
    return Stack(
      children: [
        KeyedSubtree(
          key: ValueKey(_rev),
          child: InAppWebView(
            initialUrlRequest: URLRequest(url: WebUri(_url)),
            initialSettings: InAppWebViewSettings(
              javaScriptEnabled: true,
              transparentBackground: false,
              supportZoom: true,
            ),
            onWebViewCreated: (c) => _web = c,
            onLoadStop: (_, __) {
              _failTimer?.cancel();
              if (!mounted) return;
              setState(() {
                _loaded = true;
                _failed = false;
              });
            },
            onReceivedError: (_, request, error) {
              // 主文档加载失败才判定为上游不可达 (子资源失败忽略)
              if (request.isForMainFrame == true && !_loaded) {
                _failTimer?.cancel();
                if (mounted) setState(() => _failed = true);
              }
            },
          ),
        ),
        if (!_loaded && !_failed) _Loading(_maskText),
        if (_failed) _failPanel(),
      ],
    );
  }

  Widget _failPanel() {
    return ColoredBox(
      color: const Color(0xFFF4F2EE),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text("⚠️ 上游加载失败",
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
              const SizedBox(height: 10),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 460),
                child: const Text(
                  "GameKee 站点连接超时或已失效, 可手动自检修复: 自动探测全部备用域名并切换到可用上游",
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, color: Color(0xFF555555), height: 1.7),
                ),
              ),
              const SizedBox(height: 18),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                alignment: WrapAlignment.center,
                children: [
                  _btn("🔧 自检修复", onTap: _selfCheck),
                  _btn("↻ 直接重试", onTap: _retry),
                  _btn("↗ 新窗口打开", onTap: _openExternal),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Loading extends StatelessWidget {
  const _Loading(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: const Color(0xFFF4F2EE),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 26,
              height: 26,
              child: CircularProgressIndicator(strokeWidth: 3, color: _jpRed),
            ),
            const SizedBox(height: 14),
            Text(text, style: const TextStyle(fontSize: 13, color: Color(0xFF555555))),
          ],
        ),
      ),
    );
  }
}
