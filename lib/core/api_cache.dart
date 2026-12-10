import "dart:async";
import "dart:convert";
import "dart:io";

import "app_paths.dart";

/// 番剧接口的两级缓存 (内存 → 磁盘)
///
/// 移动端一个页面要并发打 5 个资源站 (首页 10~15 个请求), 冷启动等于每次
/// 都把网络往返等满, 这也是"加载慢/卡"的主要来源。这里按接口维度落盘:
///   - 内存命中: 直接返回, 页面之间来回切不重复请求
///   - 磁盘命中: 先把旧数据交出去 (秒开), 过期的话后台静默刷新
///   - 都没有: 才真正走网络
/// 只缓存 JSON (Map); 播放直链带时效, 不走这里。
class ApiCache {
  ApiCache._();

  static final ApiCache I = ApiCache._();

  static final Map<String, _Entry> _mem = {};
  static final Map<String, Future<Map<String, dynamic>>> _inflight = {};
  static Directory? _dir;

  /// 取数据: 能命中缓存就绝不等待网络
  Future<Map<String, dynamic>> fetch(
    String key, {
    required Future<Map<String, dynamic>> Function() load,
    Duration ttl = const Duration(minutes: 30),
    Duration keep = const Duration(days: 30),
  }) async {
    final now = DateTime.now();
    final mem = _mem[key];
    if (mem != null) {
      if (now.difference(mem.at) < ttl) return mem.data;
      // 内存里是旧的: 先给用户看, 后台换新
      unawaited(_refresh(key, load));
      return mem.data;
    }

    final disk = await _readDisk(key, keep);
    if (disk != null) {
      _mem[key] = disk;
      if (now.difference(disk.at) >= ttl) unawaited(_refresh(key, load));
      return disk.data;
    }
    return _loadNow(key, load);
  }

  /// 清掉内存缓存 (下拉刷新 / 源修复时用), 磁盘保留做兜底
  void clearMemory() => _mem.clear();

  /// 接口磁盘缓存当前体积 (字节)
  Future<int> diskBytes() async {
    try {
      final dir = await _cacheDir();
      var sum = 0;
      for (final f in dir.listSync().whereType<File>()) {
        try {
          sum += f.statSync().size;
        } catch (_) {}
      }
      return sum;
    } catch (_) {
      return 0;
    }
  }

  /// 清掉全部接口缓存 (内存 + 磁盘), 返回释放的字节数
  Future<int> clearAll() async {
    _mem.clear();
    _inflight.clear();
    final freed = await diskBytes();
    try {
      final dir = await _cacheDir();
      for (final f in dir.listSync().whereType<File>()) {
        try {
          f.deleteSync();
        } catch (_) {}
      }
    } catch (_) {}
    return freed;
  }

  Future<Map<String, dynamic>> _loadNow(
      String key, Future<Map<String, dynamic>> Function() load) {
    final running = _inflight[key];
    if (running != null) return running;
    final job = () async {
      try {
        final data = await load();
        final e = _Entry(data, DateTime.now());
        _mem[key] = e;
        unawaited(_writeDisk(key, data));
        return data;
      } finally {
        _inflight.remove(key);
      }
    }();
    _inflight[key] = job;
    return job;
  }

  Future<void> _refresh(
      String key, Future<Map<String, dynamic>> Function() load) async {
    if (_inflight.containsKey(key)) return;
    try {
      await _loadNow(key, load);
    } catch (_) {
      // 后台刷新失败就继续用旧数据
    }
  }

  Future<Directory> _cacheDir() async {
    final hit = _dir;
    if (hit != null) return hit;
    final base = await AppPaths.dataDir();
    final d = Directory("${base.path}${Platform.pathSeparator}api_cache");
    if (!d.existsSync()) d.createSync(recursive: true);
    _dir = d;
    return d;
  }

  static String _fileName(String key) =>
      key.replaceAll(RegExp(r"[^A-Za-z0-9_\-]"), "_");

  Future<_Entry?> _readDisk(String key, Duration keep) async {
    try {
      final dir = await _cacheDir();
      final f = File("${dir.path}${Platform.pathSeparator}${_fileName(key)}.json");
      if (!f.existsSync()) return null;
      final at = f.statSync().modified;
      if (DateTime.now().difference(at) > keep) return null;
      final data = jsonDecode(await f.readAsString());
      if (data is! Map) return null;
      return _Entry(Map<String, dynamic>.from(data), at);
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeDisk(String key, Map<String, dynamic> data) async {
    try {
      final dir = await _cacheDir();
      final f = File("${dir.path}${Platform.pathSeparator}${_fileName(key)}.json");
      await f.writeAsString(jsonEncode(data));
    } catch (_) {
      // 磁盘写失败不影响本次返回
    }
  }
}

class _Entry {
  _Entry(this.data, this.at);

  final Map<String, dynamic> data;
  final DateTime at;
}