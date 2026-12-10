import "dart:convert";
import "dart:io";

import "package:dio/dio.dart";

import "app_paths.dart";

/// GameKee 上游域名探测 + 可用上游记忆 (Web 版 wikiBase/wikiProbeUpstream 同构):
/// - 默认主域 www.gamekee.com
/// - 自检修复时依次探测 主域路径形态 / 子域形态 / 全站首页, 记住可用 origin
/// - 记忆 30 分钟过期, 过期后回退默认主域
class WikiUpstream {
  WikiUpstream._();
  static final WikiUpstream I = WikiUpstream._();

  static const _defaultBase = "https://www.gamekee.com";
  static const _rememberTtl = Duration(minutes: 30);

  /// 独立 Dio: 不带上本地后端的 baseUrl 与 Cookie, 纯探测上游连通性
  final Dio _probe = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 6),
    receiveTimeout: const Duration(seconds: 6),
    // 收到任何 HTTP 响应即视为可达 (4xx/5xx 也算上游活着)
    validateStatus: (_) => true,
    headers: const {
      "User-Agent":
          "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Safari/537.36",
    },
  ));

  String _base = _defaultBase;
  DateTime? _rememberedAt;
  bool _loaded = false;

  /// 当前上游基址 (已剔除末尾斜杠)
  Future<String> base() async {
    await _loadCache();
    return _base;
  }

  /// 拼出某个 wiki 的访问地址
  Future<String> url(String slug) async {
    final b = await base();
    return slug.isEmpty ? "$b/" : "$b/$slug/";
  }

  /// 自检修复: 依次探测候选地址, 返回第一个可达的完整 URL; 全不可达返回 null
  /// 命中后把 origin 写入记忆, 后续 [url] 直接走可用上游
  Future<String?> probe(String slug) async {
    final current = await url(slug);
    final candidates = <String>{
      current, // 当前记忆/默认上游
      "https://www.gamekee.com/${slug.isEmpty ? "" : "$slug/"}", // 官方主域路径形态
      "https://${slug.isEmpty ? "www" : slug}.gamekee.com/", // 子域形态
      "https://www.gamekee.com/",
    };

    for (final u in candidates) {
      if (!await _reachable(u)) continue;
      final origin = Uri.tryParse(u)?.origin;
      if (origin != null) await _remember(origin);
      return u;
    }
    return null;
  }

  Future<bool> _reachable(String u) async {
    try {
      await _probe.get<dynamic>(u);
      return true;
    } catch (_) {
      return false; // 连接失败 / 超时
    }
  }

  Future<void> _remember(String origin) async {
    _base = origin;
    _rememberedAt = DateTime.now();
    try {
      final f = await _cacheFile();
      await f.writeAsString(
          jsonEncode({"base": origin, "ts": _rememberedAt!.millisecondsSinceEpoch}));
    } catch (_) {
      // 落盘失败不影响本次会话使用
    }
  }

  Future<void> _loadCache() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final f = await _cacheFile();
      if (!f.existsSync()) return;
      final raw = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      final base = raw["base"] as String?;
      final ts = (raw["ts"] as num?)?.toInt();
      if (base == null || ts == null) return;
      final at = DateTime.fromMillisecondsSinceEpoch(ts);
      if (DateTime.now().difference(at) >= _rememberTtl) return; // 过期回退主域
      _base = base;
      _rememberedAt = at;
    } catch (_) {
      // 缓存损坏则继续用默认主域
    }
  }

  Future<File> _cacheFile() async {
    final dir = await AppPaths.dataDir();
    return File("${dir.path}${Platform.pathSeparator}wiki_upstream.json");
  }
}
