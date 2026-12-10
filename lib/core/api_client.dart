import "package:cookie_jar/cookie_jar.dart";
import "package:dio/dio.dart";
import "package:dio_cookie_manager/dio_cookie_manager.dart";

import "api_cache.dart";
import "vod_api.dart";

/// 移动版网络层
///
/// 与电脑端不同: 手机上不再依赖 127.0.0.1 的 Python 后端,
/// `/api/anime/*` 全部由 [MobileVod] 直连 maccms 资源站实现。
/// 其余接口 (Wiki / 下载 / 更新检查) 仍走可配置的远程后端,
/// 未配置时自然报错并在页面上提示 (不阻塞追番主链路)。
class ApiClient {
  ApiClient._() {
    dio = Dio(BaseOptions(
      // 远程后端留空: 需要 Wiki/下载时可在「我的」里配置电脑端地址
      baseUrl: remoteBase,
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 20),
      headers: const {
        "User-Agent":
            "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 "
            "(KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36",
      },
    ));
    // 移动端不需要跨启动保持登录态, 用内存 CookieJar 即可;
    // PersistCookieJar 默认把 ".cookies" 落到工作目录, Android 上是只读的会直接抛异常
    dio.interceptors.add(CookieManager(CookieJar()));
    dio.interceptors.add(InterceptorsWrapper(
      onError: (e, handler) async {
        final req = e.requestOptions;
        final retry = (req.extra["__retry"] as int?) ?? 0;
        if (req.method == "GET" && retry < 2) {
          req.extra["__retry"] = retry + 1;
          await Future.delayed(Duration(milliseconds: 600 * (retry + 1)));
          try {
            handler.resolve(await dio.fetch(req));
            return;
          } catch (_) {}
        }
        handler.next(e);
      },
    ));
  }

  static final ApiClient I = ApiClient._();
  late final Dio dio;

  /// 远程后端地址 (含端口), 默认空。配置后可访问 Wiki/下载等电脑端能力
  static String remoteBase = "";

  static void setRemoteBase(String base) {
    remoteBase = base.trim().replaceAll(RegExp(r"/+$"), "");
    I.dio.options.baseUrl = remoteBase;
  }

  /// 各接口的缓存有效期 (秒级网络请求 → 本地秒开)
  ///
  /// 资源站的新番一天才更新一两次, 没必要频繁回源:
  /// 首页/分类给 12 小时, 季度表与精选/年度榜给 24 小时, 详情与线路给 2 小时。
  /// 过期也不是干等网络: 先返回旧数据, 后台静默刷新。
  static const Map<String, Duration> _ttl = {
    "/api/anime/home": Duration(hours: 12),
    "/api/anime/catalog": Duration(hours: 12),
    "/api/anime/season": Duration(hours: 24),
    "/api/anime/reco/curated": Duration(hours: 24),
    "/api/anime/reco/year": Duration(hours: 24),
    "/api/anime/reco/feature": Duration(hours: 6),
    "/api/anime/search": Duration(hours: 6),
    "/api/anime/detail": Duration(hours: 2),
    "/api/anime/agg_lines": Duration(hours: 2),
    "/api/anime/illus": Duration(hours: 24),
  };

  static String _cacheKey(String path, Map<String, dynamic>? q) {
    if (q == null || q.isEmpty) return path;
    final keys = q.keys.map((e) => "$e").toList()..sort();
    return "$path?${keys.map((k) => "$k=${q[k]}").join("&")}";
  }

  Future<Map<String, dynamic>> getJson(String path,
      [Map<String, dynamic>? query]) async {
    // 番剧接口: 手机本地直连解析, 不经过网络后端
    if (path.startsWith("/api/anime/")) {
      final ttl = _ttl[path];
      if (ttl != null) {
        // 强缓存: 命中即返回, 过期先给旧数据再后台刷新
        return ApiCache.I.fetch(
          _cacheKey(path, query),
          ttl: ttl,
          load: () async {
            final r = await MobileVod.I.handle(path, query);
            if (r == null) throw Exception("接口不存在: $path");
            return r;
          },
        );
      }
      final hit = await MobileVod.I.handle(path, query);
      if (hit != null) return hit;
    }
    if (remoteBase.isEmpty) throw Exception("该功能需要连接电脑端后端 (未配置)");
    return (await dio.get(path, queryParameters: query)).data as Map<String, dynamic>;
  }

  /// 解包统一响应 {ok, data, error}
  Future<dynamic> data(String path, [Map<String, dynamic>? query]) async {
    final j = await getJson(path, query);
    if (j["ok"] == false) throw Exception("${j["error"] ?? "请求失败"}");
    return j["data"];
  }
}