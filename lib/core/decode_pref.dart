import "package:shared_preferences/shared_preferences.dart";

/// 解码方式
///
/// 移动端 libmpv 自带 ffmpeg, 常见编码 (H.264 / H.265 / AV1 / VP9) 都能软解,
/// 硬解走系统 MediaCodec。默认交给 mpv 自己挑 (auto-safe), 兼容性最好;
/// 个别机型硬解花屏/黑屏时, 用户可以在播放页手动切到软解。
enum DecodeMode { auto, hardware, hardwareCopy, software }

class DecodePref {
  DecodePref._();

  static const _key = "decode_mode";

  static const Map<DecodeMode, String> labels = {
    DecodeMode.auto: "自动 (推荐)",
    DecodeMode.hardware: "硬件解码",
    DecodeMode.hardwareCopy: "硬解·兼容模式",
    DecodeMode.software: "软件解码",
  };

  static String labelOf(DecodeMode m) => labels[m] ?? labels[DecodeMode.auto]!;

  static Future<DecodeMode> load() async =>
      (await loadNullable()) ?? DecodeMode.auto;

  /// 用户是否手动指定过解码方式 (null = 没设过, 跟随画质档位)
  static Future<DecodeMode?> loadNullable() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(_key);
      for (final m in DecodeMode.values) {
        if (m.name == raw) return m;
      }
    } catch (_) {}
    return null;
  }

  /// 回到「跟随画质档位」
  static Future<void> clear() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.remove(_key);
    } catch (_) {}
  }

  static Future<void> save(DecodeMode m) async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(_key, m.name);
    } catch (_) {}
  }
}