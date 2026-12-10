import "dart:io";

import "package:flutter/foundation.dart";
import "package:flutter/painting.dart";

import "api_cache.dart";
import "local_store.dart";

/// 缓存与内存控制 (我的 → 缓存与内存)
///
/// 手机上"看过的封面要重新转圈"主要是图片缓存被系统挤掉:
/// 这里把图片缓存上限改成「物理内存的百分比」, 由用户按机型自己选一档,
/// 同时提供接口磁盘缓存 (api_cache) 的体积统计与一键清理。
class CacheCtl {
  CacheCtl._();

  static const _key = "mem_ratio_v2";

  /// 预设档位: (名称, 占物理内存比例, 说明)
  ///
  /// 默认取「标准」3.5%: 之前 4% 在 12GB 机型上算出 464MB, 观感像是直接顶到最高档,
  /// 实际大部分封面用不到这么大, 反而让系统更容易回收后台。
  static const List<(String, double, String)> presets = [
    ("轻量", 0.02, "老机型 / 3~4GB 内存: 只留 2% 给图片"),
    ("标准", 0.035, "主流机型: 留 3.5%, 兼顾流畅与省内存"),
    ("充裕", 0.05, "大内存机型: 留 5%, 来回切页不重新解码"),
    ("极快", 0.08, "8GB 以上: 留 8%, 封面几乎全在内存里"),
  ];

  static double _ratio = 0.035;
  static int _ram = 0;

  /// 物理内存 (字节), 读不到按 4GB 估算
  static int get ramBytes => _ram;
  static double get ratio => _ratio;

  /// 某个比例对应的图片缓存上限字节数
  ///
  /// 上限放到 1GB: 之前卡在 256MB, 12GB 机型的「充裕 / 极快」都被同一堵墙截断,
  /// 四个档位显示一样大, 等于白选。下限保留 48MB 保住老机型。
  static int limitFor(double r) => ((_ram > 0 ? _ram : 4 << 30) * r)
      .round()
      .clamp(48 << 20, 1024 << 20);

  static int get imageLimitBytes => limitFor(_ratio);

  static int get imageLimitCount =>
      (imageLimitBytes / (320 * 1024)).round().clamp(400, 8000);

  /// 启动时读回上次选择的档位并生效
  static Future<void> init() async {
    final s = await LocalStore.readString(_key);
    final r = double.tryParse(s);
    if (r != null && r > 0) _ratio = r;
    _ram = _readRam();
    apply();
  }

  /// 把比例应用到 Flutter 的图片缓存
  static void apply() {
    PaintingBinding.instance.imageCache
      ..maximumSize = imageLimitCount
      ..maximumSizeBytes = imageLimitBytes;
  }

  /// 选一档: 立即生效并持久化
  static Future<void> setRatio(double r) async {
    _ratio = r;
    apply();
    await LocalStore.writeString(_key, "$r");
  }

  /// /proc/meminfo 的 MemTotal (Android/Linux); 其他平台返回 0
  static int _readRam() {
    try {
      final f = File("/proc/meminfo");
      if (!f.existsSync()) return 0;
      final line = f
          .readAsLinesSync()
          .firstWhere((e) => e.startsWith("MemTotal:"), orElse: () => "");
      final m = RegExp(r"(\d+)").firstMatch(line);
      if (m == null) return 0;
      return int.parse(m.group(1)!) * 1024;
    } catch (_) {
      return 0;
    }
  }

  /// 当前已占用的接口磁盘缓存 (字节)
  static Future<int> diskBytes() => ApiCache.I.diskBytes();

  /// 一键清理: 图片缓存 + 接口内存缓存 + 接口磁盘缓存
  ///
  /// 返回释放的总字节数 (图片缓存只能拿到当前占用, 已是最接近的真实值)
  static Future<int> clearAll() async {
    final img = PaintingBinding.instance.imageCache;
    var freed = img.currentSizeBytes;
    img
      ..clear()
      ..clearLiveImages();
    ApiCache.I.clearMemory();
    freed += await ApiCache.I.clearAll();
    return freed;
  }

  static String fmt(int bytes) {
    if (bytes <= 0) return "0 MB";
    final mb = bytes / (1 << 20);
    if (mb < 1) return "${(bytes / 1024).round()} KB";
    if (mb < 1024) return "${mb.toStringAsFixed(mb < 10 ? 1 : 0)} MB";
    return "${(mb / 1024).toStringAsFixed(2)} GB";
  }

  @visibleForTesting
  static void debugReset() {
    _ratio = 0.035;
    _ram = 0;
  }
}