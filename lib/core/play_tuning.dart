import "package:shared_preferences/shared_preferences.dart";

/// 播放细调参数 (声音 / 画面), 对应电脑端播放器的「立体音效 / 对白增强」
/// 与「超分锐度 / 画质细调」两套设置。
///
/// 移动端全部落到 libmpv 的属性上, 改完立即生效、不重开片源:
///   声音 → af (lavfi 滤镜链) + volume / volume-max
///   画面 → brightness / contrast / saturation / gamma / hue / sharpen
///
/// 参数持久化在本地, 下次进播放页自动套用。
class PlayTuning {
  PlayTuning({
    this.stereo = false,
    this.dialogue = false,
    this.volume = 100,
    this.sharpen = 0,
    this.brightness = 0,
    this.contrast = 0,
    this.saturation = 0,
    this.gamma = 0,
    this.hue = 0,
  });

  /// 立体音效: M/S 域拉开两侧 + Haas 时差, 让声场超出耳机两侧
  bool stereo;

  /// 对白增强: 压低频轰鸣 + 抬 2.5k 清晰度 + 轻压缩, 台词更容易听清
  bool dialogue;

  /// 音量 (100 = 原声, 最高 200 = 两倍增益)
  int volume;

  /// 锐度 (0 = 关, 0.2~2.0), 交给 mpv 的 unsharp 掩膜
  double sharpen;

  /// 画面细调, 取值 -50~50 (mpv 原生 -100~100 的一半, 避免一眼画崩)
  double brightness;
  double contrast;
  double saturation;
  double gamma;
  double hue;

  bool get audioTouched => stereo || dialogue || volume != 100;
  bool get pictureTouched =>
      sharpen != 0 ||
      brightness != 0 ||
      contrast != 0 ||
      saturation != 0 ||
      gamma != 0 ||
      hue != 0;

  /// 组装 mpv 的 af 滤镜链; 两个开关可叠加, 都关时返回空串 (完全直通)
  String get audioFilter {
    final parts = <String>[];
    if (stereo) {
      // extrastereo 拉开侧链, stereowiden 补 Haas 时差与早期反射
      parts.add("lavfi=[aformat=channel_layouts=stereo,"
          "extrastereo=m=1.9,"
          "stereowiden=delay=15:feedback=0.25:crossfeed=0.3:drymix=0.85]");
    }
    if (dialogue) {
      // 95Hz 高切压轰鸣 → 300Hz 人声厚度 → 2.5k 可懂度 → 5.2k 空气感 → 轻压缩拉平响度
      parts.add("lavfi=[highpass=f=95,"
          "equalizer=f=300:width_type=h:width=100:g=2.5,"
          "equalizer=f=2500:width_type=o:width=1.2:g=7,"
          "equalizer=f=5200:width_type=h:width=900:g=3.5,"
          "acompressor=threshold=0.063:ratio=2.8:attack=4:release=240]");
    }
    return parts.join(",");
  }

  String get audioSummary {
    if (!audioTouched) return "原声直通";
    final tags = <String>[
      if (stereo) "立体音效",
      if (dialogue) "对白增强",
      if (volume != 100) "音量 $volume%",
    ];
    return tags.join(" · ");
  }

  String get pictureSummary {
    if (!pictureTouched) return "默认画面";
    final tags = <String>[
      if (sharpen != 0) "锐度 ${sharpen.toStringAsFixed(1)}",
      if (brightness != 0) "亮度 ${brightness.round()}",
      if (contrast != 0) "对比度 ${contrast.round()}",
      if (saturation != 0) "饱和 ${saturation.round()}",
      if (gamma != 0) "伽马 ${gamma.round()}",
      if (hue != 0) "色调 ${hue.round()}",
    ];
    return tags.join(" · ");
  }

  static const _kStereo = "tune_stereo";
  static const _kDialogue = "tune_dialogue";
  static const _kVolume = "tune_volume";
  static const _kSharpen = "tune_sharpen";
  static const _kBright = "tune_brightness";
  static const _kContrast = "tune_contrast";
  static const _kSat = "tune_saturation";
  static const _kGamma = "tune_gamma";
  static const _kHue = "tune_hue";

  static Future<PlayTuning> load() async {
    final t = PlayTuning();
    try {
      final p = await SharedPreferences.getInstance();
      t.stereo = p.getBool(_kStereo) ?? false;
      t.dialogue = p.getBool(_kDialogue) ?? false;
      t.volume = (p.getInt(_kVolume) ?? 100).clamp(0, 200);
      t.sharpen = (p.getDouble(_kSharpen) ?? 0).clamp(0, 2);
      t.brightness = (p.getDouble(_kBright) ?? 0).clamp(-50, 50);
      t.contrast = (p.getDouble(_kContrast) ?? 0).clamp(-50, 50);
      t.saturation = (p.getDouble(_kSat) ?? 0).clamp(-50, 50);
      t.gamma = (p.getDouble(_kGamma) ?? 0).clamp(-50, 50);
      t.hue = (p.getDouble(_kHue) ?? 0).clamp(-50, 50);
    } catch (_) {}
    return t;
  }

  Future<void> save() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setBool(_kStereo, stereo);
      await p.setBool(_kDialogue, dialogue);
      await p.setInt(_kVolume, volume);
      await p.setDouble(_kSharpen, sharpen);
      await p.setDouble(_kBright, brightness);
      await p.setDouble(_kContrast, contrast);
      await p.setDouble(_kSat, saturation);
      await p.setDouble(_kGamma, gamma);
      await p.setDouble(_kHue, hue);
    } catch (_) {}
  }

  /// 画面细调归零
  void resetPicture() {
    sharpen = 0;
    brightness = 0;
    contrast = 0;
    saturation = 0;
    gamma = 0;
    hue = 0;
  }
}