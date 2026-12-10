import "dart:async";
import "package:flutter/foundation.dart";
import "package:flutter_inappwebview/flutter_inappwebview.dart";

/// WebView 反爬容器 (Kazumi 同构思路):
/// 对带 JS 挑战 / 动态渲染 / 签名校验的上游页面, 用无头 WebView 完整执行页面生命周期,
/// 等待挑战通过后回取 DOM, 再交给 ParserEngine 结构化。
///
/// Windows 平台依赖 WebView2 Runtime (系统通常已预装 Edge WebView2)。
class AntiSpider {
  AntiSpider._();
  static final AntiSpider I = AntiSpider._();

  HeadlessInAppWebView? _headless;

  /// 渲染目标页面并返回最终 HTML (含 JS 执行后的 DOM)。
  ///
  /// - [waitFor]: 可选 CSS 选择器, 出现后再取 DOM (适配动态渲染)。
  /// - [timeout]: 总超时, 超时返回空字符串 (调用方走纯 HTTP 兜底)。
  Future<String> render(String url,
      {String? waitFor, Duration timeout = const Duration(seconds: 15)}) async {
    final completer = Completer<String>();
    final sw = Stopwatch()..start();

    _headless = HeadlessInAppWebView(
      initialUrlRequest: URLRequest(url: WebUri(url)),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        userAgent:
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Safari/537.36",
      ),
      onLoadStop: (controller, loadedUrl) async {
        try {
          // 可选: 轮询等待指定选择器出现
          if (waitFor != null && waitFor.isNotEmpty) {
            final safe = waitFor.replaceAll("'", "\\'");
            while (sw.elapsed < timeout) {
              final hit = await controller.evaluateJavascript(
                  source: "document.querySelector('$safe') !== null");
              if (hit == true) break;
              await Future.delayed(const Duration(milliseconds: 200));
            }
          }
          final html = await controller.evaluateJavascript(
              source: "document.documentElement.outerHTML");
          if (!completer.isCompleted) {
            completer.complete(html?.toString() ?? "");
          }
        } catch (e) {
          debugPrint("[AntiSpider] onLoadStop error: $e");
          if (!completer.isCompleted) completer.complete("");
        }
      },
      onReceivedError: (controller, request, error) {
        debugPrint("[AntiSpider] resource error: ${error.description}");
      },
    );

    try {
      await _headless!.run();
    } catch (e) {
      debugPrint("[AntiSpider] run failed: $e");
      if (!completer.isCompleted) completer.complete("");
    }

    // 超时兜底
    Future.delayed(timeout, () {
      if (!completer.isCompleted) {
        debugPrint("[AntiSpider] timeout after ${timeout.inSeconds}s, url=$url");
        completer.complete("");
      }
    });

    final result = await completer.future;
    await _dispose();
    return result;
  }

  Future<void> _dispose() async {
    try {
      await _headless?.dispose();
    } catch (_) {}
    _headless = null;
  }
}
