import "dart:io";

import "package:flutter/foundation.dart";
import "package:shared_preferences/shared_preferences.dart";

import "decode_pref.dart";

/// 移动端画质档位 (按机器性能分档)
///
/// 每一档同时决定三件事: 解码方式 (硬解/软解)、缩放锐化强度、预读缓冲大小。
/// 这样用户只需要选一个"我这台手机适合的档", 不用分别去调解码器和锐化:
///   compat   兼容模式: 纯软解, 老机型 / 硬解花屏黑屏时用, 最稳最耗电
///   lite     流畅优先: 硬解 + 轻锐化, 入门机, 优先不掉帧
///   balanced 画质均衡: 硬解 + EWA Lanczos, 主流机默认
///   quality  画质优先: 硬解 + 最强缩放锐化, 旗舰机
///
/// 选择结果持久化在本地, 播放页「更多 → 画质档位」里随时改。
enum ShaderTier { compat, lite, balanced, quality }

/// 一档画质的完整参数
class TierProfile {
  const TierProfile({
    required this.label,
    required this.desc,
    required this.decoder,
    required this.scale,
    required this.sharpen,
    required this.deband,
    required this.cacheMiB,
    required this.readaheadSec,
  });

  final String label;
  final String desc;

  /// 这一档默认用的解码方式 (用户手动选了「解码器」时以用户选择优先)
  final DecodeMode decoder;

  /// mpv 缩放器
  final String scale;
  final String sharpen;
  final bool deband;

  /// 前向缓冲 (MiB) 与预读时长 (秒)
  final int cacheMiB;
  final int readaheadSec;
}

class ShaderTierConfig {
  ShaderTierConfig._();

  static const _prefKey = "shader_tier";

  /// 各档要挂的着色器资源 (按渲染顺序, 桌面端 Anime4K 用)
  static const Map<ShaderTier, List<String>> chains = {
    ShaderTier.compat: [
      "shaders/Anime4K_Clamp_Highlights.glsl",
      "shaders/Anime4K_Upscale_CNN_x2_S.glsl",
    ],
    ShaderTier.lite: [
      "shaders/Anime4K_Clamp_Highlights.glsl",
      "shaders/Anime4K_Upscale_CNN_x2_S.glsl",
    ],
    ShaderTier.balanced: [
      "shaders/Anime4K_Clamp_Highlights.glsl",
      "shaders/Anime4K_Upscale_CNN_x2_S.glsl",
      "shaders/Anime4K_AutoDownscalePre_x2.glsl",
    ],
    ShaderTier.quality: [
      "shaders/Anime4K_Clamp_Highlights.glsl",
      "shaders/Anime4K_Restore_CNN_M.glsl",
      "shaders/Anime4K_Upscale_CNN_x2_M.glsl",
      "shaders/Anime4K_AutoDownscalePre_x2.glsl",
      "shaders/Anime4K_Upscale_CNN_x2_S.glsl",
    ],
  };

  static const Map<ShaderTier, TierProfile> profiles = {
    ShaderTier.compat: TierProfile(
      label: "兼容模式",
      desc: "纯软解 + 轻锐化 · 老机型或硬解花屏时用",
      decoder: DecodeMode.software,
      scale: "spline36",
      sharpen: "0.45",
      deband: false,
      cacheMiB: 32,
      readaheadSec: 10,
    ),
    ShaderTier.lite: TierProfile(
      label: "流畅优先",
      desc: "硬解 + 轻锐化 · 入门机，优先不掉帧",
      decoder: DecodeMode.hardware,
      scale: "spline36",
      sharpen: "0.55",
      deband: true,
      cacheMiB: 48,
      readaheadSec: 12,
    ),
    ShaderTier.balanced: TierProfile(
      label: "画质均衡",
      desc: "硬解 + EWA Lanczos · 主流机推荐",
      decoder: DecodeMode.hardware,
      scale: "ewa_lanczos",
      sharpen: "0.90",
      deband: true,
      cacheMiB: 96,
      readaheadSec: 25,
    ),
    ShaderTier.quality: TierProfile(
      label: "画质优先",
      desc: "硬解 + 最强缩放锐化 · 旗舰机，GPU 占用更高",
      decoder: DecodeMode.hardware,
      scale: "ewa_lanczossharp",
      sharpen: "1.30",
      deband: true,
      cacheMiB: 128,
      readaheadSec: 30,
    ),
  };

  static const Map<ShaderTier, String> labels = {
    ShaderTier.compat: "兼容模式",
    ShaderTier.lite: "流畅优先",
    ShaderTier.balanced: "画质均衡",
    ShaderTier.quality: "画质优先",
  };

  static TierProfile profileOf(ShaderTier t) =>
      profiles[t] ?? profiles[ShaderTier.balanced]!;

  /// 按 CPU 核数推断默认档位 (手机 SoC 的通用经验值):
  /// 4~5 核多为入门机, 6~8 核覆盖主流到次旗舰, 9 核以上基本是旗舰超大核组合。
  static ShaderTier detectDefault() {
    if (kIsWeb) return ShaderTier.lite;
    final cores = Platform.numberOfProcessors;
    if (cores >= 9) return ShaderTier.quality;
    if (cores >= 6) return ShaderTier.balanced;
    return ShaderTier.lite;
  }

  /// 读取用户选择, 未设置过则返回自动推断值
  static Future<ShaderTier> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefKey);
      if (raw != null) {
        for (final t in ShaderTier.values) {
          if (t.name == raw) return t;
        }
      }
    } catch (_) {}
    return detectDefault();
  }

  static Future<void> save(ShaderTier tier) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefKey, tier.name);
    } catch (_) {}
  }

  static List<String> assetsOf(ShaderTier tier) =>
      chains[tier] ?? chains[ShaderTier.lite]!;
}