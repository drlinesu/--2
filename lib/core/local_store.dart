import "dart:convert";
import "dart:io";

import "package:flutter/foundation.dart";

import "app_paths.dart";

/// 本地 JSON 存储 (对应 Web 版 localStorage)
/// 移动端位置: Android 应用私有目录/chao_yue_ci_yuan/<key>.json
class LocalStore {
  LocalStore._();

  static final _Bus _bus = _Bus();

  /// 任何写入都会通知; 常驻页面 (收藏/历史) 靠它刷新, 不用整页重建
  static Listenable get onWrite => _bus;

  static Future<File> _file(String key) async {
    final dir = await AppPaths.dataDir();
    return File("${dir.path}${Platform.pathSeparator}$key.json");
  }

  /// 读列表 (元素为任意 JSON 对象); 缺失/损坏返回空列表
  static Future<List<Map<String, dynamic>>> readList(String key) async {
    try {
      final f = await _file(key);
      if (!f.existsSync()) return [];
      final raw = jsonDecode(await f.readAsString());
      if (raw is! List) return [];
      return raw.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
    } catch (_) {
      return [];
    }
  }

  /// 读字符串列表 (如搜索历史)
  static Future<List<String>> readStrings(String key) async {
    try {
      final f = await _file(key);
      if (!f.existsSync()) return [];
      final raw = jsonDecode(await f.readAsString());
      if (raw is! List) return [];
      return raw.map((e) => "$e").toList();
    } catch (_) {
      return [];
    }
  }

  static Future<void> writeList(String key, List<Map<String, dynamic>> v) async {
    try {
      await (await _file(key)).writeAsString(jsonEncode(v));
      _bus.ping();
    } catch (_) {}
  }

  /// 读单个字符串 (缺失/损坏返回空串)
  static Future<String> readString(String key) async {
    try {
      final f = await _file(key);
      if (!f.existsSync()) return "";
      final raw = jsonDecode(await f.readAsString());
      return raw is String ? raw : "";
    } catch (_) {
      return "";
    }
  }

  static Future<void> writeString(String key, String v) async {
    try {
      await (await _file(key)).writeAsString(jsonEncode(v));
      _bus.ping();
    } catch (_) {}
  }

  static Future<void> writeStrings(String key, List<String> v) async {
    try {
      await (await _file(key)).writeAsString(jsonEncode(v));
      _bus.ping();
    } catch (_) {}
  }
}

class _Bus extends ChangeNotifier {
  void ping() => notifyListeners();
}