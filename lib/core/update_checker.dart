import "package:dio/dio.dart";

/// 版本更新检查
///
/// 仓库里的 `version.json` 是唯一的事实来源（AI 与人都能直接读）:
///   { "version": "3.1.1", "notes": "一句话说明", "url": "下载页" }
/// 客户端启动后静默拉一次，发现更高版本再打扰用户。
class UpdateChecker {
  UpdateChecker._();
  static final UpdateChecker I = UpdateChecker._();

  /// 项目主页 (关于页「前往 GitHub」与更新提示都指向这里)
  static const String repoUrl = "https://github.com/drlinesu/--2";

  /// 版本清单: 放在仓库根目录, 任何 AI 都能直接读到并自行比对新旧
  static const String manifestUrl =
      "https://raw.githubusercontent.com/drlinesu/--2/main/version.json";

  final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 6),
    receiveTimeout: const Duration(seconds: 8),
    responseType: ResponseType.plain,
    headers: const {"Accept": "application/json,*/*"},
  ));

  /// 已检查过就不再重复请求
  bool _done = false;

  /// 返回 null = 已是最新 / 网络不可用; 否则是新版本信息
  Future<UpdateInfo?> check({String current = "3.1.0", bool force = false}) async {
    if (_done && !force) return null;
    _done = true;
    try {
      final r = await _dio.get<String>(manifestUrl);
      final text = (r.data ?? "").trim();
      if (!text.startsWith("{")) return null;
      // 极简解析, 避免为了 3 个字段引入额外依赖
      final v = _field(text, "version");
      if (v.isEmpty) return null;
      if (!_isNewer(v, current)) return null;
      return UpdateInfo(
        version: v,
        notes: _field(text, "notes"),
        url: _field(text, "url").isEmpty ? repoUrl : _field(text, "url"),
      );
    } catch (_) {
      return null;
    }
  }

  /// 从扁平 JSON 文本里取字符串字段 (值里不含转义引号, 够用)
  static String _field(String json, String key) {
    final m = RegExp('"$key"\\s*:\\s*"([^"]*)"').firstMatch(json);
    return m?.group(1)?.trim() ?? "";
  }

  /// a 是否比 b 新 (逐段比较 3.1.0 / 3.10.2 这类)
  static bool _isNewer(String a, String b) {
    List<int> parts(String s) => [
          for (final p in s.split("."))
            int.tryParse(p.replaceAll(RegExp(r"[^0-9]"), "")) ?? 0
        ];
    final x = parts(a), y = parts(b);
    for (var i = 0; i < 3; i++) {
      final l = i < x.length ? x[i] : 0;
      final r = i < y.length ? y[i] : 0;
      if (l != r) return l > r;
    }
    return false;
  }
}

class UpdateInfo {
  const UpdateInfo({required this.version, required this.notes, required this.url});

  final String version;
  final String notes;
  final String url;
}